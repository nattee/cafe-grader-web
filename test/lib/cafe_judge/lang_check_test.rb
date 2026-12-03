require 'test_helper'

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

  test 'the envelope of a built-in program answers what the compiler classes ask of a submission and its problem' do
    envelope = langcheck.envelope_for('java', 'src')
    assert_equal false, envelope.dataset.with_managers?
    assert_equal 'run.sh', envelope.language.exec_filename
    assert_equal 'submission.java', envelope.submission.source_filename
    assert_equal 'src', envelope.submission.source_bytes
    assert_equal '-p -d /etc/alternatives', envelope.language.isolate_options, 'the language part only; the host adds its own'
    assert_equal [10, 21, true], [envelope.language.compile_timeout_s, envelope.language.compile_wall_s, envelope.language.need_cg]
    assert CafeJudge::Envelope.validate!(envelope.to_h)
  end
end
