require 'pathname'
require 'fileutils'
require 'shellwords'
require 'logger'

module CafeJudge
  # Compiles and runs one tiny built-in program per language in the real
  # sandbox of this host, to answer "does language X grade here?" without a
  # problem, a dataset, a submission row or the web server. Entry point:
  # `bin/rails engine:langcheck` (lib/tasks/engine.rake).
  #
  # Why it exists: engine:smoke regrades an existing C++/C/Python submission, so
  # a language nobody had a passing submission in could stay broken unnoticed —
  # Java failed every compile on cp-grader for 15 months (a host-dependent
  # sandbox mount, see CafeJudge::SandboxDetect), Pascal and PHP never compiled at all.
  #
  # It drives the same sandbox calls as real grading — Compiler#compile_in_sandbox
  # with the language's own subclass, on an envelope built here from PROGRAMS,
  # and Evaluator#run_isolate_args — so a pass here means the compiler path,
  # the isolate options and the run script all work. It does not cover the
  # dataset download, the upload of the compiled files, or the checker;
  # engine:smoke does.
  #
  # Two pseudo-languages check the box uploaded checkers run in (CHECKERS):
  # a small script checker, `#!/usr/bin/env ruby` or `python3` as most
  # uploaded ones are, run through CafeJudge::Checker in that box. It fails
  # when the box cannot find or start the interpreter the host has — a
  # missing mount (`isolate_options: checker:`, see `bin/rails
  # engine:detect`) shows here, not as `!` on every testcase of a student.
  class LangCheck
    # language name => [key of the compiler path in worker.yml, source]
    # Every program reads two integers and prints their sum.
    PROGRAMS = {
      'cpp' => [:cpp, <<~SRC],
        #include <iostream>
        int main() { long long a, b; std::cin >> a >> b; std::cout << a + b << std::endl; }
      SRC
      'c' => [:c, <<~SRC],
        #include <stdio.h>
        int main() { long long a, b; if (scanf("%lld %lld", &a, &b) != 2) return 1; printf("%lld\\n", a + b); return 0; }
      SRC
      'python' => [:python, <<~SRC],
        a, b = map(int, input().split())
        print(a + b)
      SRC
      'ruby' => [:ruby, <<~SRC],
        a, b = $stdin.gets.split.map(&:to_i)
        puts a + b
      SRC
      'java' => [:javac, <<~SRC],
        import java.util.Scanner;
        public class Main {
          public static void main(String[] args) {
            Scanner sc = new Scanner(System.in);
            System.out.println(sc.nextLong() + sc.nextLong());
          }
        }
      SRC
      'haskell' => [:haskell, <<~SRC],
        main :: IO ()
        main = interact $ \\s -> show (sum (map read (words s) :: [Integer])) ++ "\\n"
      SRC
      'rust' => [:rust, <<~SRC],
        use std::io::Read;
        fn main() {
            let mut s = String::new();
            std::io::stdin().read_to_string(&mut s).unwrap();
            let sum: i64 = s.split_whitespace().map(|x| x.parse::<i64>().unwrap()).sum();
            println!("{}", sum);
        }
      SRC
      'go' => [:go, <<~SRC],
        package main

        import "fmt"

        func main() {
        	var a, b int64
        	fmt.Scan(&a, &b)
        	fmt.Println(a + b)
        }
      SRC
      'pas' => [:pas, <<~SRC],
        var a, b: int64;
        begin
          read(a, b);
          writeln(a + b);
        end.
      SRC
      'php' => [:php, <<~SRC]
        <?php
        fscanf(STDIN, "%d %d", $a, $b);
        echo $a + $b, "\\n";
      SRC
    }.freeze

    # pseudo-language => [the interpreter its `#!/usr/bin/env` line names, a
    # custom_testlib checker: input, output, answer; 1 when the output's
    # words are the answer's, and on stderr (the comment) a line
    # INTERPRETER_MARK, the real path of the interpreter that ran it and the
    # real path of its prefix (a virtualenv's for a Python run from one),
    # tab-separated], and the program that prints the prefix on this host.
    # The Python one also writes a temporary file, as uploaded checkers may.
    INTERPRETER_MARK = 'cafe-judge-interpreter'
    CHECKERS = {
      'checker:ruby' => ['ruby', <<~'RUBY', ['-e', 'require "rbconfig"; print File.realpath(RbConfig::CONFIG["prefix"])']],
        #!/usr/bin/env ruby
        require 'rbconfig'
        $stderr.puts ['cafe-judge-interpreter', File.realpath(RbConfig.ruby), File.realpath(RbConfig::CONFIG['prefix'])].join("\t")
        output, answer = ARGV[1, 2].map { |name| File.read(name).split }
        puts(output == answer ? 1 : 0)
      RUBY
      'checker:python' => ['python3', <<~'PYTHON', ['-c', 'import os, sys; print(os.path.realpath(sys.prefix), end="")']]
        #!/usr/bin/env python3
        import os, sys, tempfile
        tempfile.TemporaryFile().write(b'scratch')
        print('cafe-judge-interpreter', os.path.realpath(sys.executable), os.path.realpath(sys.prefix), sep='\t', file=sys.stderr)
        print(1 if open(sys.argv[2]).read().split() == open(sys.argv[3]).read().split() else 0)
      PYTHON
    }.freeze

    INPUT = "20 22\n"
    EXPECTED = '42'
    RUN_TIME_LIMIT = 5     # seconds; a cold JVM needs most of one
    RUN_MEMORY_LIMIT = 512 # MB
    PROTOCOL = 1           # of the envelope (EnvelopeBuilder::PROTOCOL in the app)

    # The judge directory layout of the legacy chain (Grader::JudgeSubmissionPath
    # and what prepare_submission_directory makes under a submission's directory).
    SUBMISSION_DIR = 'isolate_submission'
    SOURCE_DIR = 'source'
    MANAGER_DIR = 'source_manager'
    COMPILE_DIR = 'compile'
    COMPILE_RESULT_DIR = 'compile_result'

    # verdict: :pass, :fail or :not_configured. phase: :config, :compile or :run.
    Result = Struct.new(:language, :verdict, :phase, :detail, :options, keyword_init: true)

    # languages: a callable, language name -> Hash: the envelope's language
    # section for a program in that language ('name', 'pretty_name',
    # 'exec_filename', 'need_cg', 'isolate_options', 'compile_timeout_s',
    # 'compile_wall_s') plus 'ext', the extension of its source file. The
    # library has no table of languages of its own yet; the app passes
    # EnvelopeBuilder.method(:langcheck_language).
    # log: nil or a callable ->(message, severity = Logger::INFO).
    # which: program name -> its path on this host's PATH, or nil (for the
    # checker rows; SandboxDetect.find_on_path by default).
    # isolate: a callable -> the box to use (a test's fake); by default a
    # CafeJudge::Isolate on box_id.
    # prefix: (interpreter path, its CHECKERS prefix program) -> the real path
    # of its prefix on this host, or nil; by default it runs the interpreter.
    def initialize(host:, languages:, box_id: 99, log: nil, which: nil, isolate: nil, prefix: nil)
      @host = host
      @languages = languages
      @box_id = box_id
      @log = log
      @which = which || ->(program) { SandboxDetect.find_on_path(program) }
      @isolate = isolate
      @prefix = prefix || lambda do |path, argv|
        out, _err, status, timed_out = BoundedRun.call([path, *argv], timeout: 20)
        out.strip if status&.success? && !timed_out
      end
    end

    def self.languages = PROGRAMS.keys + CHECKERS.keys

    def run(languages = self.class.languages)
      languages.map { |name| check(name) }
    end

    def check(name)
      return check_checker(name) if CHECKERS.key?(name)

      key, source = PROGRAMS.fetch(name) { return Result.new(language: name, verdict: :fail, phase: :config, detail: "langcheck has no program for '#{name}' (it knows #{self.class.languages.join(', ')})") }
      path = @host.compiler(key)
      return not_configured(name, "no compiler path: worker.yml has no `compiler: #{key}:`, or the compiler is not installed (`bin/rails engine:detect` shows what can be added)") if path.empty?
      return not_configured(name, "compiler path #{path} (worker.yml `compiler: #{key}:`) does not exist") unless File.exist?(path)

      language = Envelope.stringify(@languages.call(name))
      options = [language['isolate_options'], @host.isolate_options_for(name)]
                .reject { |part| part.nil? || Text.blank_string?(part) }.join(' ')

      envelope = envelope_for(name, source, language: language)
      base = directory_for(name)
      workspace = workspace_at(base)
      compiled, messages = compile(envelope, workspace)
      unless compiled.ok
        # some compilers (fpc, php) report on stdout, and isolate's own line
        # ("Exited with error status 1") says little without it
        said = [compiled.message, messages].flat_map { |t| t.to_s.lines }.map(&:strip).reject(&:empty?).uniq
        return Result.new(language: name, verdict: :fail, phase: :compile, options: options,
                          detail: said.empty? ? 'the compiler failed with no message' : Text.cut(said.first(3).join(' | '), 300))
      end

      output, err, meta = run_program(base, workspace, envelope)
      unless blank_value?(meta['status'])
        detail = "isolate status #{meta['status']}: #{meta['message']} #{first_line(blank_value?(output) ? err : output)}".strip
        return Result.new(language: name, verdict: :fail, phase: :run, detail: detail, options: options)
      end
      unless output.strip == EXPECTED
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "expected #{EXPECTED.inspect}, the program printed #{first_line(output).inspect}")
      end
      Result.new(language: name, verdict: :pass, options: options)
    rescue => e
      Result.new(language: name, verdict: :fail, phase: :config, detail: "#{e.class}: #{first_line(e.message)}", options: options)
    end

    # One CHECKERS row: the script checker on a testcase whose output is the
    # answer, through CafeJudge::Checker as grading runs it (in the checker
    # box, or on the host under `checker_sandbox: false`). It passes when the
    # checker says correct AND ran the interpreter this host's PATH gives,
    # with the same prefix (real paths compared): a box that finds another
    # one on its PATH (the host's is not mounted), or the same binary
    # outside its virtualenv, grades with a different interpreter. Other
    # lines on its stderr (warnings) are ignored.
    # :not_configured when the host has no such interpreter on its PATH: a
    # checker naming it cannot run here at all.
    def check_checker(name)
      program, script, prefix_program = CHECKERS.fetch(name)
      found = @which.call(program)
      return not_configured(name, "no #{program} on this host's PATH: a `#!/usr/bin/env #{program}` checker cannot run here, in the sandbox or outside") if found.nil?

      options = @host.isolate_options_for('checker')
      base = directory_for(name.tr(':', '_'))
      workspace, testcase = checker_workspace(base, script)
      checker = Checker.new(envelope: checker_envelope, host: @host, workspace: workspace, log: @log,
                            isolate: @isolate ? @isolate.call : new_isolate)
      result = checker.check(testcase)
      where = @host.checker_sandbox? ? 'in the checker box' : 'on the host (checker_sandbox: false)'
      host_real = [File.exist?(found) ? File.realpath(found) : found, @prefix.call(found, prefix_program)]
      ran = interpreter_reported(result.comment)
      if result.result == :correct && ran == host_real
        note = ("; checker_sandbox: false — uploaded checkers run on the host, not in the sandbox" unless @host.checker_sandbox?)
        return Result.new(language: name, verdict: :pass, options: options, detail: "ran #{ran.first} (prefix #{ran.last})#{note}")
      end
      if result.result == :correct
        shown = ->(pair) { pair && pair.first ? "#{pair.first} (prefix #{pair.last || 'unknown'})" : 'an unknown interpreter' }
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "#{where} the script ran #{shown.call(ran)}, but this host's PATH gives " \
                                  "#{shown.call(host_real)}: mount its installation with `isolate_options: checker:` (bin/rails engine:detect)")
      end

      said = result.comment.to_s.lines.map(&:strip).reject { |l| l.empty? || ['ERROR IN CHECKER!!!', '-- stderr --'].include?(l) }
      Result.new(language: name, verdict: :fail, phase: :run, options: options,
                 detail: Text.cut("#{program} (#{found} here), #{where}: #{[result.result, *said.first(2)].join(' | ')} " \
                                  '— an interpreter outside /usr needs `isolate_options: checker:` (bin/rails engine:detect)', 300))
    rescue => e
      Result.new(language: name, verdict: :fail, phase: :config, detail: "#{e.class}: #{first_line(e.message)}", options: options)
    end

    # [interpreter, prefix] from the INTERPRETER_MARK line of a CHECKERS
    # script's stderr, or nil.
    def interpreter_reported(comment)
      line = comment.to_s.lines.map(&:strip).find { |l| l.start_with?("#{INTERPRETER_MARK}\t") }
      line&.split("\t")&.drop(1)&.first(2)
    end

    # The job envelope of one built-in program: a plain (not with-managers)
    # problem, the source as submission.<the language's extension>.
    def envelope_for(name, source, language: @languages.call(name))
      section = Envelope.stringify(language)
      ext = section.delete('ext')
      Envelope.new(
        'protocol' => PROTOCOL,
        'job' => { 'kind' => 'grade', 'requires' => ["lang:#{name}"] },
        'submission' => { 'id' => 0, 'language' => name,
                          'source' => { 'inline' => source, 'filename' => "submission.#{ext}" } },
        'language' => section,
        'dataset' => { 'id' => 0, 'problem_id' => 0, 'problem_name' => 'langcheck',
                       'time_limit' => RUN_TIME_LIMIT, 'cpu_kill_s' => Isolate.kill_point_for(RUN_TIME_LIMIT),
                       'wall_limit_s' => Isolate.wall_limit_for(RUN_TIME_LIMIT), 'memory_limit' => RUN_MEMORY_LIMIT,
                       'network_access' => false, 'evaluation_type' => 'default', 'score_type' => 'sum',
                       'compilation_type' => 'self_contained', 'main_filename' => nil, 'initializer_filename' => nil,
                       'testcases' => [] })
    end

    private

    # The check's own directory under the judge path, where grading would put
    # a submission with the id langcheck_<name>.
    def directory_for(name)
      @host.judge_dir + SUBMISSION_DIR + "langcheck_#{name}"
    end

    # The compile directories under base, created as prepare_submission_directory
    # creates them and emptied of an earlier check's files.
    def workspace_at(base)
      workspace = Workspace.new(source_dir: base + SOURCE_DIR, manager_dir: base + MANAGER_DIR,
                                compile_dir: base + COMPILE_DIR, compile_result_dir: base + COMPILE_RESULT_DIR,
                                testcases: {})
      workspace.compile_dir.mkpath
      workspace.compile_dir.chmod(0777)
      [workspace.compile_result_dir, workspace.source_dir, workspace.manager_dir].each(&:mkpath)
      [workspace.source_dir, workspace.compile_dir].each { |dir| FileUtils.rm_rf(dir.children) }
      workspace
    end

    def new_isolate = Isolate.new(path: @host.isolate_path, box_id: @box_id, log: @log)

    # The legacy layout of one testcase under base, emptied of an earlier
    # check's files: tc/input/input.txt and tc/answer.txt, the program's
    # output in case/output, the script alone in checker/. Returns
    # [Workspace, the testcase].
    def checker_workspace(base, script)
      FileUtils.rm_rf(base)
      tc = base + 'tc'
      output_dir = base + 'case' + 'output'
      checker_file = base + 'checker' + 'checker'
      [tc + 'input', output_dir, checker_file.dirname].each(&:mkpath)
      File.write(tc + 'input' + BoxPaths::INPUT_FILE.basename, INPUT)
      File.write(tc + 'answer.txt', "#{EXPECTED}\n")
      File.write(output_dir + BoxPaths::STDOUT_FILE.basename, "#{EXPECTED}\n")
      File.write(checker_file, script)
      File.chmod(0o755, checker_file)
      paths = TestcasePaths.new(input_dir: tc + 'input', input_file: tc + 'input' + BoxPaths::INPUT_FILE.basename,
                                answer_file: tc + 'answer.txt', case_dir: base + 'case', output_dir: output_dir,
                                output_file: output_dir + BoxPaths::STDOUT_FILE.basename)
      testcase = Envelope::TestcaseInfo.new(id: 0, num: 1, code_name: nil, group: 1, weight: 1, input: nil, answer: nil)
      [Workspace.new(checker_file: checker_file, testcases: { 0 => paths }), testcase]
    end

    # What Checker reads of a job envelope, for a custom_testlib dataset.
    def checker_envelope
      Envelope.new(
        'protocol' => PROTOCOL,
        'job' => { 'kind' => 'grade', 'requires' => [] },
        'submission' => { 'id' => 0, 'language' => 'checker', 'source' => { 'inline' => '', 'filename' => 'none' } },
        'language' => { 'name' => 'checker', 'pretty_name' => 'checker', 'exec_filename' => 'none', 'need_cg' => false,
                        'isolate_options' => '', 'compile_timeout_s' => 1, 'compile_wall_s' => 1 },
        'dataset' => { 'id' => 0, 'problem_id' => 0, 'problem_name' => 'langcheck',
                       'time_limit' => RUN_TIME_LIMIT, 'cpu_kill_s' => Isolate.kill_point_for(RUN_TIME_LIMIT),
                       'wall_limit_s' => Isolate.wall_limit_for(RUN_TIME_LIMIT), 'memory_limit' => RUN_MEMORY_LIMIT,
                       'network_access' => false, 'evaluation_type' => 'custom_testlib', 'score_type' => 'sum',
                       'compilation_type' => 'self_contained', 'main_filename' => nil, 'initializer_filename' => nil,
                       'testcases' => [{ 'id' => 0, 'num' => 1 }] })
    end

    # The library's compile, minus the configuration check (done by #check)
    # and the post_compile wrapping. Returns [CompileResult, the compiler's
    # stderr and stdout].
    def compile(envelope, workspace)
      need_cg = envelope.language.need_cg
      isolate = new_isolate
      compiler = Compiler.for(envelope.language.name)
                         .new(envelope: envelope, host: @host, workspace: workspace, box_id: @box_id,
                              log: @log, isolate: isolate)
      isolate.setup(need_cg)
      begin
        compiler.write_source
        out, err, status, meta = compiler.compile_in_sandbox(need_cg)
      ensure
        isolate.cleanup(need_cg)
      end
      result = compiler.check_compile_result(out, err, status, meta)
      compiler.post_compile if result.ok
      [result, [err, out].map(&:to_s).reject(&:empty?).join("\n")]
    end

    # Runs what the compile left in compile_dir, with the run options of real
    # grading (Evaluator#run_isolate_args); returns [program output, isolate
    # stderr, meta]. base is the check's directory.
    def run_program(base, workspace, envelope)
      language = envelope.language
      need_cg = language.need_cg
      isolate = new_isolate
      evaluator = Evaluator.new(envelope: envelope, host: @host, workspace: workspace, box_id: @box_id,
                                log: @log, isolate: isolate)
      isolate.setup(need_cg)
      begin
        io_path = base + 'langcheck'
        input_path = io_path + 'input'
        output_path = io_path + 'output'
        [input_path, output_path].each(&:mkpath)
        output_path.chmod(0777)
        File.write(input_path + BoxPaths::INPUT_FILE.basename, INPUT)
        output_file = output_path + BoxPaths::STDOUT_FILE.basename
        FileUtils.rm_f(output_file)
        # the files the compiler wrote belong to the sandbox user and were made
        # 0777 inside it; the run script post_compile wrote is ours and is not
        FileUtils.chmod('a+x', workspace.compile_dir.children.select { |f| (stat = f.lstat).file? && stat.owned? })

        executable = BoxPaths::BIN + language.exec_filename
        output = { "#{BoxPaths::OUTPUT}": output_path }
        _out, err, _status, meta = isolate.run("#{Shellwords.escape(executable.to_s)} 0",
                                               input: { "#{BoxPaths::INPUT}": input_path,
                                                        "#{BoxPaths::BIN}": workspace.compile_dir.cleanpath },
                                               output: output,
                                               isolate_args: evaluator.run_isolate_args,
                                               meta: io_path + 'meta.txt',
                                               time_limit: RUN_TIME_LIMIT, cpu_kill: Isolate.kill_point_for(RUN_TIME_LIMIT),
                                               wall_limit: Isolate.wall_limit_for(RUN_TIME_LIMIT),
                                               mem_limit: RUN_MEMORY_LIMIT, cg: need_cg)
        isolate.run("/usr/bin/chmod 0666 #{BoxPaths::STDOUT_FILE}", output: output, meta: nil, cg: need_cg)
      ensure
        isolate.cleanup(need_cg)
      end
      [output_file.exist? ? File.read(output_file) : '', err, meta]
    end

    def not_configured(name, detail)
      Result.new(language: name, verdict: :not_configured, phase: :config, detail: detail)
    end

    # Object#blank? of ActiveSupport for what reaches it here: nil or a String.
    def blank_value?(text) = text.nil? || Text.blank_string?(text.to_s)

    def first_line(text)
      Text.cut(text.to_s.lines.map(&:strip).reject(&:empty?).first.to_s, 200)
    end
  end
end
