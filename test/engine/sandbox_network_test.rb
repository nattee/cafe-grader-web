require 'test_helper'

# The legacy host's side of the network gate (CafeJudge::SandboxNetwork, whose
# own tests are test/lib/cafe_judge/sandbox_network_test.rb): what a grader
# logs at start, the judge-log line of a gate that is not proven, and the
# compile options, which never carry the network.
class SandboxNetworkLegacyTest < ActiveSupport::TestCase
  FakeStatus = Struct.new(:success)
  class FakeStatus
    def success? = success
  end

  def with_allow_list(list)
    saved = Rails.configuration.worker[:sandbox_network]
    Rails.configuration.worker[:sandbox_network] = { allow: list }
    yield
  ensure
    saved.nil? ? Rails.configuration.worker.delete(:sandbox_network) : Rails.configuration.worker[:sandbox_network] = saved
    CafeJudge::SandboxNetwork.reset!
  end

  # keep isolate out of the self-test's own box
  def without_isolate(&block)
    runner = Object.new
    runner.define_singleton_method(:run_bounded) { |_cmd, timeout:| ['', '', FakeStatus.new(true), false] }
    CafeJudge::SandboxNetwork.stub(:bounded_runner, runner, &block)
  end

  test 'Grader#sandbox_network_summary covers not configured, proven, not proven and a bad block' do
    grader = Grader.allocate
    grader.instance_variable_set(:@box_id, 98)
    summary = lambda do |list, probe|
      without_isolate { with_allow_list(list) { CafeJudge::SandboxNetwork.stub(:probe, ->(**) { probe }) { grader.sandbox_network_summary } } }
    end
    assert_equal '0 address(es) allowed, gate not configured', summary.call([], :refused)
    assert_equal '1 address(es) allowed, gate proven', summary.call(['192.0.2.10:443'], :refused)
    assert_equal '1 address(es) allowed, gate NOT proven', summary.call(['192.0.2.10:443'], :connected)
    assert_match(/gate NOT proven \(.*db\.example\.org:5432/, summary.call(['db.example.org:5432'], :refused))
    CafeJudge::SandboxNetwork.reset!
    saved = Rails.configuration.worker[:sandbox_network]
    Rails.configuration.worker[:sandbox_network] = ['192.0.2.10:443']
    begin
      assert_match(/gate NOT proven \(sandbox_network must be a mapping/, grader.sandbox_network_summary)
    ensure
      saved.nil? ? Rails.configuration.worker.delete(:sandbox_network) : Rails.configuration.worker[:sandbox_network] = saved
    end
  end

  test 'a probe that is not refused is logged to the judge log, as the gate always was' do
    lines = []
    logger = Object.new
    logger.define_singleton_method(:add) { |sev, msg, tag = nil| lines << [sev, msg, tag] }
    JudgeLogger.stub(:logger, logger) do
      %i[connected error refused].each do |probe|
        without_isolate do
          with_allow_list(['192.0.2.10:443']) do
            CafeJudge::SandboxNetwork.stub(:probe, ->(**) { probe }) do
              LegacyHost::NetworkGate.gate_proven?(box_id: 98, host: LegacyHost.config)
            end
          end
        end
      end
    end
    assert_equal 2, lines.size
    assert_match(/:connected/, lines.first[1])
    assert_match(/:error/, lines.last[1])
    assert_equal [[Logger::WARN, 'SandboxNetwork']] * 2, lines.map { |sev, _msg, tag| [sev, tag] }
  end

  test 'the compiler run options for cpp carry no --share-net' do
    options = Compiler.new('test-worker', 'test-box').send(:isolate_options_by_lang, 'cpp')
    assert_not_includes options, '--share-net'
  end
end
