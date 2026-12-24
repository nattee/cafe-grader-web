require 'test_helper'

class CafeJudgeHostConfigTest < ActiveSupport::TestCase
  H = CafeJudge::HostConfig

  def conf(extra = {})
    H.from_hash({ compiler: { cpp: '/usr/bin/g++', digital: '/opt/dig/Digital.jar' }, isolate_path: '/usr/local/bin/isolate',
                  directory: { judge_path: '/j' } }.merge(extra), builtin_checker_dir: '/c')
  end

  test('defaults') do
    c = conf
    assert_equal 30, c.checker_timeout
    assert_equal 120, c.initializer_timeout
    assert_equal 2048, c.checker_memory_mb
    assert c.checker_sandbox?
    assert_equal({}, c.sandbox_network)
  end

  test('compile_process_limits: the number written for a language, nil for the others') do
    assert_nil conf.compile_process_limit_for('go')
    c = conf(compile_process_limits: { go: 1024, 'java' => 300 }, process_limits: { go: 7 })
    assert_equal [1024, 300, nil], [c.compile_process_limit_for('go'), c.compile_process_limit_for(:java), c.compile_process_limit_for('cpp')]
    assert_equal 7, c.process_limit_for('go'), 'the run number is its own'
  end

  test('process_limits: the number written for a language, nil for the others; string or symbol keys') do
    assert_nil conf.process_limit_for('java')
    c = conf(process_limits: { java: 512, 'go' => 300 })
    assert_equal [512, 300, nil], [c.process_limit_for('java'), c.process_limit_for(:go), c.process_limit_for('cpp')]
    assert_equal 'many', conf(process_limits: { java: 'many' }).process_limit_for('java'), 'kept as written; the Evaluator refuses it'
  end

  test('limits override') do
    c = conf(limits: { checker_timeout: 5, initializer_timeout: 7 })
    assert_equal 5, c.checker_timeout
    assert_equal 7, c.initializer_timeout
  end

  test('checker_sandbox false') { assert_not conf(checker_sandbox: false).checker_sandbox? }
  test('string keys work') { assert_equal '/usr/bin/g++', H.from_hash({ 'compiler' => { 'cpp' => '/usr/bin/g++' } }, builtin_checker_dir: '/c').compiler(:cpp) }
  test('missing compiler is empty string') { assert_equal '', conf.compiler(:php) }
  test('paths') do
    assert_equal Pathname.new('/j'), conf.judge_dir
    assert_equal Pathname.new('/c'), conf.builtin_checker_dir
    assert_equal '/usr/local/bin/isolate', conf.isolate_path
  end
  test('host options are stripped strings') { assert_equal '-d /etc/java-21-openjdk', conf(isolate_options: { java: ' -d /etc/java-21-openjdk ' }).isolate_options_for('java') }
  test('digital gets the jar directory as /my_lib') { assert_equal '-d /my_lib=/opt/dig', conf.isolate_options_for('digital') }
  test('digital: a /my_lib mount written by hand is not doubled') { assert_equal '-d /my_lib=/x', conf(isolate_options: { digital: '-d /my_lib=/x' }).isolate_options_for('digital') }
  test('digital: the derived mount comes before the host options') { assert_equal '-d /my_lib=/opt/dig -d /etc/foo', conf(isolate_options: { digital: '-d /etc/foo' }).isolate_options_for('digital') }
  test('digital: /my_library is not /my_lib') { assert_equal '-d /my_lib=/opt/dig -d /my_library=/y', conf(isolate_options: { digital: '-d /my_library=/y' }).isolate_options_for('digital') }
  test('digital: --dir=/my_lib counts as mounted') { assert_equal '--dir=/my_lib=/x', conf(isolate_options: { digital: '--dir=/my_lib=/x' }).isolate_options_for('digital') }
  test('compiler value is stripped') { assert_equal '/usr/bin/g++', conf(compiler: { cpp: ' /usr/bin/g++ ' }).compiler(:cpp) }
  test('digital without a jar path adds nothing') { assert_equal '', H.from_hash({}, builtin_checker_dir: '/c').isolate_options_for('digital') }
  test('compiler options') { assert_equal '-Fu/x', conf(compiler_options: { pas: ' -Fu/x ' }).compiler_options_for('pas') }
end
