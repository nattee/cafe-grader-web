require 'pathname'
require 'fileutils'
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
    def initialize(host:, languages:, box_id: 99, log: nil)
      @host = host
      @languages = languages
      @box_id = box_id
      @log = log
    end

    def self.languages = PROGRAMS.keys

    def run(languages = self.class.languages)
      languages.map { |name| check(name) }
    end

    def check(name)
      key, source = PROGRAMS.fetch(name) { return Result.new(language: name, verdict: :fail, phase: :config, detail: "langcheck has no program for '#{name}' (it knows #{PROGRAMS.keys.join(', ')})") }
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
        FileUtils.chmod('a+x', workspace.compile_dir.children.select { |f| f.file? && f.owned? })

        executable = BoxPaths::BIN + language.exec_filename
        output = { "#{BoxPaths::OUTPUT}": output_path }
        _out, err, _status, meta = isolate.run("#{executable} 0",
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
