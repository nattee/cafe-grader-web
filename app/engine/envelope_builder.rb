require 'base64'
require 'digest'

# Builds the job envelope (CafeJudge::Envelope, spec 6.3) for one submission
# against one dataset, from the database. The compile and evaluate jobs of
# the legacy chain build one each (Compiler#compile, Evaluator#execute) and
# hand it to the library.
#
# `files: false` (the legacy adapter's form) leaves out the file sections;
# `files: true` names every dataset and testcase file by SHA-256 and size.
#
# Deferred to phase 1: sources over 256 KB are still inlined (spec 6.3
# switches to sha256 plus the file endpoint), and testcases stored only in
# text columns (no attached inp_file / ans_file) cannot build a `files: true`
# envelope.
class EnvelopeBuilder
  include JudgeBase

  PROTOCOL = 1
  BLOB_SHA256 = ->(blob) { blob.open { |f| Digest::SHA256.file(f.path).hexdigest } }

  def initialize(submission, dataset, testcases: nil, files: false, digest: BLOB_SHA256)
    @sub = submission
    @dataset = dataset
    @testcases = testcases
    @files = files
    @digest = digest
  end

  # The language section of a built-in program of engine:langcheck
  # (CafeJudge::LangCheck's `languages:`): what a submission in that language
  # gets, with the pretty name from the Language row when there is one, plus
  # 'ext', the extension of the program's source file.
  def self.langcheck_language(name)
    language = Language.find_by(name: name)
    new(nil, nil).send(:language_fields, name, language&.pretty_name || name, Problem.new.exec_filename(Language.new(name: name)))
                 .merge('ext' => language ? language.ext : name)
  end

  def build
    {
      'protocol' => PROTOCOL,
      'job' => job_section,
      'submission' => submission_section,
      'language' => language_section,
      'dataset' => dataset_section
    }
  end

  private

  def problem = @dataset.problem

  # Dataset#set_default (1 s, 512 MB) is not attached to any callback, so
  # a NULL column reaches the legacy engine as nil and fails there
  # (nil * 1024 for memory, nil arithmetic for the wall limit). The envelope
  # carries the documented defaults instead, so it always holds numbers.
  def column_time_limit = @dataset.time_limit || 1

  def time_limit = column_time_limit.to_f

  # The kill point and the wall clock are worked out on the column's decimal
  # and only then made floats: isolate gets the text of these numbers, and
  # on floats 1.1 + 0.2 is 1.3000000000000003 where the decimal column (and
  # the engine before the envelope) gave 1.3.
  def cpu_kill_s = IsolateRunner.kill_point_for(column_time_limit).to_f

  def wall_limit_s = IsolateRunner.wall_limit_for(column_time_limit).to_f

  def memory_limit = @dataset.memory_limit || 512

  def language = @sub.language

  def testcase_list = @testcases || @dataset.testcases.display_order.to_a

  # As Evaluator#execute reads it: a judge host running this code on a
  # database not yet migrated to the column (2026-12-02) must still grade.
  def network_access = @dataset.has_attribute?(:network_access) && @dataset.network_access?

  def job_section
    {
      'kind' => 'grade', 'shadow' => false,
      'cost' => { 'testcases' => testcase_list.size, 'time_limit' => time_limit },
      'requires' => requires
    }
  end

  def requires
    out = ["lang:#{language.name}"]
    out << 'cg' if isolate_need_cg_by_lang(language.name)
    out << 'postgres' if language.name == 'postgres'
    out << 'net' if network_access
    out
  end

  def submission_section
    { 'id' => @sub.id, 'language' => language.name,
      'source' => source_section.merge('filename' => source_filename) }
  end

  def source_section
    src = @sub.source.to_s
    return { 'inline' => src } if src.encoding == Encoding::UTF_8 && src.valid_encoding?

    { 'inline' => Base64.strict_encode64(src.b), 'encoding' => 'base64' }
  end

  # The submission's file name (the rule of the legacy Compiler#get_submission_filename):
  # the problem's, else the language's default.
  def source_filename
    if problem.with_managers? && problem.submission_filename.blank?
      raise GraderError.new('Manager Error: no submission filename', submission_id: @sub.id)
    end

    problem.submission_filename.blank? ? language.default_submission_filename : problem.submission_filename
  end

  def language_section = language_fields(language.name, language.pretty_name, problem.exec_filename(language))

  # Language-level options only: the host's own are added by whoever runs the job.
  def language_fields(name, pretty_name, exec_filename)
    compile_limit = compile_time_limit_by_lang(name)
    {
      'name' => name, 'pretty_name' => pretty_name,
      'exec_filename' => exec_filename,
      'need_cg' => isolate_need_cg_by_lang(name),
      'isolate_options' => builtin_isolate_options(name),
      'compile_timeout_s' => compile_limit,
      'compile_wall_s' => IsolateRunner.wall_limit_for(compile_limit)
    }
  end

  def dataset_section
    out = {
      'id' => @dataset.id, 'problem_id' => problem.id, 'problem_name' => problem.name,
      'time_limit' => time_limit,
      'cpu_kill_s' => cpu_kill_s, 'wall_limit_s' => wall_limit_s,
      'memory_limit' => memory_limit, 'network_access' => network_access,
      'evaluation_type' => @dataset.evaluation_type, 'score_type' => @dataset.score_type,
      'compilation_type' => problem.compilation_type,
      'main_filename' => @dataset.main_filename.presence,
      'initializer_filename' => @dataset.initializer_filename.presence
    }
    out['files'] = files_section if @files
    out['testcases'] = testcase_list.map { |tc| testcase_section(tc) }
    out
  end

  def files_section
    files = {}
    files['checker'] = named_file(@dataset.checker, '0755') if @dataset.checker.attached?
    files['managers'] = @dataset.managers.map { |a| named_file(a, '0644') }
    files['initializers'] = @dataset.initializers.map { |a| named_file(a, '0755') }
    files['data_files'] = @dataset.data_files.map { |a| named_file(a, '0644') }
    files
  end

  def named_file(attachment, mode)
    { 'name' => attachment.filename.to_s }.merge(file_ref(attachment)).merge('mode' => mode)
  end

  def file_ref(attachment)
    blob = attachment.blob
    { 'sha256' => @digest.call(blob), 'bytes' => blob.byte_size }
  end

  def testcase_section(tc)
    out = { 'id' => tc.id, 'num' => tc.num, 'code_name' => tc.code_name, 'group' => tc.group, 'weight' => tc.weight }
    if @files
      %w[inp_file ans_file].zip(%w[input answer]).each do |attached, key|
        raise GraderError.new("Testcase #{tc.id} has no #{key} file", submission_id: @sub.id) unless tc.public_send(attached).attached?

        out[key] = file_ref(tc.public_send(attached))
      end
    end
    out
  end
end
