module JudgePool
  # The ceiling of spec 6.4: the latest moment a leased job may still be
  # running in a given stage, however recently its lease was renewed. Each is
  # the sum of the agent's own deadlines plus 60 s, so it sits above them.
  # The server cannot see a worker's agent.yml, so it uses the default
  # checker and initializer timeouts (30 s, 120 s).
  module Ceiling
    FETCH_BASE_S = 60
    INITIALIZER_S = 120
    COMPILE_SLACK_S = 10
    STAGE_SLACK_S = 60
    WAIT_S = 600
    BOX_SETUP_S = 5
    CHECKER_S = 30
    MB = 1_048_576.0

    # From the claim: fetch + initializer + compile deadline + 60 s.
    def self.claim_s(envelope)
      ds = envelope['dataset']
      total = FETCH_BASE_S + megabytes(ds)
      total += INITIALIZER_S if ds['initializer_filename'].present?
      total + envelope.dig('language', 'compile_wall_s').to_f + COMPILE_SLACK_S + STAGE_SLACK_S
    end

    # From `run_started`: every testcase's wall limit + box setup (+ its own
    # checker's timeout) + 60 s.
    def self.run_s(envelope)
      ds = envelope['dataset']
      per = ds['wall_limit_s'].to_f + BOX_SETUP_S + (ds.dig('files', 'checker').present? ? CHECKER_S : 0)
      Array(ds['testcases']).size * per + STAGE_SLACK_S
    end

    # The hard cap of one attempt: the claim time plus every stage's ceiling
    # (claim, the wait for a runner, the run). Progress moves deadline_at only
    # up to it, so a worker that keeps sending `compiled` or `run_started`
    # events cannot hold a job past it.
    def self.cap(claimed_at, envelope)
      claimed_at + claim_s(envelope) + WAIT_S + run_s(envelope)
    end

    # Bytes of every file the snapshot names, in megabytes.
    def self.megabytes(ds)
      files = ds['files'] || {}
      refs = [files['checker']] + Array(files['managers']) + Array(files['initializers']) + Array(files['data_files'])
      Array(ds['testcases']).each { |t| refs << t['input'] << t['answer'] }
      refs.compact.sum { |r| r['bytes'].to_i } / MB
    end
  end
end
