require 'test_helper'
require 'tmpdir'

# Pins, per language, what a compile does today, as literal strings: the
# sandbox calls (box set-up and clean-up, the compile command line with its
# mounts, limits and isolate options, the chmod run), the files written into
# the source, compile and compile-result directories, what is handed to the
# upload for the evaluate jobs, the columns written on the submission, and
# every error raised. Driven through the app's entry point
# (Compiler.get_compiler(sub).new(...).compile(sub, dataset)), whose signature
# the move of compilation into lib/cafe_judge keeps, so this file passes
# unchanged before and after it.
#
# Only the sandbox (CafeJudge::Isolate), the dataset download
# (prepare_worker_dataset) and the upload (upload_compiled_files) are fakes.
# The isolate part of a command line is compared with runs of spaces
# squeezed (the shell splits it into the same argv either way); the
# compiler's own command line is compared byte for byte.
class CompilePinTest < ActiveSupport::TestCase
  ISOLATE = '/usr/local/bin/isolate'.freeze
  BOX = 99

  # Records every call; `run` answers through the test's on_run callable and
  # records the exact command line the real CafeJudge::Isolate would execute.
  class FakeIsolate
    attr_reader :path, :box_id, :calls, :attached

    def initialize(real, on_run)
      @real = real
      @on_run = on_run
      @calls = []
      @attached = []
    end

    def attach(path, box_id)
      @attached << [path, box_id]
      @path = path
      @box_id = box_id
      self
    end

    def setup(cg = false)
      @calls << [:setup, cg]
      ['', '', nil]
    end

    def cleanup(cg = false)
      @calls << [:cleanup, cg]
      true
    end

    # the isolate part of the command with runs of spaces squeezed, the
    # program's own command line exactly as given
    def run(prog, **kw)
      head, tail = @real.command_for(prog, **kw).split(' -- ', 2)
      @calls << [:run, "#{head.squeeze(' ').strip} -- #{tail}"]
      return ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')

      @on_run.call(prog, kw)
    end
  end

  LANGS = { 'php' => %w[PHP php], 'haskell' => %w[Haskell hs], 'go' => %w[Go go], 'rust' => %w[Rust rs],
            'digital' => %w[Digital dig], 'postgres' => %w[PostgreSQL sql], 'archive' => %w[Archive zip],
            'text' => %w[Text txt] }.freeze

  COMPILERS = { cpp: 'g++', c: 'gcc', python: 'python3', ruby: 'ruby', javac: 'javac', java: 'java',
                digital: 'Digital.jar', haskell: 'ghc', php: 'php', pas: 'fpc', rust: 'rustc', go: 'go' }.freeze

  setup do
    @dir = Dir.mktmpdir('compile-pin-')
    @conf = Rails.configuration.worker
    @saved = @conf.to_h.slice(:compiler, :isolate_path, :isolate_options, :compiler_options).transform_values(&:dup)
    @saved_judge_path = @conf[:directory][:judge_path]
    @conf[:directory][:judge_path] = "#{@dir}/judge"
    FileUtils.mkdir_p("#{@dir}/bin")
    @conf[:compiler] = COMPILERS.to_h { |key, file| [key, "#{@dir}/bin/#{file}"] }
    COMPILERS.each_value { |file| FileUtils.touch("#{@dir}/bin/#{file}") }
    @conf[:isolate_path] = ISOLATE
    @conf[:isolate_options] = { java: '-d /etc/java-21-openjdk' }
    @conf[:compiler_options] = { pas: '-Fu/units/*' }

    @sub = submissions(:add1_by_admin)
    @dataset = datasets(:ds_add)
    @uploads = []
    @collected = []
    @prepared = []
  end

  teardown do
    %i[compiler isolate_path isolate_options compiler_options].each do |key|
      @saved.key?(key) ? @conf[key] = @saved[key] : @conf.delete(key)
    end
    @conf[:directory][:judge_path] = @saved_judge_path
    FileUtils.rm_rf(@dir)
  end

  def use(lang, source, with_managers: false, submission_filename: nil, main_filename: nil)
    language = Language.find_by(name: lang) ||
               Language.create!(name: lang, pretty_name: LANGS.fetch(lang)[0], ext: LANGS.fetch(lang)[1])
    @sub.update_columns(language_id: language.id, source: source)
    @sub.problem.update_columns(compilation_type: Problem.compilation_types[with_managers ? :with_managers : :self_contained],
                                submission_filename: submission_filename)
    @dataset.update_columns(main_filename: main_filename)
    @sub.reload
    @dataset.reload
  end

  def sub_dir = "#{@dir}/judge/isolate_submission/#{@sub.id}"
  def ds_dir = "#{@dir}/judge/isolate_problem/#{@dataset.problem.id}/dsid_#{@dataset.id}"

  def norm(text)
    text.gsub(sub_dir, 'SUB').gsub(ds_dir, 'DS').gsub("#{@dir}/bin", 'BIN')
  end

  # relative path => content (normalized), for every file under dir
  def tree(dir)
    return {} unless File.directory?(dir)

    Dir.glob('**/*', base: dir).sort.reject { |f| File.directory?(File.join(dir, f)) }
       .to_h { |f| [f, norm(File.binread(File.join(dir, f)).force_encoding(Encoding::UTF_8))] }
  end

  # A compiler run that ends with exit code 0, printing out/err, after
  # creating `produces` (file names) in the directory mounted at /mybin.
  def ok(out: 'compiled', err: '', produces: [])
    lambda do |_prog, kw|
      produces.each { |name| File.write(File.join(kw[:output].values.first.to_s, name), 'BINARY') }
      [out, err, nil, {'exitcode' => 0, 'time' => BigDecimal('0.5')}]
    end
  end

  def fails(out: '', err: 'error: expected ;')
    ->(_prog, _kw) { [out, err, nil, {'exitcode' => 1, 'status' => 'RE', 'message' => 'Exited with error status 1'}] }
  end

  def compile!(on_run: ok, managers: {}, pg_config: nil, chain_id: nil, upload: nil, dataset: @dataset, before_collect: nil)
    @fake = FakeIsolate.new(CafeJudge::Isolate.new(path: ISOLATE, box_id: BOX), on_run)
    fake = @fake
    prepared = @prepared
    uploads = @uploads
    collected = @collected
    compiler = Compiler.get_compiler(@sub).new('test-worker', BOX)
    compiler.define_singleton_method(:prepare_worker_dataset) do |ds, type|
      prepared << type
      prepare_dataset_directory(ds)
      managers.each { |name, text| File.write(@manager_path + name, text) }
      File.write(@prob_config_file, pg_config) if pg_config
    end
    compiler.define_singleton_method(:upload_compiled_files) do
      before_collect&.call(@compile_path)
      uploads << Dir.children(@compile_path).sort
      collected << compiled_files.map { |f| File.basename(f.path).tap { f.close } }.sort
      upload&.call
    end
    CafeJudge::Isolate.stub(:new, ->(path:, box_id:, log: nil) { fake.attach(path, box_id) }) do
      compiler.compile(@sub, dataset, chain_id: chain_id)
    end
  end

  def calls = @fake.calls.map { |name, arg| name == :run ? norm(arg) : [name, arg] }

  def chmod_run
    "#{ISOLATE} --run -b 99 -t 1 -x 1.2 -w 3 -m 1048576 -d /mybin=SUB/compile:rw -- /usr/bin/chmod -R 0777 /mybin"
  end

  def assert_compiled(result, message: 'compiled')
    assert_equal EngineResponse::Result.success(result_description: 'Compiled successfully'), result
    @sub.reload
    assert_equal 'compilation_success', @sub.status
    assert_equal message, @sub.compiler_message
    assert_equal [[ISOLATE, BOX]], @fake.attached.uniq
    assert_equal [:all], @prepared
  end

  def assert_compile_error(result, message)
    assert_equal EngineResponse::Result.success(result_description: 'Compilation error'), result
    @sub.reload
    assert_equal 'compilation_error', @sub.status
    assert_equal message, @sub.compiler_message
    assert_equal 0, @sub.points
    assert_equal 'Compilation error', @sub.grader_comment
    assert_in_delta Time.zone.now, @sub.graded_at, 60
    assert_empty @uploads, 'nothing is uploaded after a compilation error'
  end

  # ---- each language, successful compile ----

  test 'cpp' do
    use('cpp', "int main() { return 0; }\n")
    result = compile!(on_run: ok(produces: ['a.out']))
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager --processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -- ' \
                  'BIN/g++ -o /mybin/a.out -iquote /source -iquote /source_manager -DEVAL -std=gnu++17 -O2 -pipe -s -static /source/submission.cpp',
                  chmod_run, [:cleanup, false]], calls
    assert_equal({'submission.cpp' => "int main() { return 0; }\n"}, tree("#{sub_dir}/source"))
    assert_equal({'a.out' => 'BINARY'}, tree("#{sub_dir}/compile"))
    assert_equal({'compile_err' => '', 'compile_output' => 'compiled'}, tree("#{sub_dir}/compile_result"))
    assert_equal [['a.out']], @uploads
  end

  test 'cpp with managers: the main file is compiled with every .cpp of the source and manager directories' do
    use('cpp', "int solve() { return 1; }\n", with_managers: true, submission_filename: 'student.cpp', main_filename: 'main.cpp')
    result = compile!(on_run: ok(produces: ['a.out']),
                      managers: {'main.cpp' => "int main() {}\n", 'grader.cpp' => "// grader\n", 'grader.h' => "// h\n"})
    assert_compiled(result)
    assert_equal 'BIN/g++ -o /mybin/a.out -iquote /source -iquote /source_manager -DEVAL -std=gnu++17 -O2 -pipe -s -static ' \
                 '/source_manager/main.cpp /source/student.cpp /source_manager/grader.cpp',
                 calls[1].split(' -- ', 2).last
    assert_equal({'student.cpp' => "int solve() { return 1; }\n"}, tree("#{sub_dir}/source"))
  end

  test 'c' do
    use('c', "int main(void) { return 0; }\n")
    result = compile!(on_run: ok(produces: ['submission']))
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager --processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -- ' \
                  'BIN/gcc -o /mybin/submission -iquote /source -iquote /source_manager -DEVAL -std=gnu17 -O2 -pipe -s -static /source/submission.c',
                  chmod_run, [:cleanup, false]], calls
    assert_equal({'submission.c' => "int main(void) { return 0; }\n"}, tree("#{sub_dir}/source"))
    assert_equal [['submission']], @uploads
  end

  test 'python' do
    use('python', "print(int(input()) + 1)\n")
    result = compile!(on_run: ok(produces: ['cafe_code.pyc']))
    assert_compiled(result)
    assert_equal [[:setup, true],
                  "#{ISOLATE} --cg --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 --cg-mem 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /venv -E HOME -d /etc/alternatives --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1 -- ' \
                  "BIN/python3 -c \"import py_compile; py_compile.compile('/source/submission.py','/mybin/cafe_code.pyc')\"",
                  chmod_run, [:cleanup, true]], calls
    assert_equal({'submission.py' => "print(int(input()) + 1)\n"}, tree("#{sub_dir}/source"))
    assert_equal({'cafe_code.py' => "#!BIN/python3\nprint(int(input()) + 1)\n", 'cafe_code.pyc' => 'BINARY'},
                 tree("#{sub_dir}/compile"))
    assert_equal [%w[cafe_code.py cafe_code.pyc]], @uploads
  end

  test 'python with managers: the managers and the source are copied and a script runs the main file' do
    use('python', "def solve(): return 1\n", with_managers: true, submission_filename: 'student.py', main_filename: 'main.py')
    result = compile!(on_run: ok(produces: ['cafe_code.pyc']),
                      managers: {'main.py' => "import student\n", 'helper.py' => "X = 1\n"})
    assert_compiled(result)
    assert_equal "BIN/python3 -c \"import py_compile; py_compile.compile('/source_manager/main.py','/mybin/cafe_code.pyc')\"",
                 calls[1].split(' -- ', 2).last
    assert_equal({'cafe_code.py' => "#!/bin/sh\nBIN/python3 /mybin/main.py", 'cafe_code.pyc' => 'BINARY',
                  'helper.py' => "X = 1\n", 'main.py' => "import student\n", 'student.py' => "def solve(): return 1\n"},
                 tree("#{sub_dir}/compile"))
    assert_equal [%w[cafe_code.py cafe_code.pyc helper.py main.py student.py]], @uploads
  end

  test 'python: no .pyc is a compilation error with stderr as the message' do
    use('python', "print(\n")
    result = compile!(on_run: ok(out: 'out text', err: 'SyntaxError: bad'))
    assert_compile_error(result, 'SyntaxError: bad')
    assert_equal({}, tree("#{sub_dir}/compile"))
  end

  # ---- what the compile leaves is a regular file or it is not used ----

  # A compiler run that leaves, beside its program, a link to a scratch
  # file outside the compile directory and a fifo.
  def leaves_special_entries(program)
    lambda do |_prog, kw|
      mybin = kw[:output].values.first.to_s
      File.write(File.join(mybin, program), 'BINARY')
      File.symlink(@scratch, File.join(mybin, 'linked'))
      File.mkfifo(File.join(mybin, 'fifo'))
      [+'compiled', '', nil, {'exitcode' => 0, 'time' => BigDecimal('0.5')}]
    end
  end

  def scratch!
    @scratch = File.join(@dir, 'scratch.txt')
    File.write(@scratch, "scratch\n")
  end

  test 'only regular files are kept from the compile directory and collected for the upload' do
    scratch!
    use('c', "int main(void) { return 0; }\n")
    assert_compiled(compile!(on_run: leaves_special_entries('submission')))
    assert_equal [['submission']], @uploads, 'the link and the fifo are gone before the upload'
    assert_equal [['submission']], @collected
    assert_equal "scratch\n", File.read(@scratch)
  end

  test 'a run script is written as a new file, whatever the box left at its name' do
    scratch!
    use('ruby', "puts gets.to_i + 1\n")
    plant = lambda do |_prog, kw|
      File.symlink(@scratch, File.join(kw[:output].values.first.to_s, 'submission'))
      [+'compiled', '', nil, {'exitcode' => 0}]
    end
    assert_compiled(compile!(on_run: plant))
    assert_equal({'submission' => "#!BIN/ruby\nputs gets.to_i + 1\n"}, tree("#{sub_dir}/compile"))
    assert File.lstat("#{sub_dir}/compile/submission").file?
    assert_equal "scratch\n", File.read(@scratch)
  end

  test 'only regular files are collected for the upload: a directory, or a link made after the check, is not' do
    scratch!
    use('c', "int main(void) { return 0; }\n")
    plant = ->(compile_path) { File.symlink(@scratch, File.join(compile_path, 'late')) }
    assert_compiled(compile!(on_run: lambda { |_prog, kw|
      mybin = kw[:output].values.first.to_s
      File.write(File.join(mybin, 'submission'), 'BINARY')
      FileUtils.mkdir_p(File.join(mybin, 'subdir'))
      [+'compiled', '', nil, {'exitcode' => 0}]
    }, before_collect: plant))
    assert_equal [%w[late subdir submission]], @uploads
    assert_equal [['submission']], @collected
  end

  test 'the compile directory is emptied before the compile' do
    use('c', "int main(void) { return 0; }\n")
    FileUtils.mkdir_p("#{sub_dir}/compile/old")
    File.write("#{sub_dir}/compile/stale", 'old')
    seen = nil
    plain = ok(produces: ['submission'])
    assert_compiled(compile!(on_run: lambda { |prog, kw|
      seen = Dir.children(kw[:output].values.first.to_s)
      plain.call(prog, kw)
    }))
    assert_equal [], seen
    assert_equal [['submission']], @uploads
  end

  test 'ruby' do
    use('ruby', "puts gets.to_i + 1\n")
    result = compile!
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager --processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -- ' \
                  'BIN/ruby -c "/source/submission.rb"',
                  chmod_run, [:cleanup, false]], calls
    assert_equal({'submission' => "#!BIN/ruby\nputs gets.to_i + 1\n"}, tree("#{sub_dir}/compile"))
    assert_equal [['submission']], @uploads
  end

  test 'java: the public class names the file, the package line goes, a script runs the class' do
    use('java', "package demo.app;\npublic class Main {\n  public static void main(String[] args) {}\n}\n")
    result = compile!(on_run: ok(produces: ['Main.class']))
    assert_compiled(result)
    assert_equal [[:setup, true],
                  "#{ISOLATE} --cg --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 --cg-mem 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=256 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /etc/alternatives -d /etc/java-21-openjdk -- ' \
                  'BIN/javac -encoding utf8 /source/Main.java -d /mybin',
                  chmod_run, [:cleanup, true]], calls
    assert_equal({'Main.java' => "public class Main {\n\n  public static void main(String[] args) {}\n\n}\n",
                  'submission.java' => "package demo.app;\npublic class Main {\n  public static void main(String[] args) {}\n}\n"},
                 tree("#{sub_dir}/source"))
    assert_equal({'Main.class' => 'BINARY', 'run.sh' => "#!/bin/sh\njava -cp /mybin Main"}, tree("#{sub_dir}/compile"))
    assert_equal [%w[Main.class run.sh]], @uploads
  end

  test 'java without a public class is a grader error, and the box is cleaned up' do
    use('java', "class Hidden {}\n")
    error = assert_raises(GraderError) { compile! }
    assert_equal 'Cannot find a public class in the file', error.message
    assert_equal 'Cannot find a public class in the file', error.message_for_user
    assert_equal @sub.id, error.submission_id
    assert error.end_job
    assert error.update_submission
    assert_equal [[:setup, true], [:cleanup, true]], calls
    assert_empty @uploads
  end

  test 'digital' do
    use('digital', "<circuit/>\n")
    result = compile!
    assert_compiled(result)
    assert_equal [[:setup, true],
                  "#{ISOLATE} --cg --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 --cg-mem 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /etc --dir=/tmp:tmp -d /my_lib=BIN -- /usr/bin/echo ',
                  chmod_run, [:cleanup, true]], calls
    assert_equal '/usr/bin/echo ', calls[1].split(' -- ', 2).last
    assert_equal({'run.sh' => "#!/bin/sh\njava -cp /my_lib/Digital.jar CLI test -circ /mybin/submitted.dig -tests /input/input.txt\n",
                  'submitted.dig' => "<circuit/>\n"}, tree("#{sub_dir}/compile"))
    assert_equal({'submission.dig' => "<circuit/>\n"}, tree("#{sub_dir}/source"))
    assert_equal [%w[run.sh submitted.dig]], @uploads
  end

  # (bytes that are not UTF-8: test/lib/cafe_judge/compiler_test.rb)
  test 'digital: a circuit with a Thai label is copied byte for byte' do
    source = "<circuit><l>\u0E01\u0E32\u0E23</l></circuit>\n"
    use('digital', source)
    assert_compiled(compile!)
    assert_equal source.b, File.binread("#{sub_dir}/compile/submitted.dig")
  end

  test 'haskell' do
    use('haskell', "main = interact id\n")
    result = compile!(on_run: ok(produces: ['submission']))
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /var/lib/ghc --dir=/tmp:tmp -- ' \
                  'BIN/ghc -odir /mybin -outputdir /mybin -o /mybin/submission /source/submission.hs',
                  chmod_run, [:cleanup, false]], calls
    assert_equal [['submission']], @uploads
  end

  test 'php: lint, then a script with the php shebang' do
    use('php', "<?php echo 1;\n")
    result = compile!(on_run: ok(out: 'No syntax errors detected'))
    assert_compiled(result, message: 'No syntax errors detected')
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /etc/alternatives -- BIN/php -l /source/submission.php',
                  chmod_run, [:cleanup, false]], calls
    assert_equal({'submission' => "#!BIN/php\n<?php echo 1;\n"}, tree("#{sub_dir}/compile"))
    assert_equal [['submission']], @uploads
  end

  test 'php: a lint error is a compilation error with stdout as the message' do
    use('php', "<?php echo\n")
    result = compile!(on_run: fails(out: 'PHP Parse error: syntax error', err: 'Errors parsing'))
    assert_compile_error(result, 'PHP Parse error: syntax error')
  end

  test 'pascal: the host compiler option is on the command line' do
    use('pas', "begin writeln(1) end.\n")
    result = compile!(on_run: ok(produces: ['submission']))
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /etc/alternatives -- BIN/fpc -O1 -XS -dCONTEST -Fu/units/* -o/mybin/submission /source/submission.pas',
                  chmod_run, [:cleanup, false]], calls
    @conf[:compiler_options] = {}
    compile!(on_run: ok(produces: ['submission']))
    assert_equal 'BIN/fpc -O1 -XS -dCONTEST  -o/mybin/submission /source/submission.pas', calls[1].split(' -- ', 2).last
  end

  test 'rust' do
    use('rust', "fn main() {}\n")
    result = compile!(on_run: ok(produces: ['submission']))
    assert_compiled(result)
    assert_equal [[:setup, false],
                  "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /etc/alternatives -- BIN/rustc -o /mybin/submission -O /source/submission.rs',
                  chmod_run, [:cleanup, false]], calls
  end

  test 'go: 30 s of CPU for the compile' do
    use('go', "package main\nfunc main() {}\n")
    result = compile!(on_run: ok(produces: ['submission']))
    assert_compiled(result)
    assert_equal [[:setup, true],
                  "#{ISOLATE} --cg --run -b 99 --meta=SUB/compile_result/compile_meta -t 30 -x 30.2 -w 61 --cg-mem 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=512 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024 -- ' \
                  'BIN/go build -o /mybin/submission /source/submission.go',
                  chmod_run, [:cleanup, true]], calls
  end

  PG_CONFIG = "database_name: db1\nrun_database_user: u1\nrun_database_password: p1\ntable_name_translation:\n  - emp\n  - dept\n".freeze

  test 'postgres: an EXPLAIN file before, a ruby script that runs psql after' do
    use('postgres', 'SELECT name FROM emp;')
    result = compile!(pg_config: PG_CONFIG)
    assert_compiled(result)
    assert_equal [[:setup, true],
                  "#{ISOLATE} --cg --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 --cg-mem 1048576 " \
                  '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager ' \
                  '--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --share-net -- /usr/bin/echo ',
                  chmod_run, [:cleanup, true]], calls
    assert_equal({'explain.sql' => "\\set ON_ERROR_STOP\nEXPLAIN SELECT name FROM emp;", 'submission.sql' => 'SELECT name FROM emp;'},
                 tree("#{sub_dir}/source"))
    script = <<~'SCRIPT'
      #!BIN/ruby
      require 'open3'
      sql = <<-SQL
        SELECT name FROM emp;
      SQL
      table_name_translation = %w(emp dept)
      testcase_id = ARGV[0]

      #do the table name translation
      table_name_translation.each { |from| sql.gsub!(/#{from}/i,from+'_'+testcase_id.to_s) }

      cmd = '/usr/bin/psql postgres://u1:p1@127.0.0.1/db1 --csv'

      out,err,status = Open3.capture3(cmd, stdin_data: sql)
      puts out
    SCRIPT
    assert_equal({'submission' => script}, tree("#{sub_dir}/compile"))
    assert_equal [['submission']], @uploads
  end

  # --- a compile ended by a limit of the box (CafeJudge::CompileFault) ---

  def box_says(meta, err)
    ->(_prog, _kw) { ['', err, nil, meta] }
  end

  test 'compile CPU time used up: a compilation error whose message starts with what happened' do
    use('cpp', 'int main() {}')
    result = compile!(on_run: box_says({ 'status' => 'TO', 'message' => 'Time limit exceeded' }, 'Time limit exceeded'))
    assert_equal EngineResponse::Result.success(result_description: 'Compilation error'), result
    @sub.reload
    assert_equal %w[compilation_error] + ['Compilation error'], [@sub.status, @sub.grader_comment]
    assert_match(/\AThe compiler was stopped: it worked for more than 10 seconds of CPU time, the limit for compiling a C\+\+ submission\./,
                 @sub.compiler_message)
    assert @sub.compiler_message.end_with?('Time limit exceeded')
    assert_empty @uploads
  end

  test 'compile wall clock used up twice in a cgroup box with little CPU used: a grader error, "submit again" for the student' do
    use('java', 'public class A {}')
    status_before = @sub.status
    error = assert_raises(GraderError) do
      compile!(on_run: box_says({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => BigDecimal('2.5') },
                                'Time limit exceeded (wall clock)'))
    end
    assert_match(/ran out of wall-clock time \(21 s\) 2 times/, error.message)
    assert_match(/please submit again/, error.message_for_user)
    assert_equal [true, true, @sub.id], [error.end_job, error.update_submission, error.submission_id]
    assert_empty @uploads
    assert_equal status_before, @sub.reload.status, 'the grader loop writes grader_error from this error'
  end

  test 'compile wall clock used up twice without cgroups (C++): a compilation error that names both causes' do
    use('cpp', 'int main() {}')
    compile!(on_run: box_says({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => BigDecimal('0.005') },
                              'Time limit exceeded (wall clock)'))
    @sub.reload
    assert_equal 'compilation_error', @sub.status
    assert_match(/\AThe compiler was stopped: it had not finished after 21 seconds, 2 times\./, @sub.compiler_message)
  end

  test 'the compiler could not start a process: a grader error that tells the student to tell the staff' do
    use('cpp', 'int main() {}')
    error = assert_raises(GraderError) do
      compile!(on_run: box_says({ 'exitcode' => 1, 'status' => 'RE' },
                                "g++: fatal error: cannot execute 'as': vfork: Resource temporarily unavailable"))
    end
    assert_match(/under --processes=64 \(worker\.yml `compile_process_limits:`/, error.message)
    assert_match(/please tell the staff/, error.message_for_user)
  end

  test 'postgres without the dataset config file: the post_compile error names the submission and the language' do
    use('postgres', 'SELECT 1;')
    status_before = @sub.status
    error = assert_raises(GraderError) { compile! }
    assert_equal "Error during post_compile of Sub ##{@sub.id} (Language = postgres), " \
                 "msg = No such file or directory @ rb_check_realpath_internal - #{ds_dir}/initializers/postgresql_config.yml  ", error.message
    assert_equal error.message, error.message_for_user
    assert_equal @sub.id, error.submission_id
    assert_empty @uploads
    assert_equal status_before, @sub.reload.status
  end

  test 'archive and text compile to nothing' do
    %w[archive text].each do |lang|
      use(lang, "some text\n")
      FileUtils.rm_rf(sub_dir)
      @uploads.clear
      @prepared.clear
      result = compile!
      assert_compiled(result)
      ext = LANGS[lang][1]
      assert_equal [[:setup, false],
                    "#{ISOLATE} --run -b 99 --meta=SUB/compile_result/compile_meta -t 10 -x 10.2 -w 21 -m 1048576 " \
                    '-d /mybin=SUB/compile:rw -d /source=SUB/source -d /source_manager=DS/source_manager --processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -- /usr/bin/echo ',
                    chmod_run, [:cleanup, false]], calls
      assert_equal({"submission.#{ext}" => "some text\n"}, tree("#{sub_dir}/source"))
      assert_equal [[]], @uploads
    end
  end

  # ---- outcomes and errors shared by every language ----

  test 'a compile error stores stderr, zero points and the comment, and uploads nothing' do
    use('cpp', "int main( {\n")
    result = compile!(on_run: fails(out: 'some stdout', err: "main.cpp:1: error: expected ')'"))
    assert_compile_error(result, "main.cpp:1: error: expected ')'")
    assert_equal [[:setup, false], calls[1], chmod_run, [:cleanup, false]], calls
    assert_equal({'compile_err' => "main.cpp:1: error: expected ')'", 'compile_output' => 'some stdout'},
                 tree("#{sub_dir}/compile_result"))
  end

  test 'the compiler message is cut to 15,000 characters' do
    use('cpp', "int main() {}\n")
    compile!(on_run: ok(out: 'w' * 20_000, produces: ['a.out']))
    stored = @sub.reload.compiler_message
    assert_equal 15_000, stored.length
    assert_equal "#{'w' * 14_997}...", stored
    assert_equal 20_000, File.size("#{sub_dir}/compile_result/compile_output")
  end

  test 'the source file on disk is byte-identical to the stored source' do
    source = "// กข é\r\nint main() { return 0; }\n\n"
    use('cpp', source)
    compile!(on_run: ok(produces: ['a.out']))
    assert_equal source.b, File.binread("#{sub_dir}/source/submission.cpp")
  end

  test 'no compiler path is a grader error before anything is prepared' do
    use('php', "<?php\n")
    @conf[:compiler].delete(:php)
    error = assert_raises(GraderError) { compile! }
    assert_equal 'No compiler for php on this judge host: worker.yml has no `compiler: php:` path ' \
                 '(run `bin/rails engine:detect`, then `bin/rails engine:langcheck`)', error.message
    assert_equal 'The grader is not set up for PHP (this is not an error in your code; please tell the staff)',
                 error.message_for_user
    assert_equal @sub.id, error.submission_id
    assert_empty @fake.calls
    assert_empty @prepared
    assert_not File.exist?(sub_dir)
  end

  test 'a with-managers problem with no submission filename is a grader error' do
    use('cpp', "int f();\n", with_managers: true, submission_filename: '', main_filename: 'main.cpp')
    error = assert_raises(GraderError) { compile! }
    assert_equal 'Manager Error: no submission filename', error.message
    assert_equal @sub.id, error.submission_id
    assert_empty @uploads
    assert_not_includes @fake.calls.map(&:first), :run
  end

  test 'no dataset is a grader error' do
    use('cpp', "int main() {}\n")
    error = assert_raises(GraderError) { compile!(dataset: nil) }
    assert_equal "Sub ##{@sub.id} cannot find dataset ", error.message
    assert_equal @sub.id, error.submission_id
    assert_empty @fake.calls
  end

  test 'an unknown language is a grader error from get_compiler' do
    @sub.language.stub(:name, 'brainfuck') do
      error = assert_raises(GraderError) { Compiler.get_compiler(@sub) }
      assert_equal 'Unsupported language (brainfuck)', error.message
      assert_equal @sub.id, error.submission_id
    end
  end

  test 'a failed upload is a grader error' do
    use('cpp', "int main() {}\n")
    status_before = @sub.status
    boom = -> { raise Net::HTTPFatalError.new('500 "Internal Server Error"', nil) }
    error = assert_raises(GraderError) { compile!(on_run: ok(produces: ['a.out']), upload: boom) }
    assert_equal 'Error upload compiled file to server "500 "Internal Server Error""', error.message
    assert_equal @sub.id, error.submission_id
    assert_equal status_before, @sub.reload.status
  end

  test 'a superseded chain writes nothing and uploads nothing' do
    use('cpp', "int main() {}\n")
    status_before = @sub.status
    old = Job.create!(job_type: :compile, arg: @sub.id, status: :process)
    Job.create!(job_type: :compile, arg: @sub.id, status: :wait)
    result = compile!(on_run: ok(produces: ['a.out']), chain_id: old.id)
    assert_equal EngineResponse::Result.failure(error: Job::SUPERSEDED_RESULT), result
    assert_equal status_before, @sub.reload.status
    assert_empty @uploads
  end

  test 'a superseded chain whose post_compile would fail is still only superseded' do
    use('postgres', 'SELECT 1;')
    old = Job.create!(job_type: :compile, arg: @sub.id, status: :process)
    Job.create!(job_type: :compile, arg: @sub.id, status: :wait)
    result = compile!(chain_id: old.id)
    assert_equal EngineResponse::Result.failure(error: Job::SUPERSEDED_RESULT), result
  end
end
