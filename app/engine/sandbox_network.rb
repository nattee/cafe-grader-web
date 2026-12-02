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
