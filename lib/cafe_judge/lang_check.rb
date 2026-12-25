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
  # One more checks the box of dataset initializers (INITIALIZERS): a small
  # Ruby initializer, as every uploaded one is, run through
  # CafeJudge::InitializerRun. An initializer's exit status is not judged,
  # so without this row an interpreter the box cannot start would show only
  # as wrong answers on every testcase of its datasets.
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

    # pseudo-language => [the interpreter its `#!/usr/bin/env` line names, an
    # initializer that reads its three arguments as an uploaded one does (the
    # JSON of the testcase files, the config file, the work directory),
    # copies the testcase's input into the work directory, and prints the
    # INTERPRETER_MARK line, what `localhost` resolves to, and the sum of
    # the input copy's numbers; the prefix program]. Database initializers
    # connect to `localhost`, so it must resolve in the box, and they use
    # Pathname without requiring it (InitializerRun::RUBY_OPTIONS), as this
    # one does.
    INITIALIZERS = {
      'initializer:ruby' => ['ruby', <<~'RUBY', CHECKERS['checker:ruby'][2]]
        #!/usr/bin/env ruby
        require 'json'
        require 'yaml'
        require 'socket'
        require 'rbconfig'
        testcase = JSON.parse(ARGV[0])['testcases'].values.first
        YAML.load_file(ARGV[1])
        copy = Pathname.new(ARGV[2]) + 'input.txt'
        File.write(copy, File.read(testcase['inp_file']))
        puts ['cafe-judge-interpreter', File.realpath(RbConfig.ruby), File.realpath(RbConfig::CONFIG['prefix'])].join("\t")
        begin
          puts "localhost #{Addrinfo.getaddrinfo('localhost', nil, :INET, :STREAM).first&.ip_address}"
        rescue SocketError => e
          puts "localhost unresolved (#{e.message})"
        end
        puts File.read(copy).split.sum(&:to_i)
      RUBY
    }.freeze
    LOCALHOST = 'localhost 127.0.0.1'

    INPUT = "20 22\n"
    EXPECTED = '42'
    # Two rows check that this host's sandbox holds a box to its number of
    # processes (isolate --processes): `limit:compile` in the compile box
    # and `limit:run` in the run box, each with the options real grading
    # gives the box of the language named here, a compiled language whose
    # options mount nothing a host may lack. A shell script starts
    # background processes there, twice: half as many as the box may hold,
    # which must all start (the limit is not tighter than written), and a
    # few more than it may hold, which must not (the limit is enforced).
    # The compilers themselves staying under their numbers is what the
    # language rows show: each compiles in the same box.
    LIMITS = { 'limit:compile' => 'c', 'limit:run' => 'rust' }.freeze
    LIMIT_OVER = 8 # how many more than the limit the second run tries to start
    LIMIT_ALL = 'all-started'.freeze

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
    # 'exec_filename', 'need_cg', 'isolate_options' (a list), 'input_redirect', 'process_limit', 'compile_timeout_s',
    # 'compile_wall_s') plus 'ext', the extension of its source file. The
    # values are LanguageProfile's; the pretty name and the extension are the
    # app's (its Language rows), so the app passes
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

    def self.languages = PROGRAMS.keys + CHECKERS.keys + INITIALIZERS.keys + LIMITS.keys

    def run(languages = self.class.languages)
      languages.map { |name| check(name) }
    end

    def check(name)
      return check_checker(name) if CHECKERS.key?(name)
      return check_initializer(name) if INITIALIZERS.key?(name)
      return check_limit(name) if LIMITS.key?(name)

      key, source = PROGRAMS.fetch(name) { return Result.new(language: name, verdict: :fail, phase: :config, detail: "langcheck has no program for '#{name}' (it knows #{self.class.languages.join(', ')})") }
      path = @host.compiler(key)
      return not_configured(name, "no compiler path: worker.yml has no `compiler: #{key}:`, or the compiler is not installed (`bin/rails engine:detect` shows what can be added)") if path.empty?
      return not_configured(name, "compiler path #{path} (worker.yml `compiler: #{key}:`) does not exist") unless File.exist?(path)

      language = Envelope.stringify(@languages.call(name))
      options = [Array(language['isolate_options']).join(' '), @host.isolate_options_for(name)]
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
      said = result.comment.to_s.lines.map(&:strip).reject { |l| l.empty? || ['ERROR IN CHECKER!!!', '-- stderr --'].include?(l) }
      interpreter_verdict(name, 'checker', worked: result.result == :correct, ran: interpreter_reported(result.comment),
                                           found: found, prefix_program: prefix_program, options: options,
                                           failure: [result.result, *said.first(2)].join(' | '))
    rescue => e
      Result.new(language: name, verdict: :fail, phase: :config, detail: "#{e.class}: #{first_line(e.message)}", options: options)
    end

    # One INITIALIZERS row: the initializer on a one-testcase dataset,
    # through CafeJudge::InitializerRun as grading runs it (in the
    # initializer box, or on the host under `checker_sandbox: false`). It
    # passes when the initializer read its files, wrote its work directory,
    # found `localhost` and ran the interpreter this host's PATH gives, with
    # the same prefix. :not_configured when the host has no such
    # interpreter on its PATH.
    def check_initializer(name)
      program, script, prefix_program = INITIALIZERS.fetch(name)
      found = @which.call(program)
      return not_configured(name, "no #{program} on this host's PATH: a `#!/usr/bin/env #{program}` initializer cannot run here, in the sandbox or outside") if found.nil?

      options = @host.isolate_options_for('initializer')
      initializer = InitializerRun.new(envelope: initializer_envelope, host: @host,
                                       workspace: initializer_workspace(directory_for(name.tr(':', '_')), script),
                                       box_id: @box_id, log: @log, isolate: @isolate ? @isolate.call : new_isolate)
      begin
        initializer.run
      rescue InitializerRun::NotStarted
        nil # the interpreter verdict below names it, from the output
      rescue Error => e
        return Result.new(language: name, verdict: :fail, phase: :run, options: options, detail: Text.cut(e.message, 300))
      end
      out, err = initializer.output
      lines = out.lines.map(&:strip)
      ran = interpreter_reported(out)
      worked = lines.last == EXPECTED
      if worked && !lines.include?(LOCALHOST)
        where = @host.checker_sandbox? ? 'in the initializer box' : 'on the host (checker_sandbox: false)'
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "#{where} `localhost` is not 127.0.0.1 (#{lines.find { |l| l.start_with?('localhost') } || 'no answer'}): " \
                                  "the box's /etc is #{InitializerRun::ETC_DIR}, which every sandbox user must be able to read")
      end
      said = err.lines.map(&:strip).reject(&:empty?).first(2)
      interpreter_verdict(name, 'initializer', worked: worked, ran: ran, found: found, prefix_program: prefix_program,
                                               options: options, failure: said.empty? ? 'no output' : said.join(' | '))
    rescue => e
      Result.new(language: name, verdict: :fail, phase: :config, detail: "#{e.class}: #{first_line(e.message)}", options: options)
    end

    # One LIMITS row. Passes when the box let half its number of processes
    # start and stopped the script that tried LIMIT_OVER more than its number.
    def check_limit(name)
      language_name = LIMITS.fetch(name)
      language = Envelope.stringify(@languages.call(language_name))
      envelope = envelope_for(language_name, '', language: language)
      base = directory_for(name.tr(':', '_'))
      workspace = workspace_at(base)
      args = limit_box_args(name, envelope, workspace)
      options = args.join(' ')
      limit = args.join(' ')[/--processes=(\d+)/, 1]&.to_i
      box = name.delete_prefix('limit:')
      if limit.nil?
        return Result.new(language: name, verdict: :fail, phase: :config, options: options,
                          detail: "the #{box} box of #{language_name} has no --processes option: it may hold any number of processes")
      end

      under = limit / 2
      started, all = limit_probe(name, base, workspace, envelope, under)
      unless all
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "the #{box} box may hold #{limit} processes, but only #{started} of #{under} background processes started: " \
                                  'the limit is tighter than written (does something else run as the box user?)')
      end
      over = limit + LIMIT_OVER
      started, all = limit_probe(name, base, workspace, envelope, over)
      if all || started > limit
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "the #{box} box may hold #{limit} processes, but #{all ? "all #{over}" : started} background processes started: " \
                                  'this isolate does not enforce --processes')
      end
      Result.new(language: name, verdict: :pass, options: options,
                 detail: "#{under} of #{under} started under the limit of #{limit}; #{started} of #{over} over it")
    rescue => e
      Result.new(language: name, verdict: :fail, phase: :config, detail: "#{e.class}: #{first_line(e.message)}", options: options)
    end

    # The sandbox options real grading gives the box of a LIMITS row.
    def limit_box_args(name, envelope, workspace)
      if name == 'limit:compile'
        Compiler.for(envelope.language.name)
                .new(envelope: envelope, host: @host, workspace: workspace, box_id: @box_id, log: @log, isolate: new_isolate)
                .compile_isolate_args
      else
        Evaluator.new(envelope: envelope, host: @host, workspace: workspace, box_id: @box_id, log: @log, isolate: new_isolate)
                 .run_isolate_args
      end
    end

    # Runs the script that starts `count` background processes in the box of
    # a LIMITS row; returns [how many started, whether all did].
    def limit_probe(name, base, workspace, envelope, count)
      script = workspace.compile_dir + envelope.language.exec_filename
      FileUtils.rm_f(script)
      File.write(script, "#!/bin/sh\ni=0\nwhile [ $i -lt #{count} ]; do sleep 3 & i=$((i+1)); echo \"started $i\"; done\necho #{LIMIT_ALL}\n")
      script.chmod(0755)
      out = if name == 'limit:compile'
        isolate = @isolate ? @isolate.call : new_isolate
        isolate.setup(false)
        begin
          isolate.run("/bin/sh #{Shellwords.escape((BoxPaths::BIN + script.basename).to_s)}",
                      output: { "#{BoxPaths::BIN}": workspace.compile_dir.cleanpath },
                      isolate_args: limit_box_args(name, envelope, workspace), meta: base + 'limit_meta.txt',
                      time_limit: RUN_TIME_LIMIT, cpu_kill: Isolate.kill_point_for(RUN_TIME_LIMIT),
                      wall_limit: Isolate.wall_limit_for(RUN_TIME_LIMIT), mem_limit: RUN_MEMORY_LIMIT, cg: false).first
        ensure
          isolate.cleanup(false)
        end
      else
        run_program(base, workspace, envelope).first
      end
      lines = out.to_s.lines.map(&:strip)
      [lines.grep(/\Astarted \d+\z/).size, lines.include?(LIMIT_ALL)]
    end

    # The verdict of a CHECKERS or INITIALIZERS row, run in the box of that
    # kind (box: 'checker' or 'initializer'): pass when the script did its
    # job (worked) and ran the interpreter this host's PATH gives (found),
    # with the same prefix (real paths compared); a box that finds another
    # one on its PATH (the host's is not mounted), or the same binary
    # outside its virtualenv, runs another interpreter. failure: what the
    # script or the box said, for a script that did not do its job.
    def interpreter_verdict(name, box, worked:, ran:, found:, prefix_program:, options:, failure:)
      where = @host.checker_sandbox? ? "in the #{box} box" : 'on the host (checker_sandbox: false)'
      host_real = [File.exist?(found) ? File.realpath(found) : found, @prefix.call(found, prefix_program)]
      if worked && ran == host_real
        note = ("; checker_sandbox: false — uploaded #{box}s run on the host, not in the sandbox" unless @host.checker_sandbox?)
        return Result.new(language: name, verdict: :pass, options: options, detail: "ran #{ran.first} (prefix #{ran.last})#{note}")
      end
      if worked
        shown = ->(pair) { pair && pair.first ? "#{pair.first} (prefix #{pair.last || 'unknown'})" : 'an unknown interpreter' }
        return Result.new(language: name, verdict: :fail, phase: :run, options: options,
                          detail: "#{where} the script ran #{shown.call(ran)}, but this host's PATH gives " \
                                  "#{shown.call(host_real)}: mount its installation with `isolate_options: #{box}:` (bin/rails engine:detect)")
      end

      program = CHECKERS.merge(INITIALIZERS).fetch(name).first
      Result.new(language: name, verdict: :fail, phase: :run, options: options,
                 detail: Text.cut("#{program} (#{found} here), #{where}: #{failure} " \
                                  "— an interpreter outside /usr needs `isolate_options: #{box}:` (bin/rails engine:detect)", 300))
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
                        'isolate_options' => [], 'input_redirect' => true, 'process_limit' => 1, 'compile_process_limit' => 64, 'compile_timeout_s' => 1, 'compile_wall_s' => 1 },
        'dataset' => { 'id' => 0, 'problem_id' => 0, 'problem_name' => 'langcheck',
                       'time_limit' => RUN_TIME_LIMIT, 'cpu_kill_s' => Isolate.kill_point_for(RUN_TIME_LIMIT),
                       'wall_limit_s' => Isolate.wall_limit_for(RUN_TIME_LIMIT), 'memory_limit' => RUN_MEMORY_LIMIT,
                       'network_access' => false, 'evaluation_type' => 'custom_testlib', 'score_type' => 'sum',
                       'compilation_type' => 'self_contained', 'main_filename' => nil, 'initializer_filename' => nil,
                       'testcases' => [{ 'id' => 0, 'num' => 1 }] })
    end

    # The legacy layout of a one-testcase dataset under base, emptied of an
    # earlier check's files: problem/1/input/input.txt and
    # problem/1/answer.txt, the initializer and a config file in init/
    # (not the PostgreSQL one: no network), the host work directory work/.
    def initializer_workspace(base, script)
      FileUtils.rm_rf(base)
      problem = base + 'problem'
      init = base + 'init'
      [problem + '1/input', init, base + 'work'].each(&:mkpath)
      File.write(problem + '1/input' + BoxPaths::INPUT_FILE.basename, INPUT)
      File.write(problem + '1/answer.txt', "#{EXPECTED}\n")
      File.write(init + 'initializer', script)
      File.chmod(0o755, init + 'initializer')
      File.write(init + 'config.yml', "langcheck: true\n")
      paths = TestcasePaths.new(input_dir: problem + '1/input', input_file: problem + '1/input' + BoxPaths::INPUT_FILE.basename,
                                answer_file: problem + '1/answer.txt')
      Workspace.new(problem_dir: problem, init_dir: init, init_file: init + 'initializer', init_config_file: init + 'config.yml',
                    init_work_dir: base + 'work', testcases: { 1 => paths })
    end

    # What InitializerRun reads of a job envelope: a dataset of type default
    # with one testcase and an initializer.
    def initializer_envelope
      hash = checker_envelope.to_h
      Envelope.new(hash.merge('dataset' => hash['dataset'].merge('evaluation_type' => 'default', 'initializer_filename' => 'initializer',
                                                                  'testcases' => [{ 'id' => 1, 'num' => 1 }])))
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
