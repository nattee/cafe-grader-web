module CafeJudge
  # The failure classes of spec 6.6: what an agent reports when a job could
  # not be graded, and whose fault each class is. The server routes a
  # failure report by the domain (a job fault is spent on the job, a worker
  # fault pauses the worker, a dataset fault counts against the dataset ...).
  module Failure
    PHASES = %w[fetch init compile run check].freeze

    DOMAINS = {
      job: %w[agent_exception isolate_failed timeout],
      dataset: %w[initializer_failed file_gone hash_mismatch bad_envelope],
      worker: %w[missing_compiler disk_full],
      capability: %w[net_gate_missing],
      server: %w[fetch_failed]
    }.freeze

    CLASSES = DOMAINS.values.flatten.freeze

    DOMAIN_OF = DOMAINS.flat_map { |domain, classes| classes.map { |c| [c, domain] } }.to_h.freeze

    # :job, :dataset, :worker, :capability or :server; nil for an unknown class.
    def self.domain(klass)
      DOMAIN_OF[klass.to_s]
    end
  end
end
