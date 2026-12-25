module JudgePool
  # The job description a `grade` job stores: built once, when the job is
  # created, with every file named by SHA-256 (the digest table is filled as
  # a side effect) and checked against the schema.
  module EnvelopeStore
    def self.build(submission, dataset, priority:)
      hash = EnvelopeBuilder.new(submission, dataset, files: true, digest: BlobDigest.method(:sha256_for),
                                                      priority: priority).build
      CafeJudge::Envelope.validate!(hash, files: true)
      hash
    rescue GraderError, CafeJudge::Envelope::Invalid => e
      raise NotPoolable, e.message
    end
  end
end
