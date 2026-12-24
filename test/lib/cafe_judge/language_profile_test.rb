require 'test_helper'

# The values of CafeJudge::LanguageProfile, written as literals from the
# methods it replaced (Problem#exec_filename, JudgeBase#isolate_need_cg_by_lang,
# #builtin_isolate_options, #compile_time_limit_by_lang, #input_redirect_by_lang,
# Compiler::COMPILER_PATH_KEYS and Compiler.for's case), before they changed.
class LanguageProfileTest < ActiveSupport::TestCase
  PYTHON_OPTIONS = '-d /venv -E HOME -d /etc/alternatives --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1'

  # name => [exec_filename, need_cg, process_limit, isolate_options, compile_time_limit, input_redirect, compiler_keys,
  #          compiler_class_name]
  EXPECTED = {
    'cpp' => ['a.out', false, 1, '', 10, true, %i[cpp], 'Cpp'],
    'c' => ['submission', false, 1, '', 10, true, %i[c], 'C'],
    'python' => ['cafe_code.py', true, 64, PYTHON_OPTIONS, 10, true, %i[python], 'Python'],
    'ruby' => ['submission', false, 1, '', 10, true, %i[ruby], 'Ruby'],
    'java' => ['run.sh', true, 256, '-d /etc/alternatives', 10, true, %i[javac], 'Java'],
    'digital' => ['run.sh', true, 256, '-d /etc --dir=/tmp:tmp', 10, false, %i[digital], 'Digital'],
    'haskell' => ['submission', false, 64, '-d /var/lib/ghc --dir=/tmp:tmp', 10, true, %i[haskell], 'Haskell'],
    'php' => ['submission', false, 1, '-d /etc/alternatives', 10, true, %i[php], 'Php'],
    'pas' => ['submission', false, 1, '-d /etc/alternatives', 10, true, %i[pas], 'Pascal'],
    'rust' => ['submission', false, 64, '-d /etc/alternatives', 10, true, %i[rust], 'Rust'],
    'go' => ['submission', true, 256, '-d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024', 30, true, %i[go], 'Go'],
    'postgres' => ['submission', true, 64, '--share-net', 10, true, %i[ruby], 'Postgres'],
    'archive' => ['submission', false, 1, '', 10, true, [], 'Blank'],
    'text' => ['submission', false, 1, '', 10, true, [], 'Blank'],
    'brainfuck' => ['submission', false, 1, '', 10, true, [], nil]
  }.freeze

  test 'every language has the values the old methods gave' do
    EXPECTED.each do |name, values|
      profile = CafeJudge::LanguageProfile.for(name)
      actual = [profile.exec_filename, profile.need_cg, profile.process_limit, profile.isolate_options, profile.compile_time_limit,
                profile.input_redirect, profile.compiler_keys, profile.compiler_class_name]
      assert_equal values, actual, name
      assert_equal name, profile.name
    end
  end

  test 'compile box: 64 processes for every language, more for the two whose compiler grows with the cores' do
    limits = (EXPECTED.keys + ['checker']).to_h { |name| [name, CafeJudge::LanguageProfile.for(name).compile_process_limit] }
    assert_equal({ 'java' => 256, 'go' => 512 }, limits.reject { |_, n| n == 64 })
    assert_operator limits.size, :>=, 14
  end

  test 'no language leaves the number of processes open: a positive whole number each, and no bare -p among the options' do
    (EXPECTED.keys + ['checker']).each do |name|
      profile = CafeJudge::LanguageProfile.for(name)
      assert_kind_of Integer, profile.process_limit, name
      assert_operator profile.process_limit, :>=, 1, name
      words = profile.isolate_options.split
      assert_not_includes words, '-p', name
      assert_empty words.grep(/\A--processes/), "#{name}: the number lives in process_limit only"
    end
  end

  test 'names lists the table, not the unknown name' do
    assert_equal EXPECTED.keys - ['brainfuck'], CafeJudge::LanguageProfile.names
  end

  test 'Problem#exec_filename forwards to the profile' do
    EXPECTED.each do |name, (exec, *)|
      assert_equal exec, Problem.new.exec_filename(Language.new(name: name)), name
    end
  end

  test 'every compiler key LangCheck uses for a language is one the profile lists' do
    CafeJudge::LangCheck::PROGRAMS.each do |lang, (key, _source)|
      assert_includes CafeJudge::LanguageProfile.for(lang).compiler_keys, key, lang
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
    assert_equal EXPECTED.reject { |_, v| v[6].empty? }.transform_values { |v| v[6] }, CafeJudge::Compiler::COMPILER_PATH_KEYS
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
    assert_equal '-d /etc/alternatives -d /etc/java-21-openjdk', java.isolate_options_with(host)
    assert_equal '-d /opt/extra', CafeJudge::LanguageProfile.for('cpp').isolate_options_with(host)
    assert_equal '', CafeJudge::LanguageProfile.for('c').isolate_options_with(host)
    assert_equal '', CafeJudge::LanguageProfile.for('checker').isolate_options_with(host)
  end

  test 'digital with a hand-written /my_lib mount gets one mount, with the derived one when none is written' do
    derived = CafeJudge::HostConfig.new({ compiler: { digital: '/opt/d/Digital.jar' } }, builtin_checker_dir: '/x')
    written = CafeJudge::HostConfig.new({ compiler: { digital: '/opt/d/Digital.jar' }, isolate_options: { digital: '-d /my_lib=/y' } },
                                        builtin_checker_dir: '/x')
    digital = CafeJudge::LanguageProfile.for('digital')
    assert_equal '-d /etc --dir=/tmp:tmp -d /my_lib=/opt/d', digital.isolate_options_with(derived)
    assert_equal '-d /etc --dir=/tmp:tmp -d /my_lib=/y', digital.isolate_options_with(written)
  end
end
