require 'test_helper'

# JudgeBase#isolate_options_by_lang (CafeJudge::LanguageProfile's built-in
# options plus the host's) is the per-language extra argv for
# isolate, applied to both the compile and the run sandbox (the library's
# CafeJudge::Compiler and CafeJudge::Evaluator build the same from the
# envelope and the HostConfig): the built-in options, then the host's own from
# worker.yml `isolate_options:`. Checker is the lightest class that mixes
# JudgeBase in.
class IsolateOptionsTest < ActiveSupport::TestCase
  setup do
    @judge = Checker.new('test-worker', 'test-box')
    @worker_conf = Rails.configuration.worker
    @saved = @worker_conf.to_h.slice(:isolate_options, :compiler_options)
    @worker_conf.delete(:isolate_options)
    @worker_conf.delete(:compiler_options)
  end

  teardown do
    %i[isolate_options compiler_options].each do |key|
      @saved.key?(key) ? @worker_conf[key] = @saved[key] : @worker_conf.delete(key)
    end
  end

  test "go raises the open-file limit above isolate's default of 64 (issue #40)" do
    opts = @judge.isolate_options_by_lang('go')
    assert_match(/--open-files=(\d+)/, opts)
    assert_operator opts[/--open-files=(\d+)/, 1].to_i, :>=, 512
    assert_includes opts, '--env=GOCACHE=/gocache'
  end

  test 'haskell may start threads: the GHC 9 runtime spawns a timer thread at start' do
    assert_includes @judge.isolate_options_by_lang('haskell').split, '-p'
  end

  test 'a Go compile gets more CPU time than the others, which keep 10 seconds' do
    assert_equal 30, @judge.compile_time_limit_by_lang('go')
    %w[cpp c java python pas haskell rust].each { |lang| assert_equal 10, @judge.compile_time_limit_by_lang(lang) }
  end

  test 'digital gets its /my_lib mount exactly once, as before the host config split' do
    jar = Rails.configuration.worker[:compiler][:digital]
    expected = "-p -d /etc --dir=/tmp:tmp -d /my_lib=#{Pathname.new(jar).dirname}"
    assert_equal expected, @judge.isolate_options_by_lang('digital')
    @worker_conf[:isolate_options] = { digital: '-d /my_lib=/x' }
    assert_equal '-p -d /etc --dir=/tmp:tmp -d /my_lib=/x', @judge.isolate_options_by_lang('digital')
    @worker_conf[:isolate_options] = { digital: '-d /etc/foo' }
    assert_equal "#{expected} -d /etc/foo", @judge.isolate_options_by_lang('digital')
  end

  test 'an unknown language gets no extra options' do
    assert_equal '', @judge.isolate_options_by_lang('brainfuck')
  end

  test 'without isolate_options in worker.yml a language gets exactly its built-in options' do
    assert_equal '-p -d /etc/alternatives', @judge.isolate_options_by_lang('java')
  end

  test "the host's isolate_options are added after the built-in ones, for that language only" do
    @worker_conf[:isolate_options] = { java: '-d /etc/java-21-openjdk' }
    assert_equal '-p -d /etc/alternatives -d /etc/java-21-openjdk', @judge.isolate_options_by_lang('java')
    assert_equal '-p -d /etc/alternatives', @judge.isolate_options_by_lang('rust')
  end

  test 'a host option for a language with no built-in options stands alone' do
    @worker_conf[:isolate_options] = { cpp: '-d /opt/extra' }
    assert_equal '-d /opt/extra', @judge.isolate_options_by_lang('cpp')
  end

  # the envelope engine:langcheck builds for a built-in program in the language
  def envelope_for(lang)
    CafeJudge::LangCheck.new(host: LegacyHost.config, languages: EnvelopeBuilder.method(:langcheck_language))
                        .envelope_for(lang, '')
  end

  # the library's run options (CafeJudge::Evaluator#run_isolate_args) for the language
  def run_isolate_args(lang, network: false)
    CafeJudge::Evaluator.new(envelope: envelope_for(lang), host: LegacyHost.config, box_id: 'test-box',
                             workspace: CafeJudge::Workspace.new(testcases: {}))
                        .run_isolate_args(network: network)
  end

  test 'the compile sandbox and the run sandbox both carry the host options' do
    @worker_conf[:isolate_options] = { java: '-d /etc/java-21-openjdk' }
    assert_includes run_isolate_args('java').join(' '), '-d /etc/java-21-openjdk'
  end

  test 'run_isolate_args adds --share-net only for a network run' do
    assert_not_includes run_isolate_args('cpp').join(' '), '--share-net'
    assert_equal 1, run_isolate_args('cpp', network: true).join(' ').scan('--share-net').size
  end

  test 'a language that already shares the network does not get --share-net twice' do
    assert_equal 1, run_isolate_args('postgres', network: true).join(' ').scan('--share-net').size
  end

  test 'the run sandbox has its own /dev and /dev/shm' do
    args = Evaluator.new('test-worker', 'test-box').run_isolate_args('cpp')
    assert_equal %w[--dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp], args[2, 3]
  end

  test 'no built-in language option binds the host /tmp' do
    saved = @worker_conf[:compiler][:digital]
    @worker_conf[:compiler][:digital] = '/opt/digital/Digital.jar'
    %w[haskell digital java python go rust].each do |lang|
      assert_no_match(%r{/tmp}, @judge.isolate_options_by_lang(lang), lang)
    end
  ensure
    @worker_conf[:compiler][:digital] = saved
  end

  # worker.yml `compiler_options:` — host-dependent compiler flags
  def pascal_command
    compiler = CafeJudge::Compiler::Pascal.new(envelope: envelope_for('pas'),
                                               host: LegacyHost.config, box_id: 'test-box',
                                               workspace: CafeJudge::Workspace.new(source_dir: Pathname.new('/w/source')))
    compiler.build_compile_command('/source/submission.pas', '/mybin/submission')
  end

  test 'the Pascal compile command starts with the compiler path from worker.yml `compiler: pas:`' do
    saved = @worker_conf[:compiler][:pas]
    @worker_conf[:compiler][:pas] = '/usr/bin/fpc'
    assert_equal '/usr/bin/fpc -O1 -XS -dCONTEST  -o/mybin/submission /source/submission.pas', pascal_command
  ensure
    @worker_conf[:compiler][:pas] = saved
  end

  test "the host's compiler_options for Pascal are passed to fpc" do
    @worker_conf[:compiler_options] = { pas: '-Fu/usr/lib/fpc/3.2.2/units/x86_64-linux/*' }
    assert_includes pascal_command, ' -O1 -XS -dCONTEST -Fu/usr/lib/fpc/3.2.2/units/x86_64-linux/* -o/mybin/submission '
  end
end
