require 'json'
require 'pathname'
require 'fileutils'
require 'shellwords'
require 'logger'

module CafeJudge
  # Runs a dataset's initializer: the program staff upload with a dataset to
  # prepare a judge host for it, once per dataset per worker, before grading
  # (the caller decides when). Today these are the PostgreSQL datasets'
  # setup scripts, which load each testcase's tables into the host's local
  # PostgreSQL. Reads the envelope (the dataset, its evaluation type and
  # testcases), the HostConfig (limits, the sandbox switch, the host's
  # options for the `initializer` box) and a Workspace the caller has filled:
  # problem_dir (the testcase files), init_dir with init_file and
  # init_config_file, init_work_dir, and testcases (TestcasePaths with
  # input_file and answer_file for every testcase of the envelope).
  #
  # Its arguments are those it has always had: the JSON of the testcases'
  # files ({"testcases": {"<id>": {"inp_file": ..., "ans_file": ...}}}),
  # the config file and a work directory.
  #
  # Where it runs. Inside the isolate sandbox, in the job's box (set up and
  # cleaned here), with the checker box's options (Checker::BOX_OPTIONS) and
  # these mounts:
  #   /cj/problem  problem_dir, read-only: the files the JSON names
  #   /cj/init     init_dir, read-only: the program and its config file
  #   /cj/work     the work directory, the box's own (writable, gone with
  #                the box); no directory of the host is writable from it
  #   /etc         ETC_DIR, read-only: a hosts file naming localhost
  #                (127.0.0.1) and nsswitch.conf, nothing of the host's /etc
  #                but /etc/alternatives
  # Network: a PostgreSQL dataset's initializer (#postgres?) shares the
  # host's network (--share-net), the connection it needs, which on a host
  # with the network gate installed reaches only what the gate accepts; a
  # sandbox's reach is checked first (PostgreSQL pre-check), which runs only
  # when a worker prepares the dataset. Any other initializer has no
  # network. Its stdout and stderr come back through isolate's (cut at
  # Checker::READ_LIMIT) and go to the log. What stops the job: a timeout, a
  # sandbox that could not run it (isolate's XX, no meta), or one that could
  # not start it (exit 126 or 127, NOT_STARTED: the program or its
  # interpreter not visible in the box). Any other exit status is not
  # judged, as before; a non-zero one or a signal is logged as a warning. A
  # host with `checker_sandbox: false` runs it on the host, as before (the
  # one switch for checkers and initializers); the PostgreSQL pre-check runs
  # either way.
  class InitializerRun
    # The box could not start the program (NOT_STARTED); LangCheck tells it
    # apart to name the interpreter.
    class NotStarted < Error; end

    BOX_PROBLEM = Pathname.new('/cj/problem')
    BOX_INIT = Pathname.new('/cj/init')
    BOX_WORK = Pathname.new('/cj/work')
    META_FILE = 'init_meta.txt' # isolate's meta, in the dataset's directory (init_dir's parent)
    ETC_DIR = (Pathname.new(__dir__) + 'initializer_etc').freeze
    # The config file of a PostgreSQL dataset's initializer, by the name the
    # legacy chain gives it (JudgeBase#prepare_dataset_directory) and the
    # PostgreSQL compiler reads.
    POSTGRES_CONFIG = 'postgresql_config.yml'
    # Ruby in the box starts with Pathname loaded, as it did on the host,
    # where the grader's Bundler environment (RUBYOPT=-rbundler/setup)
    # loaded it: the PostgreSQL initializer template
    # (lib/templates/postgres/postgresql_initializer.rb), and so every
    # uploaded initializer made from it, uses Pathname without requiring it.
    RUBY_OPTIONS = '--env=RUBYOPT=-rpathname'

    POSTGRES_ADDRESS = SandboxNetwork::POSTGRES_ENDPOINT.join(':')
    # The PostgreSQL pre-check's three findings, for the staff; the student
    # sees POSTGRES_MESSAGE_FOR_USER for each. The grader reaches the address
    # and a sandbox does not: the gate refuses it.
    POSTGRES_MESSAGE = "This judge host's sandbox cannot reach PostgreSQL (#{POSTGRES_ADDRESS}): " \
                       'set `sandbox_network: postgres: true` in worker.yml and reinstall the firewall rule (bin/rails engine:netgate)'
    # Neither reaches it.
    POSTGRES_DOWN_MESSAGE = "Nothing accepts connections at PostgreSQL's address on this judge host (#{POSTGRES_ADDRESS}), " \
                            'from a sandbox or from the grader: start PostgreSQL there, or make it listen on that address'
    # The check's own sandbox did not run.
    POSTGRES_BOX_MESSAGE = 'The PostgreSQL check could not run a sandbox on this judge host (isolate failed or timed out, ' \
                           'or the box has no bash): run bin/rails engine:langcheck'
    POSTGRES_MESSAGE_FOR_USER = 'The grader is not set up for database problems. Please tell the staff.'
    SANDBOX_MESSAGE_FOR_USER = "The grader could not prepare this problem's dataset. Please tell the staff."
    # isolate's exit codes of a program it could not start (execve failed:
    # no such file or interpreter in the box, or not executable), and those
    # of `env` and the shells for the same.
    NOT_STARTED = [126, 127].freeze

    attr_reader :envelope, :host, :workspace, :box_id, :output

    # log: nil or a callable ->(message, severity = Logger::INFO).
    # isolate: the box to use (a test's fake, or LangCheck's own); by default
    # a CafeJudge::Isolate on box_id with the host's isolate.
    # network: what the PostgreSQL pre-check asks (connect_from_box,
    # host_can_connect?; SandboxNetwork's).
    def initialize(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil, network: SandboxNetwork)
      @envelope = envelope
      @host = host
      @workspace = workspace
      @box_id = box_id
      @log = log
      @isolate = isolate || Isolate.new(path: host.isolate_path, box_id: box_id, log: log)
      @network = network
      @output = nil
    end

    # Runs the initializer once. Raises CafeJudge::Error (failure_class
    # :initializer_failed) when it times out, when the sandbox could not run
    # or start it, or, for a PostgreSQL dataset, when a sandbox cannot reach
    # PostgreSQL. That pre-check runs before the initializer, also under
    # `checker_sandbox: false`: it is the submissions' run boxes that must
    # reach PostgreSQL. Afterwards #output is its [stdout, stderr].
    def run
      postgres_precheck if postgres?
      @host.checker_sandbox? ? run_in_box : run_on_host
      nil
    end

    # A dataset whose initializer sets up PostgreSQL: evaluation type
    # `postgres`, or the PostgreSQL config file (POSTGRES_CONFIG) beside its
    # initializer as init_config_file. Every PostgreSQL dataset has that
    # file, and most of them are graded with `default`.
    def postgres?
      return true if @envelope.dataset.evaluation_type == 'postgres'

      config = @workspace.init_config_file
      !config.nil? && File.basename(config.to_s) == POSTGRES_CONFIG && File.file?(config)
    end

    # The argv, in-box paths (in_box: true) or host paths. A path the
    # workspace does not give is a CafeJudge::Error naming it.
    def command(in_box:)
      require_paths(in_box)
      map = in_box ? method(:box_path) : ->(path, _dir, _box) { path.to_s }
      files = @envelope.dataset.testcases.to_h do |tc|
        paths = @workspace.testcases.fetch(tc.id)
        [tc.id.to_s, { 'inp_file' => map.call(paths.input_file, @workspace.problem_dir, BOX_PROBLEM),
                       'ans_file' => map.call(paths.answer_file, @workspace.problem_dir, BOX_PROBLEM) }]
      end
      [map.call(@workspace.init_file, @workspace.init_dir, BOX_INIT), JSON.generate('testcases' => files),
       map.call(@workspace.init_config_file, @workspace.init_dir, BOX_INIT),
       in_box ? BOX_WORK.to_s : @workspace.init_work_dir.to_s]
    end

    # Options of the initializer box: the checker box's, Pathname for Ruby
    # (RUBY_OPTIONS), its own work directory, the host network for a
    # PostgreSQL dataset, the host's options for this box (worker.yml
    # `isolate_options: initializer:`) and the cap on what it writes.
    def box_isolate_args
      args = Checker::BOX_OPTIONS + [RUBY_OPTIONS, "--dir=#{BOX_WORK}:tmp"]
      args << '--share-net' if postgres?
      host_options = @host.isolate_options_for('initializer')
      args << host_options unless Text.blank_string?(host_options)
      args + ["-f #{Checker::WRITE_CAP_KB}"]
    end

    private

    # A sandbox with the host network must reach PostgreSQL, or the
    # initializer cannot load the tables and every testcase would be wrong.
    # When it cannot, the grader's own connection tells a refusing gate from
    # an address nothing listens on.
    def postgres_precheck
      address, port = SandboxNetwork::POSTGRES_ENDPOINT
      found = @network.connect_from_box(box_id: @box_id, host: @host, address: address, port: port)
      return if found == :connected

      message = if found == :box_error
        POSTGRES_BOX_MESSAGE
      elsif @network.host_can_connect?(address: address, port: port)
        POSTGRES_MESSAGE
      else
        POSTGRES_DOWN_MESSAGE
      end
      log "#{tag} PostgreSQL pre-check (box #{@box_id}): #{message}", Logger::ERROR
      raise Error.new(message, message_for_user: POSTGRES_MESSAGE_FOR_USER, failure_class: :initializer_failed)
    end

    def require_paths(in_box)
      needed = { 'init_file' => @workspace.init_file, 'init_config_file' => @workspace.init_config_file }
      needed.merge!(in_box ? { 'problem_dir' => @workspace.problem_dir, 'init_dir' => @workspace.init_dir } : { 'init_work_dir' => @workspace.init_work_dir })
      missing = needed.select { |_, path| path.nil? || path.to_s.empty? }.keys
      return if missing.empty?

      raise Error.new("dataset initializer of dataset ##{@envelope.dataset.id} cannot run: the workspace gives no #{missing.join(', ')}",
                      message_for_user: SANDBOX_MESSAGE_FOR_USER, failure_class: :initializer_failed)
    end

    def run_in_box
      cmd = command(in_box: true)
      meta_file = @workspace.init_dir.dirname.cleanpath + META_FILE
      timeout = @host.initializer_timeout
      log "#{tag} init file = #{@workspace.init_file}"
      log "#{tag} init command in the sandbox = #{cmd.join ' '}"
      FileUtils.rm_f(meta_file)

      @isolate.setup(false)
      begin
        out, err, _status, meta, timed_out =
          @isolate.run(cmd.shelljoin,
                       input: { "#{BOX_PROBLEM}": @workspace.problem_dir.cleanpath, "#{BOX_INIT}": @workspace.init_dir.cleanpath,
                                '/etc': ETC_DIR },
                       output: {}, isolate_args: box_isolate_args, meta: meta_file,
                       time_limit: timeout, cpu_kill: timeout, wall_limit: timeout,
                       mem_limit: @host.checker_memory_mb, cg: false, bound: timeout + 10, max_output: Checker::READ_LIMIT)
      ensure
        @isolate.cleanup(false)
      end
      meta ||= {}
      not_started = meta['status'] == 'RE' && NOT_STARTED.include?(meta['exitcode'])
      judged = timed_out || not_started || %w[TO XX].include?(meta['status']) || meta.empty?
      finished(describe(meta, timed_out), out.to_s, err.to_s, judged: judged, failed: %w[RE SG].include?(meta['status']))
      raise timeout_error if timed_out || meta['status'] == 'TO'
      raise sandbox_error(meta, err.to_s) if meta['status'] == 'XX' || meta.empty?
      raise not_started_error(meta, err.to_s) if not_started
    end

    # As before the sandbox: the argv with host paths, bounded by BoundedRun.
    def run_on_host
      cmd = command(in_box: false)
      timeout = @host.initializer_timeout
      log "#{tag} init file = #{@workspace.init_file}"
      log "#{tag} init command = #{cmd.join ' '}"
      out, err, status, timed_out = BoundedRun.call(cmd, timeout: timeout)
      finished("#{status}#{' (timed out)' if timed_out}", out.to_s, err.to_s,
               judged: timed_out, failed: !status.nil? && !status.success?)
      raise timeout_error if timed_out
    end

    # Logs the end of the run with its output; one that exited non-zero or
    # by a signal (failed) and is not judged here (judged: false) is a
    # warning, its status not judged, as before.
    def finished(status, out, err, judged:, failed:)
      @output = [out, err]
      warn = failed && !judged
      log "#{tag} init finished: #{status}#{' (exit status not judged)' if warn}\n-- stdout --\n#{out}-- stderr --\n#{err}",
          warn ? Logger::WARN : Logger::INFO
    end

    # the dataset is not marked ready; the next job on this worker runs the
    # initializer again
    def timeout_error
      Error.new("dataset initializer timed out after #{@host.initializer_timeout} s", failure_class: :initializer_failed)
    end

    def sandbox_error(meta, err)
      message = meta['message'] || first_line(err) || 'isolate wrote no meta file'
      Error.new("dataset initializer could not run in the sandbox: #{message}",
                message_for_user: SANDBOX_MESSAGE_FOR_USER, failure_class: :initializer_failed)
    end

    # exit 126 or 127 at the top: the program, or the interpreter its first
    # line names, could not be started in the box
    def not_started_error(meta, err)
      said = first_line(err)
      NotStarted.new("dataset initializer could not run in the sandbox: exit #{meta['exitcode']}#{" (#{said})" if said} — " \
                'the program or the interpreter its first line names is probably not visible in the box; ' \
                'run bin/rails engine:langcheck (row initializer:ruby) and bin/rails engine:detect',
                message_for_user: SANDBOX_MESSAGE_FOR_USER, failure_class: :initializer_failed)
    end

    def first_line(text) = text.lines.map(&:strip).reject(&:empty?).first

    def describe(meta, timed_out)
      return "killed after #{@host.initializer_timeout + 10} s" if timed_out
      return "exit #{meta['exitcode']}" if meta['exitcode'] && meta['status'].nil?

      [meta['status'], ("exit #{meta['exitcode']}" if meta['exitcode']), ("signal #{meta['exitsig'].to_i}" if meta['exitsig']),
       meta['message']].compact.join(' ')
    end

    # path (on the host, inside host_dir) as the box sees it under box_dir
    def box_path(path, host_dir, box_dir)
      relative = Pathname.new(path.to_s).cleanpath.relative_path_from(Pathname.new(host_dir.to_s).cleanpath)
      if relative.each_filename.first == '..'
        raise Error.new("dataset initializer of dataset ##{@envelope.dataset.id} cannot run: #{path} is not inside #{host_dir}, " \
                        'which the initializer box mounts', message_for_user: SANDBOX_MESSAGE_FOR_USER, failure_class: :initializer_failed)
      end

      (box_dir + relative).to_s
    end

    def tag = "Dataset ##{@envelope.dataset.id} initializer:"

    def log(message, severity = Logger::INFO)
      @log&.call(message, severity)
    end
  end
end
