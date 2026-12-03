# App-side adapter: builds the library's HostConfig from config/worker.yml.
# Built on every call, because tests change Rails.configuration.worker in place.
module LegacyHost
  def self.config
    CafeJudge::HostConfig.from_hash(Rails.configuration.worker.to_h, builtin_checker_dir: Rails.root.join('lib/checker'))
  end

  # The judge log, tagged as the network gate's lines always were.
  def self.network_log
    ->(message, severity = Logger::INFO) { JudgeLogger.logger.add(severity, message, 'SandboxNetwork') }
  end

  # CafeJudge::SandboxNetwork as the legacy host asks it: a self-test that
  # is not refused is logged to the judge log. What the app passes to the
  # library as its network gate.
  module NetworkGate
    def self.gate_proven?(box_id:, host:)
      CafeJudge::SandboxNetwork.gate_proven?(box_id: box_id, host: host, log: LegacyHost.network_log)
    end
  end
end
