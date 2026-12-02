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
end
