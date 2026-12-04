# The network gate for datasets that need the network (dataset
# `network_access`). A judge host lists the `ip:port` pairs a sandbox may
# reach in worker.yml `sandbox_network: allow:`; this module reads that list
# (from a CafeJudge::HostConfig) and builds the text of an nftables ruleset
# that lets the sandbox users (isolate's uid range) connect to exactly those
# pairs over TCP and rejects everything else from them. Entry point for the
# host operator: `bin/rails engine:netgate`. Nothing here runs as root: the
# ruleset is printed, and a person installs it.
#
# An absent or empty list means no network dataset runs on the host. An entry
# must be IPv4 `ip:port`; a host name, an IPv6 address or a missing port is an
# error that names the entry, never silently skipped.
require 'ipaddr'
require 'socket'
require 'open3'
require 'fileutils'
require 'logger'

module CafeJudge
  module SandboxNetwork
    class BadEntry < ArgumentError; end

    ISOLATE_CONFIGS = ['/usr/local/etc/isolate', '/etc/isolate'].freeze
    DEFAULT_UIDS = (60000..60999)

    # Where the PostgreSQL language's student programs connect. Hard-coded the
    # same way in lib/cafe_judge/compiler/postgres.rb (`psql postgres://...@127.0.0.1/`,
    # default port); keep the two together. The self-test's own listener uses an
    # ephemeral port, and `probe` skips any port that is a 127.0.0.1 pair of the
    # rule list, so it cannot coincide with an accepted pair.
    POSTGRES_ENDPOINT = ['127.0.0.1', 5432].freeze
    RULE_FILE = 'cafe-sandbox.nft'.freeze
    UNIT_FILE = 'cafe-sandbox-netgate.service'.freeze
    # A :refused self-test result is reused this long (seconds, monotonic clock);
    # any other result is never reused, so the next network evaluation probes again.
    PROOF_REUSE = 60

    # The bounded runner of the self-test (CafeJudge::BoundedRun: own process
    # group, bounded wait, KILL on expiry), behind a seam tests replace.
    module Runner
      def self.run_bounded(cmd, timeout:) = BoundedRun.call(cmd, timeout: timeout)
    end

    module_function

    # -> [[ip, port], ...] from the host's `sandbox_network: allow:`
    def allow_list(host)
      list = network_block(host)[:allow]
      return [] if list.nil?
      raise BadEntry, "sandbox_network allow must be a list of ip:port strings, not #{list.inspect}" unless list.is_a?(Array)

      list.map { |entry| parse_entry(entry) }
    end

    # worker.yml `sandbox_network:`: nil (absent) or a Hash; anything else is a
    # BadEntry, so a grader reports "not proven" instead of failing to start.
    def network_block(host)
      block = host.sandbox_network
      return {} if block.nil?
      raise BadEntry, "sandbox_network must be a mapping (allow: [...], postgres: true), not #{block.inspect}" unless block.is_a?(Hash)

      block
    end

    # Warnings for worker.yml `isolate_options` values that carry --share-net:
    # that gives the language the host network outside the gate.
    def share_net_warnings(host)
      host.isolate_options_languages.select { |lang| host.isolate_options_for(lang).split.include?('--share-net') }.map do |lang|
        "worker.yml isolate_options gives #{lang} network outside the sandbox network gate"
      end
    end

    # -> POSTGRES_ENDPOINT when the host has `sandbox_network: postgres: true`
    # (opt-in: always opening it would let every network-dataset program reach
    # the host's local PostgreSQL), nil otherwise. It is not part of allow_list
    # and does not make a gate proven by itself.
    def postgres_endpoint(host)
      POSTGRES_ENDPOINT if network_block(host)[:postgres] == true
    end

    # The pairs the ruleset accepts: the allow list plus the PostgreSQL pair
    # when opted in, without a duplicate when the list already has it.
    def rule_pairs(host)
      (allow_list(host) + [postgres_endpoint(host)].compact).uniq
    end

    def unit_file
      <<~UNIT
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
    end

    # Writes the rule file and the systemd unit into dir for an operator to
    # install; -> [rule path, unit path]. Raises BadEntry on a malformed list.
    def write_install_files(dir, host, uids: uid_range)
      text = ruleset(allow: rule_pairs(host), uids: uids)
      FileUtils.mkdir_p(dir)
      rule = File.join(dir, RULE_FILE)
      unit = File.join(dir, UNIT_FILE)
      File.write(rule, text)
      File.write(unit, unit_file)
      [rule, unit]
    end

    # Runs the self-test in a fresh box: :proven, :missing or :error.
    def check(box_id:, host:)
      { refused: :proven, connected: :missing }.fetch(probe_in_fresh_box(box_id, host), :error)
    end

    CHECK_TEXT = {
      proven: 'gate proven',
      missing: 'gate MISSING: a sandboxed program reached an address that is not on the list',
      error: 'could not test: the self-test could not run (isolate failed, timed out, or there is no bash in the box)'
    }.freeze

    # One line with the three-way result for the host's list (engine:netgate
    # CHECK=1 and the closing line of engine:langcheck); [verdict, text].
    def check_line(box_id:, host:)
      return [:not_configured, 'not configured'] if allow_list(host).empty?

      verdict = check(box_id: box_id, host: host)
      [verdict, CHECK_TEXT[verdict]]
    rescue BadEntry => e
      [:error, "could not test: #{e.message}"]
    end

    # The uids isolate gives its boxes: first_uid ... first_uid + num_boxes - 1.
    # Reads the first readable of /usr/local/etc/isolate and /etc/isolate (or the
    # given path); a non-positive value falls back to the default range.
    def uid_range(config_path = nil)
      first = DEFAULT_UIDS.first
      count = DEFAULT_UIDS.size
      path = (config_path ? [config_path] : ISOLATE_CONFIGS).find { |f| File.readable?(f) }
      if path
        File.foreach(path) do |line|
          case line
          when /\A\s*first_uid\s*=\s*(\d+)/ then first = $1.to_i
          when /\A\s*num_boxes\s*=\s*(\d+)/ then count = $1.to_i
          end
        end
      end
      return DEFAULT_UIDS if first < 1 || count < 1

      first..(first + count - 1)
    end

    # Trusts its arguments: allow_list / rule_pairs are the only producers of
    # `allow`, and they validate every entry.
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
    # connect to a listener of ours on 127.0.0.1 at an ephemeral port that is not
    # a 127.0.0.1 pair of the rule list. With the gate installed the sandbox uid is rejected, so the
    # connection is refused; with no gate it succeeds. The caller owns the box:
    # `isolate --init` before, `--cleanup` after (gate_proven? does both).
    #   :refused   bash ran, could not connect (isolate status RE), nothing arrived
    #   :connected bash exited 0, or our listener accepted a connection
    #   :error     anything else: isolate failed, timed out, no bash in the box
    def probe(box_id:, host:, isolate_cmd: host.isolate_path)
      server = free_listener(host)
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
    rescue StandardError
      :error
    ensure
      server&.close
    end

    # True only when the allow list is usable and the self-test saw the sandbox
    # refused. Anything else, including a self-test that could not run, is
    # "not proven". A :refused result is reused for PROOF_REUSE seconds (a
    # firewall flush must not leave a grader running unconfined for long);
    # :connected and :error are never reused. Whenever not :refused, a warning
    # goes to log (nil or a callable ->(message, severity)).
    def gate_proven?(box_id:, host:, log: nil)
      return false if allow_list(host).empty?
      return true if @refused_at && monotonic_now - @refused_at < PROOF_REUSE

      @refused_at = nil
      result = probe_in_fresh_box(box_id, host)
      if result == :refused
        @refused_at = monotonic_now
        true
      else
        log&.call("sandbox network self-test result #{result.inspect}: gate not proven", Logger::WARN)
        false
      end
    rescue BadEntry
      false
    end

    def reset!
      @refused_at = nil
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    CONNECT_WALL = 5 # seconds of wall clock the connection test may take in its box

    HOST_CONNECT_TIMEOUT = 2 # seconds the grader's own connection test may take

    # Whether a program in a sandbox that shares the host network (as a
    # PostgreSQL dataset's initializer does) can open a TCP connection to
    # address:port: bash in a fresh box opens /dev/tcp/<address>/<port>, the
    # self-test's technique, with a 5-second wall limit. The box is set up
    # and cleaned here. address must be an IPv4 address and port 1-65535
    # (ArgumentError otherwise). Returns
    #   :connected      bash connected
    #   :not_connected  bash ran and did not connect (isolate: exit status 1,
    #                   or the wall limit): refused, dropped or unreachable
    #   :box_error      the box could not be set up, or did not run bash
    def connect_from_box(box_id:, host:, address:, port:)
      ip = ipv4_text(address)
      raise ArgumentError, "port #{port.inspect} is not 1-65535" unless port.is_a?(Integer) && (1..65535).cover?(port)

      in_fresh_box(box_id, host, :box_error) do |isolate|
        cmd = [isolate, '--run', '-b', box_id.to_s, '--share-net', '-w', CONNECT_WALL.to_s, '-E', 'LC_ALL=C', '--',
               '/bin/bash', '-c', "exec 3<>/dev/tcp/#{ip}/#{port}"]
        _out, err, status, timed_out = bounded_runner.run_bounded(cmd, timeout: PROBE_BOUND)
        next :box_error if timed_out
        next :connected if status.success?

        ran = status.exitstatus == 1 && err.match?(/^(Exited with error status 1|Time limit exceeded \(wall clock\))$/)
        ran ? :not_connected : :box_error
      end
    end

    # connect_from_box(...) == :connected
    def box_can_connect?(box_id:, host:, address:, port:)
      connect_from_box(box_id: box_id, host: host, address: address, port: port) == :connected
    end

    # Whether the grader itself, outside any sandbox, can open a TCP
    # connection to address:port within HOST_CONNECT_TIMEOUT seconds. Told
    # apart from connect_from_box, it says whether a refusal came from the
    # gate or from an address nothing listens on.
    def host_can_connect?(address:, port:, timeout: HOST_CONNECT_TIMEOUT)
      Socket.tcp(ipv4_text(address), port, connect_timeout: timeout).close
      true
    rescue SystemCallError, SocketError, IOError
      false
    end

    # address as dotted IPv4 text, or ArgumentError
    def ipv4_text(address)
      text = address.to_s
      addr = IPAddr.new(text)
      raise ArgumentError, "#{address.inspect} is not an IPv4 address" unless addr.ipv4? && text.match?(/\A\d+(\.\d+){3}\z/)

      addr.to_s
    rescue IPAddr::Error
      raise ArgumentError, "#{address.inspect} is not an IPv4 address"
    end

    # Throwaway box: `--init`, the probe, `--cleanup` only after a successful
    # `--init` (a failed init may mean another process holds the box).
    def probe_in_fresh_box(box_id, host)
      in_fresh_box(box_id, host, :error) { |isolate| probe(box_id: box_id, host: host, isolate_cmd: isolate) }
    end

    # Yields the host's isolate path between `--init` and `--cleanup` of the
    # box and returns what the block returns (a `next value` in the block is
    # that value); failed when the box cannot be set up (then nothing is
    # cleaned) or a system call fails.
    def in_fresh_box(box_id, host, failed)
      isolate = host.isolate_path.to_s
      _o, _e, init, timed_out = bounded_runner.run_bounded([isolate, '--init', '-b', box_id.to_s], timeout: PROBE_BOUND)
      return failed if timed_out || !init.success?

      begin
        yield isolate
      ensure
        begin
          bounded_runner.run_bounded([isolate, '--cleanup', '-b', box_id.to_s], timeout: PROBE_BOUND)
        rescue SystemCallError
          nil
        end
      end
    rescue SystemCallError
      failed
    end

    def bounded_runner
      Runner
    end

    # A 127.0.0.1 listener on an ephemeral port that the ruleset does not accept.
    def free_listener(host)
      taken = rule_pairs(host).select { |ip, _| ip == '127.0.0.1' }.map(&:last)
      10.times do
        server = TCPServer.new('127.0.0.1', 0)
        return server unless taken.include?(server.addr[1])

        server.close
      end
      raise 'no free local port for the self-test'
    end

    def accepted?(server)
      return false unless IO.select([server], nil, nil, 0.2)

      server.accept_nonblock.close
      true
    rescue IO::WaitReadable, SystemCallError
      false
    end
    private_class_method :probe_in_fresh_box, :in_fresh_box, :ipv4_text, :bounded_runner, :accepted?, :free_listener,
                         :network_block

    def parse_entry(entry)
      raise BadEntry, "sandbox_network allow entry #{entry.inspect} is not a string (quote it: \"192.0.2.10:443\")" unless entry.is_a?(String)

      text = entry.strip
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
end
