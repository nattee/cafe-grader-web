# App-side adapter: builds the library's HostConfig from config/worker.yml.
# Built on every call, because tests change Rails.configuration.worker in place.
module LegacyHost
  def self.config
    CafeJudge::HostConfig.from_hash(Rails.configuration.worker.to_h, builtin_checker_dir: Rails.root.join('lib/checker'))
  end
end
