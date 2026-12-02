# The network gate for datasets that need the network (dataset
# `network_access`). A judge host lists the `ip:port` pairs a sandbox may
# reach in worker.yml `sandbox_network: allow:`; this module reads that list
# and builds the text of an nftables ruleset that lets the sandbox users
# (isolate's uid range) connect to exactly those pairs over TCP and rejects
# everything else from them. Entry point for the host operator:
# `bin/rails engine:netgate`. The app never runs anything as root: the
# ruleset is printed, and a person installs it.
#
# An absent or empty list means no network dataset runs on the host. An entry
# must be IPv4 `ip:port`; a host name, an IPv6 address or a missing port is an
# error that names the entry, never silently skipped.
require 'ipaddr'
require 'socket'
require 'open3'

module SandboxNetwork
  class BadEntry < ArgumentError; end

  ISOLATE_CONFIG = '/usr/local/etc/isolate'.freeze
  DEFAULT_UIDS = (60000..60999)

  module_function

  # -> [[ip, port], ...] from worker.yml `sandbox_network: allow:`
  def allow_list(conf = Rails.configuration.worker)
    Array(conf.dig(:sandbox_network, :allow)).map { |entry| parse_entry(entry) }
  end

  # The uids isolate gives its boxes: first_uid ... first_uid + num_boxes - 1.
  def uid_range(config_path = ISOLATE_CONFIG)
    first = DEFAULT_UIDS.first
    count = DEFAULT_UIDS.size
    if File.readable?(config_path)
      File.foreach(config_path) do |line|
        case line
        when /\A\s*first_uid\s*=\s*(\d+)/ then first = $1.to_i
        when /\A\s*num_boxes\s*=\s*(\d+)/ then count = $1.to_i
        end
      end
    end
    first..(first + count - 1)
  end

  def ruleset(allow:, uids:)
    owner = "meta skuid #{uids.first}-#{uids.last}"
    lines = allow.map { |ip, port| "    #{owner} ip daddr #{ip} tcp dport #{port} accept\n" }
    <<~NFT
      table inet cafe_sandbox
      delete table inet cafe_sandbox
      table inet cafe_sandbox {
        chain output {
          type filter hook output priority 0; policy accept;
      #{lines.join}    #{owner} reject
        }
      }
    NFT
  end

  PROBE_BOUND = 10 # seconds for the whole isolate command, including its own kill

  # The self-test: from inside a sandbox that shares the host network, try to
  # connect to a listener of ours on 127.0.0.1 (an address that is never in the
  # allow list). With the gate installed the sandbox uid is rejected, so the
  # connection is refused; with no gate it succeeds. The caller owns the box:
  # `isolate --init` before, `--cleanup` after (gate_proven? does both).
  #   :refused   bash ran, could not connect (isolate status RE), nothing arrived
  #   :connected bash exited 0, or our listener accepted a connection
  #   :error     anything else: isolate failed, timed out, no bash in the box
  def probe(box_id:, isolate_cmd: Rails.configuration.worker[:isolate_path])
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    cmd = [isolate_cmd.to_s, '--run', '-b', box_id.to_s, '--share-net', '-w', '5', '-E', 'LC_ALL=C', '--',
           '/bin/bash', '-c', "exec 3<>/dev/tcp/127.0.0.1/#{port}"]
    _out, err, status, timed_out = bounded_runner.run_bounded(cmd, timeout: PROBE_BOUND)
    return :error if timed_out

    return :connected if accepted?(server) || status.success?

    # Refused needs positive evidence of a refusal, not just a failed bash:
    # a bash built without /dev/tcp, "Network is unreachable" or "Permission
    # denied" also exit 1 under isolate and say nothing about the gate. So
    # all of: exit 1, isolate's "Exited with error status" line, and bash's
    # own "Connection refused" (C locale is forced above so it is not
    # translated). Anything else is :error, never a proven gate.
    refusal = status.exitstatus == 1 && err.include?('Exited with error status') && err.include?('Connection refused')
    refusal ? :refused : :error
  rescue StandardError, SystemCallError
    :error
  ensure
    server&.close
  end

  # True only when the allow list is usable and the self-test saw the sandbox
  # refused. Anything else, including a self-test that could not run, is
  # "not proven". Memoized per process (a grader serves one box).
  def gate_proven?(box_id:)
    return @gate_proven if defined?(@gate_proven)

    @gate_proven = begin
      allow_list.any? && probe_in_fresh_box(box_id) == :refused
    rescue BadEntry
      false
    end
  end

  def reset!
    remove_instance_variable(:@gate_proven) if defined?(@gate_proven)
  end

  def probe_in_fresh_box(box_id)
    isolate = Rails.configuration.worker[:isolate_path]
    _o, _e, init = Open3.capture3(isolate.to_s, '--init', '-b', box_id.to_s)
    return :error unless init.success?

    probe(box_id: box_id, isolate_cmd: isolate)
  rescue SystemCallError
    :error
  ensure
    begin
      Open3.capture3(isolate.to_s, '--cleanup', '-b', box_id.to_s)
    rescue SystemCallError
      nil
    end
  end

  # JudgeBase#run_bounded (own process group, bounded wait, KILL on expiry)
  # on a throwaway object, since this is a module.
  def bounded_runner
    Object.new.extend(JudgeBase)
  end

  def accepted?(server)
    return false unless IO.select([server], nil, nil, 0.2)

    server.accept_nonblock.close
    true
  rescue IO::WaitReadable, SystemCallError
    false
  end
  private_class_method :probe_in_fresh_box, :bounded_runner, :accepted?

  def parse_entry(entry)
    text = entry.to_s.strip
    ip, port = text.split(':', 2)
    raise BadEntry, "sandbox_network allow entry #{text.inspect} is not ip:port" unless ip && port&.match?(/\A\d+\z/)

    begin
      addr = IPAddr.new(ip)
    rescue IPAddr::Error
      raise BadEntry, "sandbox_network allow entry #{text.inspect}: #{ip.inspect} is not an IPv4 address (host names and IPv6 are not accepted)"
    end
    raise BadEntry, "sandbox_network allow entry #{text.inspect}: #{ip.inspect} is not an IPv4 address" unless addr.ipv4? && ip.match?(/\A\d+(\.\d+){3}\z/)

    port = port.to_i
    raise BadEntry, "sandbox_network allow entry #{text.inspect}: port must be 1-65535" unless (1..65535).cover?(port)

    [addr.to_s, port]
  end
  private_class_method :parse_entry
end
