require 'json'
require 'base64'

module CafeJudge
  # The self-contained description of one grading job (spec 6.3): one
  # submission against one dataset. Wraps the Hash a builder made (or the
  # JSON a server sent) and gives the engine typed readers; knows nothing
  # about where it came from.
  class Envelope
    class Invalid < CafeJudge::Error; end

    SCHEMA_PATH = File.expand_path('envelope_schema.json', __dir__)

    SubmissionInfo = Data.define(:id, :language, :source, :source_filename) do
      # The exact bytes of the stored source, decoded when the envelope
      # carries them as base64 (a source that is not valid UTF-8).
      def source_bytes
        raise CafeJudge::Error, 'the source is not inline in this envelope' unless source.key?('inline')

        text = source['inline']
        source['encoding'] == 'base64' ? Base64.strict_decode64(text) : text.dup.force_encoding(Encoding::UTF_8)
      end
    end

    LanguageInfo = Data.define(:name, :pretty_name, :exec_filename, :need_cg, :isolate_options,
                               :compile_timeout_s, :compile_wall_s)

    TestcaseInfo = Data.define(:id, :num, :code_name, :group, :weight, :input, :answer) do
      # The directory name of the testcase; the same rule as Testcase#get_name_for_dir.
      def dir_name
        code_name.nil? || code_name.empty? ? num.to_s : code_name
      end
    end

    DatasetInfo = Data.define(:id, :problem_id, :problem_name, :time_limit, :cpu_kill_s, :wall_limit_s,
                              :memory_limit, :network_access, :evaluation_type, :score_type,
                              :compilation_type, :main_filename, :initializer_filename, :files, :testcases) do
      def with_managers? = compilation_type == 'with_managers'
    end

    # Raises Invalid, listing every schema error. Uses the json-schema gem
    # when it can be loaded; the agent has none in phase 0, so otherwise a
    # small built-in walk of the same schema (required, type, enum, items,
    # $ref, allOf) does the check.
    def self.validate!(hash, files: false)
      fragment = files ? '#/definitions/envelope_files' : '#/definitions/envelope'
      errors = if gem_available?
        JSON::Validator.fully_validate(schema, hash, fragment: fragment)
      else
        Walker.new(schema).errors(hash, schema.dig('definitions', files ? 'envelope_files' : 'envelope'), '#')
      end
      raise Invalid, "invalid envelope: #{errors.join('; ')}" unless errors.empty?

      true
    end

    def self.schema
      @schema ||= JSON.parse(File.read(SCHEMA_PATH))
    end

    def self.gem_available?
      return @gem_available if defined?(@gem_available)

      @gem_available = begin
        require 'json-schema'
        true
      rescue LoadError
        false
      end
    end

    # The fallback validator.
    class Walker
      TYPES = {
        'object' => Hash, 'array' => Array, 'string' => String, 'boolean' => [TrueClass, FalseClass],
        'integer' => Integer, 'number' => Numeric, 'null' => NilClass
      }.freeze

      def initialize(root)
        @root = root
      end

      def errors(value, schema, path)
        schema = resolve(schema)
        out = []
        schema.fetch('allOf', []).each { |s| out.concat(errors(value, s, path)) }
        if (types = schema['type'])
          return out + ["#{path}: expected #{Array(types).join(' or ')}"] unless Array(types).any? { |t| match?(value, t) }
        end
        out << "#{path}: #{value.inspect} is not one of #{schema['enum'].inspect}" if schema['enum'] && !schema['enum'].include?(value)
        out.concat(object_errors(value, schema, path)) if value.is_a?(Hash)
        if value.is_a?(Array) && schema['items']
          value.each_with_index { |v, i| out.concat(errors(v, schema['items'], "#{path}/#{i}")) }
        end
        out
      end

      private

      def object_errors(value, schema, path)
        out = schema.fetch('required', []).reject { |k| value.key?(k) }.map { |k| "#{path}: missing #{k}" }
        schema.fetch('properties', {}).each do |k, sub|
          out.concat(errors(value[k], sub, "#{path}/#{k}")) if value.key?(k)
        end
        out
      end

      def match?(value, type)
        Array(TYPES[type]).any? { |c| value.is_a?(c) }
      end

      def resolve(schema)
        ref = schema['$ref']
        return schema unless ref

        ref.delete_prefix('#/').split('/').reduce(@root) { |node, key| node.fetch(key) }
      end
    end

    attr_reader :submission, :language, :dataset

    def initialize(hash)
      @hash = hash
      s = hash.fetch('submission')
      @submission = SubmissionInfo.new(id: s['id'], language: s['language'], source: s['source'],
                                       source_filename: s.dig('source', 'filename'))
      l = hash.fetch('language')
      @language = LanguageInfo.new(**LanguageInfo.members.to_h { |m| [m, l[m.to_s]] })
      d = hash.fetch('dataset')
      tcs = d.fetch('testcases').map do |t|
        TestcaseInfo.new(id: t['id'], num: t['num'], code_name: t['code_name'], group: t['group'],
                         weight: t['weight'], input: t['input'], answer: t['answer'])
      end
      attrs = DatasetInfo.members.to_h { |m| [m, d[m.to_s]] }
      @dataset = DatasetInfo.new(**attrs, testcases: tcs)
    end

    def requires = @hash.dig('job', 'requires') || []

    def to_h = @hash
  end
end
