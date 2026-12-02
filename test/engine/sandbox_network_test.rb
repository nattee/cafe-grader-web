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

  FakeStatus = Struct.new(:success)
  class FakeStatus
    def success? = success
  end

  # gate_proven? sets up its own box through isolate; keep isolate out of it.
  # `commands` collects every isolate command line run through run_bounded.
  def without_isolate(init_ok: true, commands: [], &block)
    runner = Object.new
    runner.define_singleton_method(:run_bounded) do |cmd, timeout:|
      commands << cmd
      ['', '', FakeStatus.new(init_ok), false]
    end
    SandboxNetwork.stub(:bounded_runner, runner, &block)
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

  test 'gate_proven? is false when the box cannot be initialised, and cleans nothing up' do
    SandboxNetwork.reset!
    commands = []
    with_allow_list(['192.0.2.10:443']) do
      without_isolate(init_ok: false, commands: commands) do
        SandboxNetwork.stub(:probe, ->(**) { flunk 'probe must not run' }) do
          assert_equal false, SandboxNetwork.gate_proven?(box_id: 98)
        end
      end
    end
    assert_equal ['--init'], commands.map { |c| c[1] }
  end

  test 'a successful init is followed by a cleanup' do
    commands = []
    assert_equal [true, 1], without_isolate(commands: commands) { gate_proven_with(['192.0.2.10:443'], :refused) }
    assert_equal %w[--init --cleanup], commands.map { |c| c[1] }
  end

  # a controllable monotonic clock; the suite never sleeps
  def with_clock(start = 1000.0)
    now = start
    SandboxNetwork.stub(:monotonic_now, -> { now }) { yield ->(secs) { now += secs } }
  end

  test 'a refused result is reused for 60 seconds, then probed again' do
    SandboxNetwork.reset!
    calls = 0
    with_allow_list(['192.0.2.10:443']) do
      without_isolate do
        with_clock do |advance|
          SandboxNetwork.stub(:probe, ->(**) { calls += 1; :refused }) do
            assert SandboxNetwork.gate_proven?(box_id: 98)
            advance.call(59)
            assert SandboxNetwork.gate_proven?(box_id: 98)
            assert_equal 1, calls
            advance.call(2)
            assert SandboxNetwork.gate_proven?(box_id: 98)
            assert_equal 2, calls
          end
        end
      end
    end
  end

  test 'connected and error results are never reused, and drop an earlier proof' do
    SandboxNetwork.reset!
    results = [:refused, :connected, :error, :refused]
    calls = 0
    with_allow_list(['192.0.2.10:443']) do
      without_isolate do
        with_clock do |advance|
          SandboxNetwork.stub(:probe, ->(**) { calls += 1; results.shift }) do
            assert SandboxNetwork.gate_proven?(box_id: 98)
            advance.call(61)
            assert_not SandboxNetwork.gate_proven?(box_id: 98) # :connected
            assert_not SandboxNetwork.gate_proven?(box_id: 98) # :error, probes again
            assert SandboxNetwork.gate_proven?(box_id: 98)
            assert_equal 4, calls
          end
        end
      end
    end
  end

  test 'a probe that is not refused is logged with the result' do
    lines = []
    logger = Object.new
    logger.define_singleton_method(:add) { |_sev, msg, _tag = nil| lines << msg }
    JudgeLogger.stub(:logger, logger) do
      without_isolate { gate_proven_with(['192.0.2.10:443'], :connected) }
      without_isolate { gate_proven_with(['192.0.2.10:443'], :error) }
      without_isolate { gate_proven_with(['192.0.2.10:443'], :refused) }
    end
    assert_equal 2, lines.size
    assert_match(/:connected/, lines.first)
    assert_match(/:error/, lines.last)
  end

  test 'an empty list never probes, whatever the clock says' do
    SandboxNetwork.reset!
    with_allow_list([]) do
      SandboxNetwork.stub(:probe, ->(**) { flunk 'must not probe' }) do
        assert_not SandboxNetwork.gate_proven?(box_id: 98)
      end
    end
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

  # --- engine:netgate pieces ---

  UNIT_GOLDEN = <<~UNIT
    [Unit]
    Description=cafe-grader sandbox network gate
    After=network-pre.target nftables.service
    PartOf=nftables.service

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/usr/sbin/nft -f /etc/cafe-sandbox.nft

    [Install]
    WantedBy=multi-user.target
  UNIT

  test 'unit_file matches the golden text' do
    assert_equal UNIT_GOLDEN, SandboxNetwork.unit_file
  end

  test 'postgres_endpoint is nil when the key is absent or false' do
    assert_nil SandboxNetwork.postgres_endpoint({})
    assert_nil SandboxNetwork.postgres_endpoint({ sandbox_network: { allow: ['192.0.2.10:443'] } })
    assert_nil SandboxNetwork.postgres_endpoint({ sandbox_network: { postgres: false } })
    assert_nil SandboxNetwork.postgres_endpoint({ sandbox_network: { postgres: 'true' } })
  end

  test 'postgres_endpoint is the local pair when the key is true, and is not in allow_list' do
    conf = { sandbox_network: { postgres: true } }
    assert_equal ['127.0.0.1', 5432], SandboxNetwork.postgres_endpoint(conf)
    assert_equal [], SandboxNetwork.allow_list(conf)
  end

  test 'write_install_files writes the rule and the unit into the directory' do
    Dir.mktmpdir do |dir|
      conf = { sandbox_network: { allow: ['192.0.2.10:443', '192.0.2.11:8080'] } }
      rule, unit = SandboxNetwork.write_install_files(File.join(dir, 'out'), conf, uids: 60000..60999)
      assert_equal ['cafe-sandbox.nft', 'cafe-sandbox-netgate.service'], [rule, unit].map { |f| File.basename(f) }
      assert_equal GOLDEN, File.read(rule)
      assert_equal UNIT_GOLDEN, File.read(unit)
    end
  end

  test 'the ruleset has the PostgreSQL accept line only when opted in' do
    Dir.mktmpdir do |dir|
      with = File.read(SandboxNetwork.write_install_files(dir, { sandbox_network: { allow: ['192.0.2.10:443'], postgres: true } }, uids: 60000..60999).first)
      without = File.read(SandboxNetwork.write_install_files(dir, { sandbox_network: { allow: ['192.0.2.10:443'] } }, uids: 60000..60999).first)
      line = "ip daddr 127.0.0.1 tcp dport 5432 accept"
      assert_includes with, line
      assert_not_includes without, line
    end
  end

  test 'an empty list with postgres true still writes a ruleset: the accept line and the reject' do
    Dir.mktmpdir do |dir|
      rule, = SandboxNetwork.write_install_files(dir, { sandbox_network: { postgres: true } }, uids: 60000..60999)
      text = File.read(rule)
      assert_includes text, 'tcp dport 5432 accept'
      assert_includes text, 'reject'
    end
  end

  test 'no duplicate accept line when the list already has the PostgreSQL pair' do
    conf = { sandbox_network: { allow: ['127.0.0.1:5432'], postgres: true } }
    assert_equal [['127.0.0.1', 5432]], SandboxNetwork.rule_pairs(conf)
    Dir.mktmpdir do |dir|
      text = File.read(SandboxNetwork.write_install_files(dir, conf, uids: 60000..60999).first)
      assert_equal 1, text.scan('tcp dport 5432 accept').size
    end
  end

  test 'write_install_files raises BadEntry for a malformed list and writes nothing' do
    Dir.mktmpdir do |dir|
      assert_raises(SandboxNetwork::BadEntry) do
        SandboxNetwork.write_install_files(File.join(dir, 'out'), { sandbox_network: { allow: ['db.example.org:5432'] } })
      end
      assert_not File.exist?(File.join(dir, 'out'))
    end
  end

  test 'check_line gives the three-way result and not configured for an empty list' do
    assert_equal [:not_configured, 'not configured'], without_isolate { with_allow_list([]) { SandboxNetwork.check_line(box_id: 98) } }
    expected = {
      refused: [:proven, 'gate proven'],
      connected: [:missing, 'gate MISSING: a sandboxed program reached an address that is not on the list'],
      error: [:error, 'could not test: the self-test could not run (isolate failed, timed out, or there is no bash in the box)']
    }
    expected.each do |probe, line|
      got = without_isolate do
        with_allow_list(['192.0.2.10:443']) do
          SandboxNetwork.stub(:probe, ->(**) { probe }) { SandboxNetwork.check_line(box_id: 98) }
        end
      end
      assert_equal line, got, probe
    end
  end

  test 'check_line reports a malformed list as could not test, naming the entry' do
    verdict, text = with_allow_list(['db.example.org:5432']) { SandboxNetwork.check_line(box_id: 98) }
    assert_equal :error, verdict
    assert_includes text, 'db.example.org:5432'
  end

  # --- worker.yml shapes (a bad block must never crash a grader's start) ---

  test 'a sandbox_network block that is a list or a scalar is a BadEntry' do
    [['192.0.2.10:443'], 'yes', 5].each do |block|
      assert_raises(SandboxNetwork::BadEntry, block.inspect) { SandboxNetwork.allow_list({ sandbox_network: block }) }
      assert_raises(SandboxNetwork::BadEntry, block.inspect) { SandboxNetwork.postgres_endpoint({ sandbox_network: block }) }
    end
  end

  test 'allow must be a list' do
    ['192.0.2.10:443', { a: 1 }, 7].each do |allow|
      assert_raises(SandboxNetwork::BadEntry, allow.inspect) { SandboxNetwork.allow_list({ sandbox_network: { allow: allow } }) }
    end
  end

  test 'a non-string entry is a BadEntry naming it (YAML reads 1:30 as 5400)' do
    error = assert_raises(SandboxNetwork::BadEntry) { SandboxNetwork.allow_list({ sandbox_network: { allow: [5400] } }) }
    assert_includes error.message, '5400'
    assert_raises(SandboxNetwork::BadEntry) { SandboxNetwork.allow_list({ sandbox_network: { allow: [nil] } }) }
  end

  test 'whitespace around an entry is stripped and accepted' do
    assert_equal [['192.0.2.10', 443]], SandboxNetwork.allow_list({ sandbox_network: { allow: ['  192.0.2.10:443 '] } })
  end

  test 'uid_range falls back to the default for non-positive values' do
    Tempfile.create('isolate') do |f|
      f.write("first_uid = 50000\nnum_boxes = 0\n")
      f.flush
      assert_equal 60000..60999, SandboxNetwork.uid_range(f.path)
    end
    Tempfile.create('isolate') do |f|
      f.write("first_uid = 0\nnum_boxes = 10\n")
      f.flush
      assert_equal 60000..60999, SandboxNetwork.uid_range(f.path)
    end
  end

  test 'uid_range tries /etc/isolate after /usr/local/etc/isolate' do
    readable = ->(path) { path == '/etc/isolate' }
    File.stub(:readable?, readable) do
      File.stub(:foreach, ->(path, &blk) { assert_equal '/etc/isolate', path; blk.call("first_uid = 50000\n"); blk.call("num_boxes = 5\n") }) do
        assert_equal 50000..50004, SandboxNetwork.uid_range
      end
    end
  end

  test 'the self-test skips a local port that the rule list accepts' do
    unlucky = Struct.new(:closed) do
      def addr = ['AF_INET', 40001, '127.0.0.1', '127.0.0.1']
      def close = (self.closed = true)
    end.new(false)
    servers = [unlucky]
    real = TCPServer.method(:new)
    SandboxNetwork.stub(:rule_pairs, [['127.0.0.1', 40001], ['192.0.2.10', 443]]) do
      TCPServer.stub(:new, ->(host, port) { servers.shift || real.call(host, port) }) do
        server = SandboxNetwork.send(:free_listener)
        assert unlucky.closed
        assert_not_equal 40001, server.addr[1]
        server.close
      end
    end
  end

  test 'share_net_warnings names each language whose isolate_options carries --share-net' do
    conf = { isolate_options: { python: '-d /x --share-net', java: '-d /y' } }
    assert_equal ['worker.yml isolate_options gives python network outside the sandbox network gate'],
                 SandboxNetwork.share_net_warnings(conf)
    assert_equal [], SandboxNetwork.share_net_warnings({})
  end

  test 'Grader#sandbox_network_summary covers not configured, proven, not proven and a bad block' do
    grader = Grader.allocate
    grader.instance_variable_set(:@box_id, 98)
    summary = ->(list, probe) { without_isolate { with_allow_list(list) { SandboxNetwork.stub(:probe, ->(**) { probe }) { grader.sandbox_network_summary } } } }
    assert_equal '0 address(es) allowed, gate not configured', summary.call([], :refused)
    assert_equal '1 address(es) allowed, gate proven', summary.call(['192.0.2.10:443'], :refused)
    assert_equal '1 address(es) allowed, gate NOT proven', summary.call(['192.0.2.10:443'], :connected)
    assert_match(/gate NOT proven \(.*db\.example\.org:5432/, summary.call(['db.example.org:5432'], :refused))
    SandboxNetwork.reset!
    saved = Rails.configuration.worker[:sandbox_network]
    Rails.configuration.worker[:sandbox_network] = ['192.0.2.10:443']
    begin
      assert_match(/gate NOT proven \(sandbox_network must be a mapping/, grader.sandbox_network_summary)
    ensure
      saved.nil? ? Rails.configuration.worker.delete(:sandbox_network) : Rails.configuration.worker[:sandbox_network] = saved
    end
  end

  test 'the compiler run options for cpp carry no --share-net' do
    options = Compiler.new('test-worker', 'test-box').send(:isolate_options_by_lang, 'cpp')
    assert_not_includes options, '--share-net'
  end
end
