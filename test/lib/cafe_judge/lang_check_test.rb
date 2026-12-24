require 'test_helper'
require_relative '../../support/initializer_box_on_host'

# CafeJudge::LangCheck (bin/rails engine:langcheck) compiles and runs a
# built-in program per language in the real sandbox. The sandbox itself
# cannot run in the test suite (no isolate on a CI box), so these cover what
# is decided before it starts, and that every program is wired to a compiler
# class. The language sections come from the app (EnvelopeBuilder), as the
# rake task passes them.
class LangCheckTest < ActiveSupport::TestCase
  def langcheck(compilers: {})
    host = CafeJudge::HostConfig.from_hash(Rails.configuration.worker.to_h.merge(compiler: compilers),
                                           builtin_checker_dir: Rails.root.join('lib/checker'))
    CafeJudge::LangCheck.new(host: host, languages: EnvelopeBuilder.method(:langcheck_language))
  end

  test 'a language with no compiler path in worker.yml is "not configured", not a failure' do
    r = langcheck.check('php')
    assert_equal :not_configured, r.verdict
    assert_match(/no compiler path: worker.yml has no `compiler: php:`/, r.detail)
  end

  test 'a compiler path that does not exist is "not configured"' do
    r = langcheck(compilers: { javac: '/nonexistent/bin/javac' }).check('java')
    assert_equal :not_configured, r.verdict
    assert_match(%r{/nonexistent/bin/javac .* does not exist}, r.detail)
  end

  test 'a language langcheck has no program for is a failure that names the known ones' do
    r = langcheck.check('cobol')
    assert_equal :fail, r.verdict
    assert_match(/no program for 'cobol'/, r.detail)
  end

  test 'run checks each requested language once, in order' do
    results = langcheck.run(%w[java cpp])
    assert_equal %w[java cpp], results.map(&:language)
    assert(results.all? { |r| r.verdict == :not_configured })
  end

  test 'every built-in program has a compiler class of its own and a path key the sample config defines' do
    sample = File.read(Rails.root.join('config', 'worker.yml.SAMPLE'))
    CafeJudge::LangCheck::PROGRAMS.each do |name, (key, _source)|
      assert_not_equal CafeJudge::Compiler::Blank, CafeJudge::Compiler.for(name), "#{name} has no real compiler class"
      assert_match(/^    #{key}: /, sample, "worker.yml.SAMPLE has no `compiler: #{key}:` for #{name}")
    end
  end

  test 'each compiler class reads the path key langcheck checks for its language' do
    CafeJudge::LangCheck::PROGRAMS.each do |name, (key, _source)|
      file = "lib/cafe_judge/compiler/#{CafeJudge::Compiler.for(name).name.demodulize.underscore}.rb"
      assert_match(/@host\.compiler\(:#{key}\)/, File.read(Rails.root.join(file)),
                   "#{name}: #{file} does not read @host.compiler(:#{key})")
    end
  end

  # The compile half runs on CafeJudge::Compiler, the run half with
  # CafeJudge::Evaluator's options; with a fake sandbox this shows they meet:
  # the run mounts at /mybin the directory the compile wrote into, and runs
  # the program the envelope names.
  def with_fake_sandbox(on_compile)
    Dir.mktmpdir('langcheck-') do |dir|
      conf = Rails.configuration.worker
      saved = conf[:directory][:judge_path]
      conf[:directory][:judge_path] = dir
      runs = []
      box = Object.new
      box.define_singleton_method(:path) { conf[:isolate_path] }
      box.define_singleton_method(:box_id) { 99 }
      box.define_singleton_method(:setup) { |_cg = false| nil }
      box.define_singleton_method(:cleanup) { |_cg = false| nil }
      box.define_singleton_method(:run) do |prog, **kw|
        runs << [prog, kw]
        next ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')
        next on_compile.call(kw[:output].values.first) if runs.size == 1

        File.write(Pathname.new(kw[:output].values.first) + 'stdout.txt', "42\n")
        ['', '', nil, {'exitcode' => 0}]
      end
      CafeJudge::Isolate.stub(:new, ->(**) { box }) { yield runs, Pathname.new(dir) }
    ensure
      conf[:directory][:judge_path] = saved
    end
  end

  test 'with a fake sandbox: compiled by the library, run from the same directory, a pass' do
    compiled = lambda do |mybin|
      File.write(Pathname.new(mybin) + 'a.out', 'BINARY')
      ['', '', nil, {'exitcode' => 0}]
    end
    with_fake_sandbox(compiled) do |runs, judge|
      result = langcheck(compilers: { cpp: '/bin/sh' }).check('cpp')
      assert_equal :pass, result.verdict, result.detail
      base = judge + 'isolate_submission' + 'langcheck_cpp'
      compile_prog, compile_kw = runs[0]
      assert_match %r{ -o /mybin/a\.out -iquote /source -iquote /source_manager -DEVAL -std=gnu\+\+17 -O2 -pipe -s -static /source/submission\.cpp\z},
                   compile_prog
      assert_equal({ '/mybin': base + 'compile' }, compile_kw[:output])
      assert_equal CafeJudge::LangCheck::PROGRAMS['cpp'].last, File.read(base + 'source' + 'submission.cpp')
      run_prog, run_kw = runs[2]
      assert_equal '/mybin/a.out 0', run_prog
      assert_equal base + 'compile', run_kw[:input][:'/mybin']
      assert_includes run_kw[:isolate_args].join(' '), '-o /output/stdout.txt'
    end
  end

  test 'with a fake sandbox: a compile error is a compile failure with the compiler output' do
    failed = ->(_mybin) { ['', "submission.cpp:1: error: boom\n", nil, {'exitcode' => 1}] }
    with_fake_sandbox(failed) do |runs, _judge|
      result = langcheck(compilers: { cpp: '/bin/sh' }).check('cpp')
      assert_equal [:fail, :compile], [result.verdict, result.phase]
      assert_equal 'submission.cpp:1: error: boom', result.detail
      assert_equal 2, runs.size, 'the compile and its chmod; nothing is run'
    end
  end

  # ---- the checker box: checker:ruby and checker:python ----

  # which: nil looks the interpreter up on this process's PATH, as `env` in
  # the fake box (which runs the script on the host) does
  # prefix: nil asks the interpreter on this host, as the rake task does
  def checker_langcheck(which: nil, box: CheckerBoxOnHost.new, host: {}, prefix: nil)
    @box = box
    conf = Rails.configuration.worker.to_h.merge(host)
    CafeJudge::LangCheck.new(host: CafeJudge::HostConfig.from_hash(conf, builtin_checker_dir: Rails.root.join('lib/checker')),
                             languages: ->(_) { flunk 'a checker row compiles nothing' }, which: which, isolate: -> { box },
                             prefix: prefix)
  end

  def ruby_here = File.realpath(CafeJudge::SandboxDetect.find_on_path('ruby'))
  def ruby_prefix_here = File.realpath(RbConfig::CONFIG['prefix'])

  def with_judge_dir
    Dir.mktmpdir('langcheck-checker-') do |dir|
      conf = Rails.configuration.worker
      saved = conf[:directory][:judge_path]
      conf[:directory][:judge_path] = dir
      yield Pathname.new(dir)
    ensure
      conf[:directory][:judge_path] = saved
    end
  end

  test 'the two checker rows come after the languages, each with a script for its interpreter, then the initializer row' do
    assert_equal CafeJudge::LangCheck::PROGRAMS.keys + %w[checker:ruby checker:python initializer:ruby limit:compile limit:run],
                 CafeJudge::LangCheck.languages
    assert_equal ['ruby', '#!/usr/bin/env ruby'], [CafeJudge::LangCheck::CHECKERS['checker:ruby'].first,
                                                   CafeJudge::LangCheck::CHECKERS['checker:ruby'][1].lines.first.strip]
    assert_equal '#!/usr/bin/env python3', CafeJudge::LangCheck::CHECKERS['checker:python'][1].lines.first.strip
  end

  test 'no such interpreter on the host is "not configured"' do
    r = checker_langcheck(which: ->(_) { }).check('checker:python')
    assert_equal :not_configured, r.verdict
    assert_match(/no python3 on this host's PATH/, r.detail)
    assert_empty @box.calls
  end

  test 'with a fake box: the Ruby script checker runs in the checker box, on the legacy layout, and passes' do
    with_judge_dir do |judge|
      r = checker_langcheck(host: { isolate_options: { checker: '-d /opt/ruby' } }).check('checker:ruby')
      assert_equal :pass, r.verdict, r.detail
      assert_equal "ran #{ruby_here} (prefix #{ruby_prefix_here})", r.detail, 'the interpreter the box ran, and its prefix'
      assert_equal '-d /opt/ruby', r.options
      run = @box.runs.first
      assert_equal %w[/cj/checker/checker /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt], run.prog.shellsplit
      base = judge + 'isolate_submission/langcheck_checker_ruby'
      assert_equal({ '/cj/tc': base + 'tc', '/cj/out': base + 'case/output', '/cj/checker': base + 'checker' }, run.input)
    end
  end

  test 'with a fake box: an interpreter the box cannot start is a run failure that points at the checker mount' do
    with_judge_dir do
      box = CheckerBoxOnHost.new(meta: { 'status' => 'RE', 'exitcode' => 127, 'message' => 'Exited with error status 127' })
      r = checker_langcheck(box: box, which: ->(program) { "/usr/bin/#{program}" }).check('checker:ruby')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_match %r{\Aruby \(/usr/bin/ruby here\), in the checker box: grader_error \| -- status -- exit 127 \| \(the checker or the interpreter .*engine:langcheck.* — }, r.detail
      assert_match(/isolate_options: checker:/, r.detail)
    end
  end

  test 'a box that ran another interpreter than the host PATH gives is a failure naming both' do
    with_judge_dir do
      r = checker_langcheck(which: ->(_) { '/bin/sh' }).check('checker:ruby')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_equal "in the checker box the script ran #{ruby_here} (prefix #{ruby_prefix_here}), but this host's PATH gives " \
                   "#{File.realpath('/bin/sh')} (prefix unknown): " \
                   'mount its installation with `isolate_options: checker:` (bin/rails engine:detect)', r.detail
    end
  end

  test 'the same interpreter with another prefix (a virtualenv the box does not see) is a failure' do
    with_judge_dir do
      r = checker_langcheck(prefix: ->(_path, _argv) { '/venv/elsewhere' }).check('checker:ruby')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_includes r.detail, "this host's PATH gives #{ruby_here} (prefix /venv/elsewhere)"
    end
  end

  test 'warnings the interpreter prints on stderr are ignored' do
    with_judge_dir do
      box = CheckerBoxOnHost.new
      box.define_singleton_method(:run) do |*, **|
        ["1\n", "a warning\ncafe-judge-interpreter\t/opt/py/bin/python3.12\t/opt/py\nanother\n", nil, { 'exitcode' => 0 }, false]
      end
      r = checker_langcheck(box: box, which: ->(_) { '/opt/py/bin/python3.12' }, prefix: ->(_path, _argv) { '/opt/py' })
          .check('checker:python')
      assert_equal [:pass, 'ran /opt/py/bin/python3.12 (prefix /opt/py)'], [r.verdict, r.detail]
    end
  end

  test 'with checker_sandbox: false the row runs the script on the host and says so' do
    with_judge_dir do
      r = checker_langcheck(host: { checker_sandbox: false }).check('checker:ruby')
      assert_equal :pass, r.verdict
      assert_match(/checker_sandbox: false/, r.detail)
      assert_empty @box.calls
    end
  end

  # ---- the initializer box: initializer:ruby ----

  def initializer_langcheck(box: InitializerBoxOnHost.new, **kw) = checker_langcheck(box: box, **kw)

  test 'the initializer row is a Ruby script, as every uploaded initializer is' do
    program, script, = CafeJudge::LangCheck::INITIALIZERS['initializer:ruby']
    assert_equal ['ruby', '#!/usr/bin/env ruby'], [program, script.lines.first.strip]
  end

  test 'no ruby on the host is "not configured" for the initializer row' do
    r = initializer_langcheck(which: ->(_) { }).check('initializer:ruby')
    assert_equal :not_configured, r.verdict
    assert_match(/no ruby on this host's PATH: a `#!\/usr\/bin\/env ruby` initializer/, r.detail)
    assert_empty @box.calls
  end

  test 'with a fake box: the Ruby initializer runs in the initializer box with its three arguments, and passes' do
    with_judge_dir do |judge|
      r = initializer_langcheck(host: { isolate_options: { initializer: '-d /opt/ruby' } }).check('initializer:ruby')
      assert_equal :pass, r.verdict, r.detail
      assert_equal "ran #{ruby_here} (prefix #{ruby_prefix_here})", r.detail
      assert_equal '-d /opt/ruby', r.options
      run = @box.runs.first
      argv = run.prog.shellsplit
      assert_equal ['/cj/init/initializer', '/cj/init/config.yml', '/cj/work'], argv.values_at(0, 2, 3)
      assert_equal({ 'testcases' => { '1' => { 'inp_file' => '/cj/problem/1/input/input.txt', 'ans_file' => '/cj/problem/1/answer.txt' } } },
                   JSON.parse(argv[1]))
      base = judge + 'isolate_submission/langcheck_initializer_ruby'
      assert_equal({ '/cj/problem': base + 'problem', '/cj/init': base + 'init', '/etc': CafeJudge::InitializerRun::ETC_DIR }, run.input)
      assert_not_includes run.isolate_args, '--share-net', 'a check needs no network'
    end
  end

  test 'with a fake box: an initializer the box cannot start is a run failure that points at the initializer mount' do
    with_judge_dir do
      box = InitializerBoxOnHost.new
      box.define_singleton_method(:run) do |*, **|
        ['', "/usr/bin/env: 'ruby': No such file or directory\n", nil, { 'status' => 'RE', 'exitcode' => 127 }, false]
      end
      r = initializer_langcheck(box: box, which: ->(program) { "/usr/bin/#{program}" }).check('initializer:ruby')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_equal "ruby (/usr/bin/ruby here), in the initializer box: /usr/bin/env: 'ruby': No such file or directory " \
                   '— an interpreter outside /usr needs `isolate_options: initializer:` (bin/rails engine:detect)', r.detail
    end
  end

  test 'with a fake box: localhost that does not resolve in the box is a failure naming the box /etc' do
    with_judge_dir do
      box = InitializerBoxOnHost.new
      ruby = ruby_here
      prefix = ruby_prefix_here
      box.define_singleton_method(:run) do |*, **|
        ["cafe-judge-interpreter\t#{ruby}\t#{prefix}\nlocalhost unresolved (no address)\n42\n", '', nil, { 'exitcode' => 0 }, false]
      end
      r = initializer_langcheck(box: box).check('initializer:ruby')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_equal "in the initializer box `localhost` is not 127.0.0.1 (localhost unresolved (no address)): the box's /etc is " \
                   "#{CafeJudge::InitializerRun::ETC_DIR}, which every sandbox user must be able to read", r.detail
    end
  end

  test 'with a fake box: a sandbox that could not run the initializer is a run failure with its message' do
    with_judge_dir do
      r = initializer_langcheck(box: InitializerBoxOnHost.new(meta: { 'status' => 'XX', 'message' => 'Cannot mount /x' }))
          .check('initializer:ruby')
      assert_equal [:fail, :run, 'dataset initializer could not run in the sandbox: Cannot mount /x'], [r.verdict, r.phase, r.detail]
    end
  end

  test 'with checker_sandbox: false the initializer row runs on the host and says so' do
    with_judge_dir do
      r = initializer_langcheck(host: { checker_sandbox: false }).check('initializer:ruby')
      assert_equal :pass, r.verdict, r.detail
      assert_match(/checker_sandbox: false — uploaded initializers run on the host/, r.detail)
      assert_empty @box.calls
    end
  end

  # A langcheck whose limit rows get scripted answers from the box:
  # probes is [[started, all], ...] in the order the row asks (under, over).
  def limit_langcheck(probes, host: {})
    conf = Rails.configuration.worker.to_h.merge(host)
    lc = CafeJudge::LangCheck.new(host: CafeJudge::HostConfig.from_hash(conf, builtin_checker_dir: Rails.root.join('lib/checker')),
                                  languages: EnvelopeBuilder.method(:langcheck_language))
    asked = []
    lc.define_singleton_method(:limit_probe) { |_name, _base, _workspace, _envelope, count| asked << count; probes.shift }
    [lc, asked]
  end

  test 'limit rows: half the number must start and more than the number must not; the numbers are the boxes own' do
    with_judge_dir do
      lc, asked = limit_langcheck([[32, true], [63, false], [32, true], [63, false]])
      compile, run = lc.check('limit:compile'), lc.check('limit:run')
      assert_equal %i[pass pass], [compile.verdict, run.verdict], [compile.detail, run.detail].inspect
      assert_equal [32, 72, 32, 72], asked
      assert_match(/32 of 32 started under the limit of 64; 63 of 72 over it/, compile.detail)
      assert_includes compile.options, '--processes=64'
      assert_includes run.options, '--processes=64'
    end
  end

  test 'limit rows read the number the host gives the box' do
    with_judge_dir do
      lc, asked = limit_langcheck([[150, true], [299, false]], host: { compile_process_limits: { c: 300 } })
      assert_equal :pass, lc.check('limit:compile').verdict
      assert_equal [150, 308], asked
    end
  end

  test 'limit rows: a box that lets every process start does not enforce the limit' do
    with_judge_dir do
      lc, = limit_langcheck([[32, true], [72, true]])
      r = lc.check('limit:compile')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_match(/does not enforce --processes/, r.detail)
    end
  end

  test 'limit rows: a box that stops processes under its number is tighter than written' do
    with_judge_dir do
      lc, asked = limit_langcheck([[10, false]])
      r = lc.check('limit:run')
      assert_equal [:fail, :run], [r.verdict, r.phase]
      assert_match(/only 10 of 32 background processes started/, r.detail)
      assert_equal [32], asked, 'the second run is not tried'
    end
  end

  test 'the envelope of a built-in program answers what the compiler classes ask of a submission and its problem' do
    envelope = langcheck.envelope_for('java', 'src')
    assert_equal false, envelope.dataset.with_managers?
    assert_equal 'run.sh', envelope.language.exec_filename
    assert_equal 'submission.java', envelope.submission.source_filename
    assert_equal 'src', envelope.submission.source_bytes
    assert_equal '-d /etc/alternatives', envelope.language.isolate_options, 'the language part only; the host adds its own'
    assert_equal [10, 21, true], [envelope.language.compile_timeout_s, envelope.language.compile_wall_s, envelope.language.need_cg]
    assert_equal CafeJudge::LanguageProfile.for('java').process_limit, envelope.language.process_limit
    assert CafeJudge::Envelope.validate!(envelope.to_h)
  end
end
