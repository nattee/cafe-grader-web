require 'pathname'
require 'fileutils'
require 'shellwords'
require 'logger'

module CafeJudge
  # Runs a compiled submission on one testcase in the sandbox and, when the
  # program ended by itself, the Checker on its output. Reads what to run
  # from an Envelope, what this machine has from a HostConfig, and works in a
  # Workspace the caller has filled: the compiled program in run_bin_dir, the
  # dataset's data files in data_dir, its checker program in checker_file,
  # and, per testcase, the input and answer files (TestcasePaths; the output
  # directory must exist and be writable by the box's user).
  #
  # Every outcome of the run is a TestcaseResult, including isolate's own
  # failure (XX: a grader error on this testcase, the others still run).
  # Raises CafeJudge::Error for what stops the job: a network dataset on a
  # host whose network gate is not proven, a custom checker type without its
  # program.
  class Evaluator
    WALL_CLOCK_NOTE = 'wall clock limit reached: the program was waiting, not computing'
    RESULT_TEXT_LIMIT = 250

    NET_GATE_MESSAGE = 'This judge host does not allow network access for submissions: ' \
                       'worker.yml has no usable `sandbox_network: allow:` list or the firewall rule is not installed ' \
                       '(bin/rails engine:netgate)'
    NET_GATE_MESSAGE_FOR_USER = 'The grader is not set up for problems that need network access. Please tell the staff.'

    # nil when the envelope's dataset needs no network, or when it does and
    # the gate (an object answering gate_proven?(box_id:, host:)) is proven;
    # otherwise the error to raise. Run before the box is set up, so a
    # refusal leaves nothing to clean.
    def self.network_gate_error(envelope, host:, box_id:, gate: SandboxNetwork)
      return nil unless envelope.dataset.network_access
      return nil if gate.gate_proven?(box_id: box_id, host: host)

      Error.new(NET_GATE_MESSAGE, message_for_user: NET_GATE_MESSAGE_FOR_USER, failure_class: :net_gate_missing)
    end

    attr_reader :envelope, :host, :workspace, :box_id

    # log: nil or a callable ->(message, severity = Logger::INFO).
    # isolate: the box to use (a test's fake, or LangCheck's own); by default
    # a CafeJudge::Isolate on box_id with the host's isolate.
    # network_gate: what network_gate_error asks (SandboxNetwork by default).
    def initialize(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil, network_gate: SandboxNetwork)
      @envelope = envelope
      @host = host
      @workspace = workspace
      @box_id = box_id
      @log = log
      @isolate = isolate || Isolate.new(path: host.isolate_path, box_id: box_id, log: log)
      @network_gate = network_gate
    end

    # Runs one testcase of the envelope (an Envelope::TestcaseInfo, or
    # anything with id and num): the box, the program with the dataset's
    # limits as the envelope gives them, isolate's stderr to the testcase's
    # stderr_file, then the verdict (#evaluate).
    def run_testcase(testcase)
      error = self.class.network_gate_error(@envelope, host: @host, box_id: @box_id, gate: @network_gate)
      raise error if error

      paths = @workspace.testcases.fetch(testcase.id)
      dataset = @envelope.dataset
      need_cg = @envelope.language.need_cg
      @isolate.setup(need_cg)
      begin
        clear_stale_output(testcase)

        executable = BoxPaths::BIN + @envelope.language.exec_filename
        cmd_string = "#{Shellwords.escape(executable.to_s)} #{testcase.id}"
        input = { "#{BoxPaths::INPUT}": paths.input_file.dirname,
                  "#{BoxPaths::DATA}": @workspace.data_dir.cleanpath,
                  "#{BoxPaths::BIN}": @workspace.run_bin_dir.cleanpath }
        output = { "#{BoxPaths::OUTPUT}": paths.output_dir }
        _out, err, _status, meta = @isolate.run(cmd_string, input: input, output: output,
                                                isolate_args: run_isolate_args(network: dataset.network_access),
                                                meta: paths.meta_file,
                                                time_limit: dataset.time_limit, cpu_kill: dataset.cpu_kill_s,
                                                wall_limit: dataset.wall_limit_s, mem_limit: dataset.memory_limit,
                                                cg: need_cg)

        # the program ran as the box's user; let the host read what it wrote
        @isolate.run("/usr/bin/chmod 0666 #{BoxPaths::STDOUT_FILE}", output: output, meta: nil, cg: need_cg)
      ensure
        @isolate.cleanup(need_cg)
      end

      # there should be nothing on isolate's stdout (the program's goes to
      # the output file through -o); its stderr is kept on disk
      File.write(paths.stderr_file, err)

      evaluate(testcase, meta, err)
    end

    # Options of the run box: PATH and the box's own /dev
    # (Isolate::PRIVATE_DEV), the number of processes and threads the box may
    # hold (#process_limit), the language's own options, then the host's
    # (one element, even when empty), --share-net once for a network dataset (the
    # gate was proven by the caller; some languages, postgres, already carry
    # it), the output file, stdin from the input file and stderr into the
    # output (except digital, whose run script reads the input file itself),
    # and a 50 MB cap on what the program writes.
    # The language-then-host order is the same as in
    # LanguageProfile#isolate_options_with and Compiler#compile_isolate_args.
    def run_isolate_args(network: false)
      language = @envelope.language
      isolate_args = %w[-E PATH] + Isolate::PRIVATE_DEV
      isolate_args << "--processes=#{process_limit}"
      options = [language.isolate_options, @host.isolate_options_for(language.name)]
                .reject { |part| part.nil? || Text.blank_string?(part) }.join(' ')
      isolate_args << options
      isolate_args << '--share-net' if network && !options.split.include?('--share-net')
      isolate_args += ['-o', BoxPaths::STDOUT_FILE.to_s] # redirect program stdout to the output file
      isolate_args += ['--stderr-to-stdout'] if input_redirect?  # also redirect stderr, if needed
      isolate_args += ['-i', BoxPaths::INPUT_FILE.to_s] if input_redirect? # redirect input, if needed
      isolate_args += ['-f 50000'] # allow max 50MB output
      isolate_args
    end

    # How many processes and threads the run box may hold: this host's own
    # number for the language (worker.yml `process_limits:`) when it gives
    # one, else the envelope's (the language's, LanguageProfile). Only a
    # positive whole number is accepted: isolate reads a missing number as
    # "any number of processes".
    def process_limit
      name = @envelope.language.name
      limit = @host.process_limit_for(name)
      limit = @envelope.language.process_limit if limit.nil?
      unless limit.is_a?(Integer) && limit >= 1
        raise CafeJudge::Error, "the process limit of #{name} is not a positive whole number: #{limit.inspect} " \
                                '(worker.yml `process_limits:`, or the language section of the job)'
      end

      limit
    end

    # A run that died mid-way (box collision, killed grader) leaves stdout.txt
    # owned by that box's uid at 0644; a rerun landing on a different box then
    # cannot truncate-open it and isolate fails with open("/output/stdout.txt")
    # -> grader_error (14 of 142 rejudged submissions, 2026-08-27). The caller
    # owns the 0777 directory, so unlinking works whoever owns the file.
    # rm_f, not unlink: it raises nothing; a file that cannot be removed is
    # left for isolate to fail on, as a grader error on this testcase.
    #
    # Here, right before the run, and nowhere else: the directory is
    # prepared by the caller, and a removal in a shared preparation step once
    # deleted the output between the run and the compare (2026-08-30 fleet
    # outage).
    def clear_stale_output(testcase)
      FileUtils.rm_f(@workspace.testcases.fetch(testcase.id).output_file)
    end

    # isolate ends a run with status TO for both limits and tells them apart
    # only in the message: "Time limit exceeded" (CPU) or "Time limit exceeded
    # (wall clock)".
    def wall_clock_timeout?(meta)
      meta['message'].to_s.match?(/wall/i)
    end

    # The verdict of a run from isolate's meta (and its stderr, for the log):
    # the meta status decides, never the time. A clean exit runs the Checker,
    # after the run's box was cleaned: an uploaded checker sets the same box
    # up again for itself (Checker#check_in_box).
    def evaluate(testcase, meta, err)
      log "#{tag(testcase)} checking execution result..."
      status = meta['status']

      if status.nil? || Text.blank_string?(status.to_s)
        log "#{tag(testcase)} ends normally"
        check = Checker.new(envelope: @envelope, host: @host, workspace: @workspace, log: @log, isolate: @isolate)
                       .check(testcase)
        fields = { time: meta['time'] * 1000, memory: meta['max-rss'],
                   result: check[:result], score: check[:score],
                   result_text: Text.cut(check[:comment] || '', RESULT_TEXT_LIMIT) }
        status = nil
      else
        log "#{tag(testcase)} forced exit by isolate (#{status}) #{err} "
        fields = stopped_fields(status, meta)
      end

      TestcaseResult.new(testcase_id: testcase.id, isolate_status: status, fields: fields,
                         cpu_ms: ms(meta['time']), wall_ms: ms(meta['time-wall']))
    end

    private

    def stopped_fields(status, meta)
      time = meta['time'] || meta['time-wall'] || 0
      case status
      when 'SG'
        { time: time * 1000, memory: meta['max-rss'], isolate_message: meta['message'], result: :crash }
      when 'TO'
        # The stored time is the one that was judged: CPU time, unless the
        # wall-clock backstop did the killing (a program that waits may have
        # used almost no CPU) — then the wall clock, with a note the student
        # sees under the result. doc/Execution-Time-Limits.md.
        wall = wall_clock_timeout?(meta)
        time = meta['time-wall'] || time if wall
        { time: time * 1000, memory: meta['max-rss'], isolate_message: meta['message'], result: :time_limit,
          result_text: (WALL_CLOCK_NOTE if wall) }
      when 'RE'
        { time: time * 1000, memory: meta['max-rss'], isolate_message: meta['message'], result: :crash }
      when 'XX'
        { isolate_message: meta['message'], result: :grader_error }
      else
        # other status
        { time: time * 1000, memory: meta['max-rss'], isolate_message: meta['message'], result: :unknown_error }
      end
    end

    # stdin from the input file and stderr into the output, for every
    # language but digital, whose run script reads /input/input.txt itself
    # (LanguageProfile#input_redirect).
    def input_redirect?
      LanguageProfile.for(@envelope.language.name).input_redirect
    end

    def ms(seconds)
      seconds && (seconds * 1000).round
    end

    def tag(testcase) = "Sub ##{@envelope.submission.id} Testcase: #{testcase.id}"

    def log(message, severity = Logger::INFO)
      @log&.call(message, severity)
    end
  end
end
