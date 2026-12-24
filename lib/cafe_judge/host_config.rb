require 'pathname'

module CafeJudge
  # Everything the library needs to know about the machine it runs on.
  # Built from the worker settings hash (symbol or string keys); the library
  # reads nothing else about the host.
  class HostConfig
    DEFAULT_CHECKER_TIMEOUT = 30
    DEFAULT_INITIALIZER_TIMEOUT = 120
    DEFAULT_CHECKER_MEMORY_MB = 2048

    MY_LIB_MOUNT = %r{(\A|\s)(-d\s*|--dir=)/my_lib(=|:|\s|\z)}

    attr_reader :isolate_path, :checker_timeout, :initializer_timeout, :checker_memory_mb,
                :sandbox_network, :judge_dir, :builtin_checker_dir, :worker_id

    def self.from_hash(hash, builtin_checker_dir:)
      new(hash || {}, builtin_checker_dir: builtin_checker_dir)
    end

    def initialize(hash, builtin_checker_dir:)
      h = self.class.symbolize(hash)
      @compilers = (h[:compiler] || {}).to_h { |k, v| [k.to_s, v.to_s.strip] }
      @isolate_options = string_map(h[:isolate_options])
      @compiler_options = string_map(h[:compiler_options])
      @process_limits = (h[:process_limits] || {}).to_h { |lang, n| [lang.to_s, n] }
      @compile_process_limits = (h[:compile_process_limits] || {}).to_h { |lang, n| [lang.to_s, n] }
      @isolate_path = h[:isolate_path].to_s
      limits = h[:limits] || {}
      @checker_timeout = limits[:checker_timeout] || DEFAULT_CHECKER_TIMEOUT
      @initializer_timeout = limits[:initializer_timeout] || DEFAULT_INITIALIZER_TIMEOUT
      @checker_memory_mb = (limits[:checker_memory_mb] || DEFAULT_CHECKER_MEMORY_MB).to_i
      @checker_sandbox = h[:checker_sandbox] != false
      # {} when absent; any other value is kept as written, so SandboxNetwork
      # reports a non-mapping one (`sandbox_network: false`) as a bad block
      @sandbox_network = h[:sandbox_network].nil? ? {} : h[:sandbox_network]
      judge_path = (h[:directory] || {})[:judge_path]
      @judge_dir = judge_path && Pathname.new(judge_path.to_s)
      @builtin_checker_dir = Pathname.new(builtin_checker_dir.to_s)
      @worker_id = h[:worker_id]
    end

    def compiler(key)
      @compilers[key.to_s].to_s.strip
    end

    def checker_sandbox?
      @checker_sandbox
    end

    # Host options from the file; for digital, the mount of the jar's
    # directory as /my_lib goes first (as before the split) unless the file
    # already mounts /my_lib.
    def isolate_options_for(language_name)
      configured = @isolate_options[language_name.to_s] || ''
      return configured unless language_name.to_s == 'digital'

      jar = compiler('digital')
      return configured if jar.empty? || configured.match?(MY_LIB_MOUNT)

      ["-d /my_lib=#{Pathname.new(jar).dirname}", configured].reject(&:empty?).join(' ')
    end

    # This host's own number of processes for the run box of a language
    # (`process_limits:` in the file), nil when the file gives none: the
    # language's number then stands (LanguageProfile). Kept as written; the
    # Evaluator refuses anything but a positive whole number.
    def process_limit_for(language_name)
      @process_limits[language_name.to_s]
    end

    # The same for the compile box of a language (`compile_process_limits:`
    # in the file), nil when the file gives none.
    def compile_process_limit_for(language_name)
      @compile_process_limits[language_name.to_s]
    end

    # The languages the file gives isolate options for, in file order.
    def isolate_options_languages
      @isolate_options.keys
    end

    def compiler_options_for(language_name)
      @compiler_options[language_name.to_s] || ''
    end

    def self.symbolize(obj)
      case obj
      when Hash then obj.to_h { |k, v| [k.to_sym, symbolize(v)] }
      when Array then obj.map { |v| symbolize(v) }
      else obj
      end
    end

    private

    def string_map(hash)
      (hash || {}).to_h { |k, v| [k.to_s, v.to_s.strip] }
    end
  end
end
