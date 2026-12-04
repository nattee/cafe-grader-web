require 'test_helper'

# The values of CafeJudge::LanguageProfile, written as literals from the
# methods it replaced (Problem#exec_filename, JudgeBase#isolate_need_cg_by_lang,
# #builtin_isolate_options, #compile_time_limit_by_lang, #input_redirect_by_lang,
# Compiler::COMPILER_PATH_KEYS and Compiler.for's case), before they changed.
class LanguageProfileTest < ActiveSupport::TestCase
  PYTHON_OPTIONS = '-p -d /venv -E HOME -d /etc/alternatives --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1'

  # name => [exec_filename, need_cg, isolate_options, compile_time_limit, input_redirect, compiler_keys, compiler_class_name]
  EXPECTED = {
    'cpp' => ['a.out', false, '', 10, true, %i[cpp], 'Cpp'],
    'c' => ['submission', false, '', 10, true, %i[c], 'C'],
    'python' => ['cafe_code.py', true, PYTHON_OPTIONS, 10, true, %i[python], 'Python'],
    'ruby' => ['submission', false, '', 10, true, %i[ruby], 'Ruby'],
    'java' => ['run.sh', true, '-p -d /etc/alternatives', 10, true, %i[javac], 'Java'],
    'digital' => ['run.sh', true, '-p -d /etc --dir=/tmp:tmp', 10, false, %i[digital], 'Digital'],
    'haskell' => ['submission', false, '-p -d /var/lib/ghc --dir=/tmp:tmp', 10, true, %i[haskell], 'Haskell'],
    'php' => ['submission', false, '-d /etc/alternatives', 10, true, %i[php], 'Php'],
    'pas' => ['submission', false, '-d /etc/alternatives', 10, true, %i[pas], 'Pascal'],
    'rust' => ['submission', false, '-p -d /etc/alternatives', 10, true, %i[rust], 'Rust'],
    'go' => ['submission', true, '-p -d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024', 30, true, %i[go], 'Go'],
    'postgres' => ['submission', false, '-p --share-net', 10, true, %i[ruby], 'Postgres'],
    'archive' => ['submission', false, '', 10, true, [], 'Blank'],
    'text' => ['submission', false, '', 10, true, [], 'Blank'],
    'brainfuck' => ['submission', false, '', 10, true, [], nil]
  }.freeze

  test 'every language has the values the old methods gave' do
    EXPECTED.each do |name, values|
      profile = CafeJudge::LanguageProfile.for(name)
      actual = [profile.exec_filename, profile.need_cg, profile.isolate_options, profile.compile_time_limit,
                profile.input_redirect, profile.compiler_keys, profile.compiler_class_name]
      assert_equal values, actual, name
      assert_equal name, profile.name
    end
  end

  test 'names lists the table, not the unknown name' do
    assert_equal EXPECTED.keys - ['brainfuck'], CafeJudge::LanguageProfile.names
  end

  test 'the JudgeBase methods and Problem#exec_filename forward to the profile' do
    judge = Checker.new('test-worker', 'test-box')
    EXPECTED.each do |name, (exec, cg, options, limit, redirect, _keys, _klass)|
      assert_equal exec, Problem.new.exec_filename(Language.new(name: name)), name
      assert_equal cg, judge.isolate_need_cg_by_lang(name), name
      assert_equal options, judge.builtin_isolate_options(name), name
      assert_equal limit, judge.compile_time_limit_by_lang(name), name
      assert_equal redirect, judge.input_redirect_by_lang(name), name
    end
  end

  test 'Compiler.for and COMPILER_PATH_KEYS follow the profile' do
    EXPECTED.each do |name, values|
      klass = values.last
      if klass
        assert_equal "CafeJudge::Compiler::#{klass}", CafeJudge::Compiler.for(name).name, name
      else
        assert_raises(CafeJudge::Error) { CafeJudge::Compiler.for(name) }
      end
    end
    assert_equal EXPECTED.reject { |_, v| v[5].empty? }.transform_values { |v| v[5] }, CafeJudge::Compiler::COMPILER_PATH_KEYS
  end

  test 'the table is frozen' do
    profile = CafeJudge::LanguageProfile.for('python')
    assert_predicate CafeJudge::LanguageProfile::TABLE, :frozen?
    assert_predicate profile.isolate_options, :frozen?
    assert_predicate profile.compiler_keys, :frozen?
  end

  test 'isolate_options_with puts the host options after the language ones, once, skipping blanks' do
    host = CafeJudge::HostConfig.new({ isolate_options: { java: '-d /etc/java-21-openjdk', cpp: '-d /opt/extra', c: '  ' } },
                                     builtin_checker_dir: '/x')
    java = CafeJudge::LanguageProfile.for('java')
    assert_equal '-p -d /etc/alternatives -d /etc/java-21-openjdk', java.isolate_options_with(host)
    assert_equal '-d /opt/extra', CafeJudge::LanguageProfile.for('cpp').isolate_options_with(host)
    assert_equal '', CafeJudge::LanguageProfile.for('c').isolate_options_with(host)
    assert_equal '', CafeJudge::LanguageProfile.for('checker').isolate_options_with(host)
  end

  test 'digital with a hand-written /my_lib mount gets one mount, with the derived one when none is written' do
    derived = CafeJudge::HostConfig.new({ compiler: { digital: '/opt/d/Digital.jar' } }, builtin_checker_dir: '/x')
    written = CafeJudge::HostConfig.new({ compiler: { digital: '/opt/d/Digital.jar' }, isolate_options: { digital: '-d /my_lib=/y' } },
                                        builtin_checker_dir: '/x')
    digital = CafeJudge::LanguageProfile.for('digital')
    assert_equal '-p -d /etc --dir=/tmp:tmp -d /my_lib=/opt/d', digital.isolate_options_with(derived)
    assert_equal '-p -d /etc --dir=/tmp:tmp -d /my_lib=/y', digital.isolate_options_with(written)
  end
end
