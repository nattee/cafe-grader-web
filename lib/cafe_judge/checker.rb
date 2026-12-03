require 'bigdecimal'
require 'bigdecimal/util'
require 'shellwords'
require 'logger'

module CafeJudge
  # Compares one testcase's output with the expected answer and turns what
  # the comparison says into a CheckerResult. Reads the evaluation type from
  # an Envelope, the bound and the built-in checker programs from a
  # HostConfig, and the files from a Workspace the caller has filled: the
  # testcase's input, answer and output files (its TestcasePaths) and, for
  # the custom types, the dataset's checker program (checker_file).
  class Checker
    CUSTOM_TYPES = %w[custom_testlib custom_testlib_raw custom_cafe cms_comparator].freeze

    attr_reader :envelope, :host, :workspace

    # log: nil or a callable ->(message, severity = Logger::INFO).
    def initialize(envelope:, host:, workspace:, log: nil)
      @envelope = envelope
      @host = host
      @workspace = workspace
      @log = log
      @prob_checker_file = workspace.checker_file
    end

    # Runs the comparison for one testcase (an Envelope::TestcaseInfo, or
    # anything with id and num), bounded by host.checker_timeout. A checker
    # that runs past the bound is a grader error on this testcase only (`!`).
    # Raises RuntimeError when the output or the answer file is missing, and
    # CafeJudge::Error when a custom type has no checker file.
    def check(testcase)
      @testcase = testcase
      paths = @workspace.testcases.fetch(testcase.id)
      evaluation_type = @envelope.dataset.evaluation_type
      check_for_required_file(evaluation_type, paths)

      cmd = check_command(evaluation_type, paths.input_file, paths.output_file, paths.answer_file)

      # call the compare command (argv, no shell — see check_command)
      log "#{tag} check cmd: #{cmd.shelljoin}"
      timeout = @host.checker_timeout
      out, err, status, timed_out = cmd.empty? ? ['', '', nil, false] : BoundedRun.call(cmd, timeout: timeout)

      result = if timed_out
        # this testcase only (`!`); the submission's other testcases still run
        CheckerResult.grader_error(comment: "(cafe-checker) checker timed out after #{timeout} s")
      else
        process_result(evaluation_type, out, err, status)
      end
      log "#{tag} check result: #{describe(result)}"
      result
    end

    # Each branch produces the argv (an Array of Strings, run WITHOUT a shell)
    # that compares submission output to the expected answer. Semantics
    # documented in doc/dataset-scoring-and-evaluation.md — keep that file in
    # sync with this dispatch table when adding/changing evaluators.
    #
    # argv, not a command string: the custom checker keeps its uploaded
    # filename on the judge host, and a name like "checker (1)" inside a shell
    # string was parsed by the shell and failed every testcase (issue #49).
    def check_command(evaluation_type, input_file, output_file, ans_file)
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
        return [@prob_checker_file.to_s, input_file, output_file, ans_file]
      when 'cms_comparator'
        # User's checker, CMS-native argv order (input, CORRECT, USER) — this is
        # what CMS itself invokes (cms/grading/steps/trusted.py), swapped from
        # custom_testlib's order. Same result protocol as custom_testlib: exit 0,
        # score on stdout, comment on stderr (see process_result_cms).
        return [@prob_checker_file.to_s, input_file, ans_file, output_file]
      when 'custom_cafe'
        # User's checker. Receives <lang> <tc_num> <in> <out> <ans> 10.
        # Output is two lines: line1 CORRECT/INCORRECT/COMMENT:, line2 score
        # (note: score is divided by 10 in process_result_cafe).
        return [@prob_checker_file.to_s, @envelope.language.name, @testcase.num.to_s, input_file, output_file, ans_file, '10']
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

    def process_result(evaluation_type, out, err, status)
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
      if CUSTOM_TYPES.include?(evaluation_type) &&
          (@prob_checker_file.nil? || @prob_checker_file.exist? == false)
        raise CafeJudge::Error, "Checker file does not exists"
      end
    end

    private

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
