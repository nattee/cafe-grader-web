require 'bigdecimal'
require 'bigdecimal/util'
require 'shellwords'
require 'fileutils'
require 'pathname'
require 'logger'

module CafeJudge
  # Compares one testcase's output with the expected answer and turns what
  # the comparison says into a CheckerResult. Reads the evaluation type from
  # an Envelope, the bound and the built-in checker programs from a
  # HostConfig, and the files from a Workspace the caller has filled: the
  # testcase's input, answer and output files (its TestcasePaths) and, for
  # the uploaded types, the dataset's checker program (checker_file).
  #
  # Where it runs. A checker staff uploaded (UPLOADED_TYPES) runs inside the
  # isolate sandbox, in the job's own box, which the caller has cleaned after
  # the run: it sees this testcase's input and answer, the program's output
  # and its own directory, all read-only; it can write only to the box's own
  # /box, /tmp and /dev/shm, which go with the box; no other testcase, no
  # network, no /etc but /etc/alternatives. Its stdout and stderr come back
  # through isolate's own (a pipe, cut at READ_LIMIT), so no directory of
  # the host is writable from the box. The built-in comparisons (diff and
  # the scripts of lib/checker) are the engine's own code and stay on the
  # host. A host with `checker_sandbox: false` in worker.yml runs uploaded
  # checkers on the host too, as before (one release only).
  class Checker
    UPLOADED_TYPES = %w[custom_cafe custom_testlib custom_testlib_raw cms_comparator].freeze
    NOT_REGULAR_OUTPUT = 'output is not a regular file'

    # Mount points of the checker box (BoxPaths are the run box's), all read-only.
    BOX_TESTCASE = Pathname.new('/cj/tc')     # the directory of input/ and the answer file
    BOX_OUTPUT = Pathname.new('/cj/out')      # the program's output directory
    BOX_CHECKER = Pathname.new('/cj/checker') # the checker's directory
    META_FILE = 'check_meta.txt'              # isolate's meta of the checker run, in the case_dir (not mounted)
    WRITE_CAP_KB = 50_000                     # -f: what the checker may write to a file
    READ_LIMIT = 256 * 1024                   # bytes of its stdout, and of its stderr, the grader keeps
    PROCESS_LIMIT = 64                        # processes and threads of the box

    # Options of the checker box: -s, so isolate's stderr is the checker's
    # alone (no status line; a fatal error of isolate's is in the meta as
    # XX); a bounded number of processes (a script's interpreter, its
    # threads); the host's PATH, so `#!/usr/bin/env python3` finds the
    # interpreter it finds outside, and the host's locale, without which Ruby
    # reads every file as US-ASCII and a checker that matches a regexp
    # against UTF-8 output raises (it does not on the host); one BLAS thread,
    # as the run box of Python (rev 2342); /etc/alternatives where it exists,
    # for Debian's links of awk and the like (SandboxDetect counts it as
    # visible); the /dev every box gets (Isolate::PRIVATE_DEV). Then the
    # host's options for this box (worker.yml `isolate_options: checker:`,
    # e.g. the mount of an interpreter outside /usr) and the cap on what it
    # writes. No --share-net: no network.
    BOX_OPTIONS = (%W[-s --processes=#{PROCESS_LIMIT} -E PATH -E LANG -E LC_ALL -E LC_CTYPE
                      --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1 -d /etc/alternatives:maybe] +
                   Isolate::PRIVATE_DEV).freeze

    # The exit of a checker in the box, from isolate's meta, in the shape
    # process_result reads from a Process::Status (exitstatus and to_s).
    BoxStatus = Struct.new(:exitstatus, :text) do
      def to_s = text
    end

    attr_reader :envelope, :host, :workspace

    # log: nil or a callable ->(message, severity = Logger::INFO).
    # isolate: the box of the job (a CafeJudge::Isolate, or a test's fake);
    # without one every checker runs on the host.
    def initialize(envelope:, host:, workspace:, log: nil, isolate: nil)
      @envelope = envelope
      @host = host
      @workspace = workspace
      @log = log
      @isolate = isolate
      @prob_checker_file = workspace.checker_file
    end

    # Runs the comparison for one testcase (an Envelope::TestcaseInfo, or
    # anything with id and num), bounded by host.checker_timeout. A checker
    # that runs past the bound is a grader error on this testcase only (`!`),
    # and so is a sandbox that fails to run it (isolate's XX).
    # Raises RuntimeError when the output or the answer file is missing, and
    # CafeJudge::Error when an uploaded type has no checker file.
    # An output that is not a regular file is a wrong answer, given to no checker.
    def check(testcase)
      @testcase = testcase
      paths = @workspace.testcases.fetch(testcase.id)
      evaluation_type = @envelope.dataset.evaluation_type
      result = CheckerResult.wrong(comment: NOT_REGULAR_OUTPUT) unless regular_or_missing?(paths.output_file)
      result ||= begin
        check_for_required_file(evaluation_type, paths)
        in_box?(evaluation_type) ? check_in_box(evaluation_type, paths) : check_on_host(evaluation_type, paths)
      end
      log "#{tag} check result: #{describe(result)}"
      result
    end

    # Whether the output is a regular file (lstat). A missing file is left to
    # check_for_required_file (a RuntimeError, as before).
    def regular_or_missing?(file)
      File.lstat(file).file?
    rescue Errno::ENOENT
      true
    end

    # Whether this evaluation type's checker runs in the sandbox here.
    def in_box?(evaluation_type)
      !@isolate.nil? && @host.checker_sandbox? && UPLOADED_TYPES.include?(evaluation_type)
    end

    # Each branch produces the argv (an Array of Strings, run WITHOUT a shell)
    # that compares submission output to the expected answer. Semantics
    # documented in doc/dataset-scoring-and-evaluation.md — keep that file in
    # sync with this dispatch table when adding/changing evaluators.
    #
    # argv, not a command string: the custom checker keeps its uploaded
    # filename on the judge host, and a name like "checker (1)" inside a shell
    # string was parsed by the shell and failed every testcase (issue #49).
    #
    # The files are host paths, or the in-box paths of check_in_box; checker
    # is the uploaded program's path in the same terms. In the box the argv
    # reaches isolate's command line quoted (shelljoin), one element each.
    def check_command(evaluation_type, input_file, output_file, ans_file, checker: @prob_checker_file)
      input_file, output_file, ans_file = [input_file, output_file, ans_file].map(&:to_s)
      case evaluation_type
      when 'default'
        # -b: ignore amount-of-whitespace diffs; -B: ignore blank lines;
        # -Z: ignore trailing whitespace. Right default for most problems.
        return ['diff', '-q', '-b', '-B', '-Z', output_file, ans_file]
      when 'exact'
        return ['diff', '-q', output_file, ans_file]
      when 'relative'
        # Tokenizes on whitespace; numbers compared with EPSILON = 1e-6.
        prog = @host.builtin_checker_dir + (evaluation_type + ".rb")
        return [prog.to_s, input_file, output_file, ans_file]
      when 'postgres'
        # Strips CREATE VIEW / DROP VIEW lines, then CMS-style scoring.
        prog = @host.builtin_checker_dir + 'postgres_checker.rb'
        return [prog.to_s, input_file, output_file, ans_file]
      when 'custom_testlib', 'custom_testlib_raw'
        # User's checker, testlib/Codeforces argv order (input, USER, correct),
        # CMS result protocol: exit 0, score on stdout, comment on stderr. The
        # _raw variant outputs a raw decimal score meant to pair with
        # score_type :raw_sum. Named custom_cms / custom_cms_raw until rev 2047
        # — the order is NOT what CMS itself passes (see 'cms_comparator').
        # Every deployed problem on these types was written to this order
        # (verified 2026-08-29/30, doc/decisions.md) — do NOT change.
        return [checker.to_s, input_file, output_file, ans_file]
      when 'cms_comparator'
        # User's checker, CMS-native argv order (input, CORRECT, USER) — this is
        # what CMS itself invokes (cms/grading/steps/trusted.py), swapped from
        # custom_testlib's order. Same result protocol as custom_testlib: exit 0,
        # score on stdout, comment on stderr (see process_result_cms).
        return [checker.to_s, input_file, ans_file, output_file]
      when 'custom_cafe'
        # User's checker. Receives <lang> <tc_num> <in> <out> <ans> 10.
        # Output is two lines: line1 CORRECT/INCORRECT/COMMENT:, line2 score
        # (note: score is divided by 10 in process_result_cafe).
        return [checker.to_s, @envelope.language.name, @testcase.num.to_s, input_file, output_file, ans_file, '10']
      when 'no_check'
        # Reachable here but NOT in the Dataset#evaluation_type enum — see doc.
        return []
      end
    end

    def process_result_cms(out, err)
      score = out.chomp.strip
      err = err.chomp.strip
      err = nil if ['translate:success', 'translate:wrong'].include? err   # remove CMS default "translate:success" and "translate:wrong" from the comment
      err = nil if err.nil? || Text.blank_string?(err)
      return CheckerResult.by_score(score: score, comment: err)
    end

    def process_result_cms_raw(out, err)
      score = out.chomp.strip.to_d
      err = err.chomp.strip
      err = nil if err.nil? || Text.blank_string?(err)
      return CheckerResult.partial(score: score, comment: err)
    end

    def process_result_cafe(out, err)
      arr = out.split("\n")
      if arr.count < 2
        return CheckerResult.grader_error(comment: '(cafe-checker) output from checker is malformed')
      end
      score = arr[1].to_d/10
      if arr[0].upcase == "CORRECT"
        return CheckerResult.correct(score: score)
      elsif arr[0].upcase == "INCORRECT"
        return CheckerResult.wrong(score: score)
      elsif arr[0].split(':')[0].upcase == 'COMMENT'
        comment = arr[0][8...]
        return CheckerResult.partial(score: score, comment: comment)
      else
        return CheckerResult.grader_error(comment: '(cafe-checker) output from checker is malformed')
      end
    end

    # out and err are the checker's stdout and stderr. A byte sequence that
    # is not valid in their encoding becomes U+FFFD (String#scrub) before
    # any parsing, so such output is read like any other; valid output is
    # unchanged.
    def process_result(evaluation_type, out, err, status)
      out = out.to_s.scrub
      err = err.to_s.scrub
      case evaluation_type
      when 'default', 'exact', 'relative'
        # these standard check return 0 when correct
        if status.exitstatus == 0
          return CheckerResult.correct
        else
          return CheckerResult.wrong
        end
      when 'postgres'
        return process_result_cms(out, err)
      when 'custom_testlib', 'custom_testlib_raw', 'custom_cafe', 'cms_comparator'
        if status.exitstatus == 0
          if evaluation_type == 'custom_testlib' || evaluation_type == 'cms_comparator'
            return process_result_cms(out, err)
          elsif evaluation_type == 'custom_testlib_raw'
            return process_result_cms_raw(out, err)
          else
            return process_result_cafe(out, err)
          end
        else
          comment = "ERROR IN CHECKER!!!\n-- stderr --\n#{err}-- status -- #{status}"
          return CheckerResult.grader_error(comment: comment)
        end
      when 'no_check'
        return CheckerResult.partial(score: 0)
      else
        return CheckerResult.grader_error(comment: 'Unknown evaluation type')
      end
    end

    # check if required files, that are, output from submttion, answer from problem
    # and any other file is there
    def check_for_required_file(evaluation_type, paths)
      raise "Output file [#{paths.output_file.cleanpath}] does not exists" unless paths.output_file.exist?
      raise "Answer file [#{paths.answer_file.cleanpath}] does not exists" unless paths.answer_file.exist?
      if UPLOADED_TYPES.include?(evaluation_type) &&
          (@prob_checker_file.nil? || @prob_checker_file.exist? == false)
        raise CafeJudge::Error, "Checker file does not exists"
      end
    end

    private

    # The checker on the judge host, as every checker ran before the sandbox:
    # the argv with host paths, bounded by BoundedRun.
    def check_on_host(evaluation_type, paths)
      cmd = check_command(evaluation_type, paths.input_file, paths.output_file, paths.answer_file)

      # call the compare command (argv, no shell — see check_command)
      log "#{tag} check cmd: #{cmd.shelljoin}"
      out, err, status, timed_out = cmd.empty? ? ['', '', nil, false] : BoundedRun.call(cmd, timeout: @host.checker_timeout)
      return timed_out_result if timed_out

      process_result(evaluation_type, out, err, status)
    end

    # The uploaded checker in the job's box: today's argv with in-box paths,
    # its stdout and stderr through isolate's, the verdict from those and
    # isolate's meta. Sets the box up and cleans it.
    def check_in_box(evaluation_type, paths)
      testcase_dir = paths.answer_file.dirname.cleanpath
      meta_file = (paths.case_dir || paths.output_dir.dirname).cleanpath + META_FILE
      cmd = check_command(evaluation_type,
                          in_box(paths.input_file, testcase_dir, BOX_TESTCASE),
                          in_box(paths.output_file, paths.output_dir, BOX_OUTPUT),
                          in_box(paths.answer_file, testcase_dir, BOX_TESTCASE),
                          checker: BOX_CHECKER + @prob_checker_file.basename)
      log "#{tag} check cmd in the sandbox: #{cmd.shelljoin}"
      timeout = @host.checker_timeout
      FileUtils.rm_f(meta_file)

      @isolate.setup(false)
      begin
        out, err, _status, meta, timed_out =
          @isolate.run(cmd.shelljoin,
                       input: { "#{BOX_TESTCASE}": testcase_dir, "#{BOX_OUTPUT}": paths.output_dir.cleanpath,
                                "#{BOX_CHECKER}": @prob_checker_file.dirname.cleanpath },
                       output: {}, isolate_args: box_isolate_args, meta: meta_file,
                       time_limit: timeout, cpu_kill: timeout, wall_limit: timeout,
                       mem_limit: @host.checker_memory_mb, cg: false, bound: timeout + 10, max_output: READ_LIMIT)
      ensure
        @isolate.cleanup(false)
      end
      box_result(evaluation_type, meta || {}, timed_out, out.to_s, err.to_s)
    end

    # BOX_OPTIONS, the host's own, the cap on what the checker writes
    def box_isolate_args
      args = BOX_OPTIONS.dup
      host_options = @host.isolate_options_for('checker')
      args << host_options unless Text.blank_string?(host_options)
      args + ["-f #{WRITE_CAP_KB}"]
    end

    # isolate's meta decides: TO (the box's limit) or the outer bound is
    # today's timeout; XX, or no meta at all, is the sandbox's failure, on
    # this testcase only; anything else is the checker's own exit, with its
    # stdout and stderr (isolate's, under -s).
    def box_result(evaluation_type, meta, timed_out, out, err)
      status = meta['status'].to_s
      return timed_out_result if timed_out || status == 'TO'
      if status == 'XX' || meta.empty?
        message = meta['message'] || err.lines.map(&:strip).reject(&:empty?).first || 'isolate wrote no meta file'
        return CheckerResult.grader_error(comment: "(cafe-checker) sandbox failed: #{message}")
      end

      result = process_result(evaluation_type, out, err, box_status(meta))
      # exit 126 or 127 in the box: the checker, or the interpreter its first
      # line names, could not be started. The verdict is the usual
      # ERROR IN CHECKER; the comment says where to look, as the
      # initializer's does.
      if result.result == :grader_error && [126, 127].include?(meta['exitcode'].to_i) && meta['exitcode']
        result.comment += "\n(the checker or the interpreter its first line names is probably not visible in the box; " \
                          'run bin/rails engine:langcheck and bin/rails engine:detect)'
      end
      result
    end

    def box_status(meta)
      if meta['exitcode']
        BoxStatus.new(meta['exitcode'].to_i, "exit #{meta['exitcode'].to_i}")
      elsif meta['exitsig']
        BoxStatus.new(nil, "signal #{meta['exitsig'].to_i}")
      else
        BoxStatus.new(nil, "#{meta['status']} #{meta['message']}".strip)
      end
    end

    # this testcase only (`!`); the submission's other testcases still run
    def timed_out_result
      CheckerResult.grader_error(comment: "(cafe-checker) checker timed out after #{@host.checker_timeout} s")
    end

    # path (on the host, inside host_dir) as the box sees it under box_dir
    def in_box(path, host_dir, box_dir)
      relative = path.cleanpath.relative_path_from(host_dir.cleanpath)
      raise ArgumentError, "#{path} is not inside #{host_dir}, which the checker box mounts" if relative.to_s.start_with?('..')

      box_dir + relative
    end

    def tag = "Sub ##{@envelope.submission.id} Testcase: #{@testcase.id}"

    def describe(result)
      text = result[:result].to_s
      text += " comment: #{result[:comment]}" unless result[:comment].nil? || Text.blank_string?(result[:comment].to_s)
      text
    end

    def log(message, severity = Logger::INFO)
      @log&.call(message, severity)
    end
  end
end
