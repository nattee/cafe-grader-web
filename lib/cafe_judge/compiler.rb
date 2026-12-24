require 'pathname'
require 'fileutils'
require 'shellwords'
require 'logger'

module CafeJudge
  # Compiles one submission in the sandbox. Reads what to compile from an
  # Envelope, what this machine has from a HostConfig, and works in a
  # Workspace whose directories the caller has created and filled (the
  # dataset's managers in manager_dir; source_dir, compile_dir and
  # compile_result_dir may be empty). One subclass per language, in
  # compiler/; Compiler.for picks it.
  #
  # Hooks a language subclass implements:
  #   build_compile_command(isolate_source, isolate_bin)  MUST: the command
  #       run in the box. isolate_source is the box path of the file to
  #       compile (the dataset's main file for a with-managers problem),
  #       isolate_bin the box path of the program to produce.
  #   validate              MAY: checks before anything runs; call super.
  #   pre_compile           MAY: runs before the compiler (java finds the
  #                         public class and writes <Class>.java).
  #   check_compile_result(out, err, status, meta)  MAY: decides the outcome,
  #                         a CompileResult; by default isolate's exit code.
  #   post_compile          MAY: runs after a successful compile, usually to
  #                         write the run script of a scripting language;
  #                         it writes into compile_dir only through
  #                         write_compiled / copy_into_compile_dir.
  # In the hooks: @envelope, @host, @workspace, @source_file (the
  # submission's file in source_dir) and @exec_file (the program in
  # compile_dir, set by compile_in_sandbox).
  #
  # The compile command reaches the box through a shell (isolate's command
  # line), so every file name in it goes through q (one word), dq (one
  # double-quoted word) or, inside a Python string, py_str. Each leaves an
  # ordinary name as it was.
  class Compiler
    # A post_compile that raised. The legacy adapter tells it apart from the
    # errors before and during the sandbox run: a superseded chain returned
    # before post_compile ever ran, so it still only reports the supersession.
    class PostCompileError < CafeJudge::Error; end

    # A compile the judge host could not carry out (CompileFault::HOST):
    # the submission becomes a grader error, not a compile error.
    class HostFault < CafeJudge::Error
      attr_reader :fault

      def initialize(msg, fault:, message_for_user:)
        super(msg, message_for_user: message_for_user)
        @fault = fault
      end
    end

    COMPILE_MEMORY_MB = 1024
    # how many times a compile that ran out of wall-clock time is run
    WALL_CLOCK_TRIES = 2

    COMPILE_RESULT_STDOUT_FILENAME = 'compile_output'
    COMPILE_RESULT_STDERR_FILENAME = 'compile_err'
    COMPILE_RESULT_META_FILENAME = 'compile_meta'

    # language name => the `compiler:` keys of worker.yml its subclass needs
    # a path under: the table of LanguageProfile, without the languages that
    # need no program (archive, text). test/engine/compiler_configured_test.rb
    # checks each subclass against this list.
    COMPILER_PATH_KEYS = LanguageProfile.names.to_h { |name| [name, LanguageProfile.for(name).compiler_keys] }
                                        .reject { |_, keys| keys.empty? }.freeze

    WHITESPACE_ONLY = /\A[[:space:]]*\z/

    # The subclass for a language name (LanguageProfile#compiler_class_name);
    # CafeJudge::Error for an unknown one.
    def self.for(language_name)
      class_name = LanguageProfile.for(language_name).compiler_class_name
      raise CafeJudge::Error, "Unsupported language (#{language_name})" unless class_name

      const_get(class_name, false)
    end

    # nil when this host has every compiler the language needs; otherwise the
    # error to raise. Without this check a compile command was built with an
    # empty program name and ran anyway: PHP (no `compiler: php:` line on any
    # host) came back as a compilation error with an empty message, Pascal
    # (the class read a key the file does not have) as `execve("-O1")` — both
    # blamed on the student, for years. A grader error is the honest verdict.
    def self.configuration_error(language_name, pretty_name, host)
      LanguageProfile.for(language_name).compiler_keys.each do |key|
        path = host.compiler(key)
        problem = if path.empty?
          "worker.yml has no `compiler: #{key}:` path"
        elsif !File.exist?(path)
          "the `compiler: #{key}:` path #{path} does not exist"
        end
        next unless problem

        shown = pretty_name.nil? || pretty_name.match?(WHITESPACE_ONLY) ? language_name : pretty_name
        return CafeJudge::Error.new("No compiler for #{language_name} on this judge host: #{problem} " \
                                    '(run `bin/rails engine:detect`, then `bin/rails engine:langcheck`)',
                                    message_for_user: "The grader is not set up for #{shown} " \
                                                      '(this is not an error in your code; please tell the staff)',
                                    failure_class: :missing_compiler)
      end
      nil
    end

    attr_reader :envelope, :host, :workspace, :box_id

    # log: nil or a callable ->(message, severity = Logger::INFO).
    # isolate: the box to use (a test's fake, or LangCheck's own); by default
    # a CafeJudge::Isolate on box_id with the host's isolate.
    def initialize(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil)
      @envelope = envelope
      @host = host
      @workspace = workspace
      @box_id = box_id
      @log = log
      @isolate = isolate || CafeJudge::Isolate.new(path: host.isolate_path, box_id: box_id, log: log)
      @source_file = workspace.source_dir + envelope.submission.source_filename
    end

    def validate
      raise CafeJudge::Error, "Sub ##{@envelope.submission.id} cannot find dataset " unless @envelope.dataset
    end

    def ensure_configured!
      error = Compiler.configuration_error(@envelope.language.name, @envelope.language.pretty_name, @host)
      raise error if error
    end

    # Compiles the submission: the checks, the box, the source file, the
    # sandbox run, the outcome, and post_compile on success. Returns a
    # CompileResult whose message is the compiler's output, not truncated.
    # Raises CafeJudge::Error (PostCompileError from post_compile).
    def compile
      validate
      ensure_configured!
      result = nil
      WALL_CLOCK_TRIES.times do |try|
        result = compile_once
        break unless CompileFault.retried?(result.fault)

        log "the compile ran out of wall-clock time (#{result.fault}; try #{try + 1} of #{WALL_CLOCK_TRIES})", Logger::WARN
      end
      raise host_fault(result) if CompileFault.host?(result.fault)

      result.message = "#{fault_sentence(result.fault)}\n\n#{result.message}".strip if result.fault
      run_post_compile if result.ok
      result
    end

    # One compile in the box; the result carries its fault (CompileFault),
    # nil for a compile that worked or an ordinary compile error.
    def compile_once
      need_cg = @envelope.language.need_cg
      @isolate.setup(need_cg)
      begin
        write_source
        out, err, status, meta = compile_in_sandbox(need_cg)
      ensure
        @isolate.cleanup(need_cg)
      end

      result = check_compile_result(out, err, status, meta)
      result.elapsed_ms ||= wall_ms(meta)
      unless result.ok
        result.fault = CompileFault.of(meta, [err, out].join("\n"), cpu_limit: @envelope.language.compile_timeout_s, cpu_known: need_cg)
      end
      result
    end

    # What a student reads in front of the compiler's output when the
    # program itself was too much for the compile box.
    def fault_sentence(fault)
      language = @envelope.language
      case fault
      when :cpu_time
        "The compiler was stopped: it worked for more than #{language.compile_timeout_s} seconds of CPU time, " \
        "the limit for compiling a #{language.pretty_name} submission. The program is too heavy to compile; " \
        'this is not an error in one line of it.'
      when :time
        "The compiler was stopped: it had not finished after #{language.compile_wall_s} seconds, #{WALL_CLOCK_TRIES} times. " \
        'Most likely the program is too heavy to compile, which is not an error in one line of it. ' \
        'If the same program compiled before, the judge was busy: submit again.'
      when :memory
        "The compiler ran out of memory: compiling a submission may use #{COMPILE_MEMORY_MB} MB. " \
        'The program is too heavy to compile; this is not an error in one line of it.'
      end
    end

    def host_fault(result)
      language = @envelope.language
      said = result.message.to_s.lines.map(&:strip).reject(&:empty?).first.to_s
      case result.fault
      when :wall_clock
        HostFault.new("the compile of #{language.name} ran out of wall-clock time (#{language.compile_wall_s} s) #{WALL_CLOCK_TRIES} times " \
                      "without using its CPU time (#{language.compile_timeout_s} s): the host is too busy to compile",
                      fault: :wall_clock,
                      message_for_user: 'The judge could not finish compiling your submission in time because it was busy. ' \
                                        'This is not a problem with your program: please submit again.')
      when :process_limit
        HostFault.new("the compiler of #{language.name} could not start a process or thread under --processes=#{compile_process_limit} " \
                      "(worker.yml `compile_process_limits:` gives this host its own number): #{Text.cut(said, 200)}",
                      fault: :process_limit,
                      message_for_user: 'The judge could not compile your submission: a limit of the judge is set too low. ' \
                                        'This is not a problem with your program: please tell the staff.')
      end
    end

    # The stored source, byte for byte, as source_dir/<source filename>.
    def write_source
      File.binwrite(@source_file.cleanpath, @envelope.submission.source_bytes)
      log "Save contestant file to #{@source_file.cleanpath}"
    end

    # The sandboxed part of a compile: an emptied compile_dir, pre_compile,
    # the compiler run, the chmod of what it produced, and then only regular
    # files and directories left in compile_dir. Needs the box set up and
    # the source written. Returns isolate's [out, err, status, meta]. Kept
    # apart from #compile so that LangCheck (bin/rails engine:langcheck) runs
    # the very same sandbox call on a built-in program.
    def compile_in_sandbox(need_cg)
      language = @envelope.language
      @exec_file = @workspace.compile_dir + language.exec_filename
      empty_compile_dir
      pre_compile

      compile_meta = @workspace.compile_result_dir + COMPILE_RESULT_META_FILENAME
      compile_stdout_file = @workspace.compile_result_dir + COMPILE_RESULT_STDOUT_FILENAME
      compile_stderr_file = @workspace.compile_result_dir + COMPILE_RESULT_STDERR_FILENAME

      # the dataset's main file for a with-managers problem, else the submission
      isolate_source_file = @envelope.dataset.with_managers? ? isolate_main_file : isolate_submission_file
      isolate_bin_file = BoxPaths::BIN + language.exec_filename
      cmd_string = build_compile_command(isolate_source_file, isolate_bin_file)

      output = { "#{BoxPaths::BIN}": @workspace.compile_dir.cleanpath }
      input = { "#{BoxPaths::SOURCE}": @workspace.source_dir.cleanpath,
                "#{BoxPaths::SOURCE_MANAGER}": @workspace.manager_dir.cleanpath }
      time_limit = language.compile_timeout_s
      out, err, status, meta = @isolate.run(cmd_string,
                                            input: input, output: output,
                                            time_limit: time_limit, cpu_kill: Isolate.kill_point_for(time_limit),
                                            wall_limit: language.compile_wall_s, mem_limit: COMPILE_MEMORY_MB,
                                            isolate_args: compile_isolate_args,
                                            meta: compile_meta, cg: need_cg)

      File.write(compile_stdout_file, out)
      File.write(compile_stderr_file, err)

      # the compiler ran as the box's user; let the host read what it made
      # no meta file: isolate would otherwise write one in the current directory
      @isolate.run("/usr/bin/chmod -R 0777 #{BoxPaths::BIN}", output: output, meta: nil)
      keep_files_and_directories(@workspace.compile_dir)

      [out, err, status, meta]
    end

    # Writes data to path in compile_dir as a new file: whatever is at path
    # (a file, a directory, a link) is removed first (SecureRemove.entry),
    # and the file is created only if nothing is there by then. The bytes go
    # out as they are (binmode): File::BINARY is 0 on Linux, and inside Rails
    # (Encoding.default_internal = UTF-8) a file opened without binmode
    # refuses a binary string that holds a byte above 127, which is any
    # Digital circuit or manager file with a Thai letter in it.
    def write_compiled(path, data, mode = 0o666)
      SecureRemove.entry(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, mode) do |f|
        f.binmode
        f.write(data)
      end
    end

    # A copy of the host file src (a manager, the source) as compile_dir/<its name>.
    def copy_into_compile_dir(src)
      write_compiled(@workspace.compile_dir + File.basename(src), File.binread(src), File.stat(src).mode & 0o7777)
    end

    # Options of the compile box: how many processes and threads it may
    # hold (#compile_process_limit), PATH and the box's own /dev
    # (Isolate::PRIVATE_DEV), then the language's options and the host's.
    # The order (language, then host) is the same as in
    # LanguageProfile#isolate_options_with and Evaluator#run_isolate_args.
    def compile_isolate_args
      parts = [@envelope.language.isolate_options, @host.isolate_options_for(@envelope.language.name)]
      ["--processes=#{compile_process_limit}", '-E', 'PATH'] + Isolate::PRIVATE_DEV +
        parts.reject { |part| part.nil? || part.match?(WHITESPACE_ONLY) }
    end

    # How many processes and threads the compile box may hold: the host's
    # number for the language (worker.yml `compile_process_limits:`) when it
    # gives one, else the language's (LanguageProfile, through the job).
    def compile_process_limit
      name = @envelope.language.name
      limit = @host.compile_process_limit_for(name)
      limit = @envelope.language.compile_process_limit if limit.nil?
      unless limit.is_a?(Integer) && limit >= 1
        raise CafeJudge::Error, "the compile process limit of #{name} is not a positive whole number: #{limit.inspect} " \
                                '(worker.yml `compile_process_limits:`, or the language section of the job)'
      end
      limit
    end

    def build_compile_command(isolate_source, isolate_bin)
    end

    # name as one shell word
    def q(name) = Shellwords.escape(name.to_s)

    # text as one double-quoted shell word: only $ ` " \ are special there
    def dq(text) = %("#{text.to_s.gsub(/[$`"\\]/) { |c| "\\#{c}" }}")

    # text as a single-quoted Python string literal
    def py_str(text) = "'#{text.to_s.gsub(/[\\']/) { |c| "\\#{c}" }}'"

    def pre_compile
    end

    def post_compile
    end

    def check_compile_result(out, err, _status, meta)
      if meta['exitcode'] == 0
        CompileResult.new(ok: true, message: out)
      else
        CompileResult.new(ok: false, message: err)
      end
    end

    private

    def isolate_submission_file = BoxPaths::SOURCE + @envelope.submission.source_filename

    def isolate_main_file = BoxPaths::SOURCE_MANAGER + (@envelope.dataset.main_filename || '')

    # What an earlier compile of this submission left (perhaps on another
    # box, whose user owns it) goes before the next (SecureRemove.contents).
    def empty_compile_dir
      SecureRemove.contents(@workspace.compile_dir)
    end

    # After the box: anything in dir, at any depth, that is neither a
    # regular file nor a directory is removed (SecureRemove.each_entry).
    def keep_files_and_directories(dir)
      SecureRemove.each_entry(dir) do |entry, stat|
        next if stat.file? || stat.directory?

        File.unlink(entry)
        log "removed #{File.basename(entry)} (at any depth) from the compile result: not a regular file"
      end
    end

    def run_post_compile
      post_compile
    rescue => e
      raise PostCompileError, "Error during post_compile of Sub ##{@envelope.submission.id} " \
                              "(Language = #{@envelope.language.name}), msg = #{e.message}  "
    end

    def wall_ms(meta)
      wall = meta && meta['time-wall']
      wall && (wall * 1000).round
    end

    def log(message, severity = Logger::INFO)
      @log&.call(message, severity)
    end
  end
end
