require 'test_helper'
require 'tempfile'

# SandboxNetwork reads the host's allowed ip:port list from worker.yml and
# builds the nftables text that confines the sandbox users to it.
class SandboxNetworkTest < ActiveSupport::TestCase
  GOLDEN = <<~NFT
    table inet cafe_sandbox
    delete table inet cafe_sandbox
    table inet cafe_sandbox {
      chain output {
        type filter hook output priority 0; policy accept;
        meta skuid 60000-60999 ip daddr 192.0.2.10 tcp dport 443 accept
        meta skuid 60000-60999 ip daddr 192.0.2.11 tcp dport 8080 accept
        meta skuid 60000-60999 reject
      }
    }
  NFT

  test 'ruleset matches the golden text' do
    text = SandboxNetwork.ruleset(allow: [['192.0.2.10', 443], ['192.0.2.11', 8080]], uids: 60000..60999)
    assert_equal GOLDEN, text
  end

  test 'an empty list still yields the table with only the reject line' do
    text = SandboxNetwork.ruleset(allow: [], uids: 60000..60999)
    assert_includes text, "    meta skuid 60000-60999 reject\n"
    assert_not_includes text, 'daddr'
  end

  test 'allow_list is empty when the key is absent' do
    assert_equal [], SandboxNetwork.allow_list({})
    assert_equal [], SandboxNetwork.allow_list({ sandbox_network: {} })
  end

  test 'allow_list parses ip:port entries' do
    conf = { sandbox_network: { allow: ['192.0.2.10:443', '192.0.2.11:8080'] } }
    assert_equal [['192.0.2.10', 443], ['192.0.2.11', 8080]], SandboxNetwork.allow_list(conf)
  end

  %w[db.example.org:5432 192.0.2.10 [2001:db8::1]:443 192.0.2.10:70000 192.0.2.10:0 192.0.2.10:http].each do |entry|
    test "allow_list rejects #{entry} and names it" do
      error = assert_raises(SandboxNetwork::BadEntry) do
        SandboxNetwork.allow_list({ sandbox_network: { allow: [entry] } })
      end
      assert_includes error.message, entry
      assert_kind_of ArgumentError, error
    end
  end

  test 'uid_range reads first_uid and num_boxes from the isolate config' do
    Tempfile.create('isolate') do |f|
      f.write("# comment\nfirst_uid = 50000\nnum_boxes = 10\n")
      f.flush
      assert_equal 50000..50009, SandboxNetwork.uid_range(f.path)
    end
  end

  test 'uid_range falls back to the defaults for a missing file or key' do
    assert_equal 60000..60999, SandboxNetwork.uid_range('/nonexistent/isolate-config')
    Tempfile.create('isolate') do |f|
      f.write("first_uid = 50000\n")
      f.flush
      assert_equal 50000..50999, SandboxNetwork.uid_range(f.path)
    end
  end

  # --- the self-test (probe is stubbed; no real isolate in the suite) ---

  def with_allow_list(list)
    saved = Rails.configuration.worker[:sandbox_network]
    Rails.configuration.worker[:sandbox_network] = { allow: list }
    yield
  ensure
    saved.nil? ? Rails.configuration.worker.delete(:sandbox_network) : Rails.configuration.worker[:sandbox_network] = saved
    SandboxNetwork.reset!
  end

  def gate_proven_with(list, result)
    calls = 0
    SandboxNetwork.reset!
    with_allow_list(list) do
      SandboxNetwork.stub(:probe, ->(**) { calls += 1; result }) do
        [SandboxNetwork.gate_proven?(box_id: 98), calls]
      end
    end
  end

  # gate_proven? sets up its own box through isolate; keep isolate out of it
  def without_isolate(&block)
    Open3.stub(:capture3, ->(*) { ['', '', Struct.new(:success?).new(true)] }, &block)
  end

  test 'gate_proven? is false for an empty list and never probes' do
    proven, calls = without_isolate { gate_proven_with([], :refused) }
    assert_equal [false, 0], [proven, calls]
  end

  test 'gate_proven? is true only when the probe is refused' do
    assert_equal [true, 1], without_isolate { gate_proven_with(['192.0.2.10:443'], :refused) }
    assert_equal [false, 1], without_isolate { gate_proven_with(['192.0.2.10:443'], :connected) }
  end

  test 'gate_proven? is false when the self-test cannot run (never proven by default)' do
    assert_equal [false, 1], without_isolate { gate_proven_with(['192.0.2.10:443'], :error) }
  end

  test 'gate_proven? is false for a list with a bad entry and does not probe' do
    ['db.example.org:5432', '192.0.2.10', '[2001:db8::1]:443'].each do |entry|
      assert_equal [false, 0], without_isolate { gate_proven_with([entry], :refused) }, entry
    end
  end

  test 'gate_proven? is false when the box cannot be initialised' do
    SandboxNetwork.reset!
    with_allow_list(['192.0.2.10:443']) do
      Open3.stub(:capture3, ->(*) { ['', '', Struct.new(:success?).new(false)] }) do
        SandboxNetwork.stub(:probe, ->(**) { flunk 'probe must not run' }) do
          assert_equal false, SandboxNetwork.gate_proven?(box_id: 98)
        end
      end
    end
  end

  test 'gate_proven? probes once per process' do
    SandboxNetwork.reset!
    calls = 0
    with_allow_list(['192.0.2.10:443']) do
      without_isolate do
        SandboxNetwork.stub(:probe, ->(**) { calls += 1; :refused }) do
          2.times { assert SandboxNetwork.gate_proven?(box_id: 98) }
        end
      end
    end
    assert_equal 1, calls
  end

  # probe itself, against a fake isolate script
  def fake_isolate(body)
    file = Tempfile.new(['fake-isolate', '.sh'])
    file.write("#!/bin/sh\n#{body}\n")
    file.close
    File.chmod(0o755, file.path)
    file
  end

  test 'probe says refused for bash exiting 1 under isolate with nothing accepted' do
    fake = fake_isolate('echo "/bin/bash: connect: Connection refused" >&2; echo "Exited with error status 1" >&2; exit 1')
    assert_equal :refused, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake.path)
  end

  test 'probe says error when bash failed for a reason other than a refused connection' do
    [
      '/bin/bash: connect: Network is unreachable',
      '/bin/bash: connect: Permission denied',
      '/bin/bash: /dev/tcp/127.0.0.1/1: No such file or directory' # bash without /dev/tcp support
    ].each do |line|
      fake = fake_isolate("echo '#{line}' >&2; echo 'Exited with error status 1' >&2; exit 1")
      assert_equal :error, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake.path), line
    end
  end

  test 'probe says connected when bash exits 0' do
    fake = fake_isolate('exit 0')
    assert_equal :connected, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake.path)
  end

  test 'probe says connected when our listener accepted, whatever the exit status' do
    # the fake connects to the port found at the end of the -c argument
    fake = fake_isolate(%q(for a; do last=$a; done; port=${last##*/}; ruby -rsocket -e 'TCPSocket.new("127.0.0.1", ARGV[0].to_i).close' "$port"; exit 1))
    assert_equal :connected, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake.path)
  end

  test 'probe says error for an isolate failure, a timeout-style status, or a missing command' do
    assert_equal :error, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake_isolate('echo boom >&2; exit 2').path)
    assert_equal :error, SandboxNetwork.probe(box_id: 98, isolate_cmd: fake_isolate('echo "Time limit exceeded (wall clock)" >&2; exit 1').path)
    assert_equal :error, SandboxNetwork.probe(box_id: 98, isolate_cmd: '/nonexistent/isolate')
  end
end
