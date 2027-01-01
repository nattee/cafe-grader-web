# A judge worker of the pool (spec 2026-10-04 §7.1): one row per worker
# machine, holding its bearer token digest, its last heartbeat and its policy.
# The token is `cjw_<id>_<43 url-safe characters>`; only its SHA-256 is stored
# (32 random bytes, so a slow hash would protect nothing).
class JudgeWorker < ApplicationRecord
  include Auditable
  audited only: %i[name paused pause_reason max_concurrency max_runners_per_job allowed_kinds revoked_at]

  LIVE_SECONDS = 60
  ROTATION_GRACE = 10.minutes
  KINDS = %w[grade].freeze
  POLL_MS = 200
  TOKEN_FORMAT = /\Acjw_(\d+)_[A-Za-z0-9_-]{43}\z/

  belongs_to :created_by, class_name: 'User', optional: true

  validates :name, presence: true, uniqueness: true
  validates :max_concurrency, :max_runners_per_job, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :allowed_kinds_known

  before_validation { self.allowed_kinds = nil if allowed_kinds.blank? }

  scope :active, -> { where(revoked_at: nil) }

  def self.digest(token)
    Digest::SHA256.hexdigest(token)
  end

  # Creates the worker and returns [worker, token]; the token is shown once.
  def self.issue!(name:, created_by:)
    worker = nil
    token = nil
    transaction do
      worker = create!(name: name, created_by: created_by)
      token = worker.send(:mint_token)
      worker.update_columns(token_digest: digest(token))
    end
    [worker, token]
  end

  def self.authenticate(token)
    return nil unless token.is_a?(String)
    m = TOKEN_FORMAT.match(token)
    return nil unless m
    worker = find_by(id: m[1].to_i)
    return nil if worker.nil? || worker.revoked_at.present?
    given = digest(token)
    return worker if worker.token_digest && ActiveSupport::SecurityUtils.secure_compare(given, worker.token_digest)
    if worker.previous_token_digest && worker.previous_valid_until&.future? &&
       ActiveSupport::SecurityUtils.secure_compare(given, worker.previous_token_digest)
      return worker
    end
    nil
  end

  def rotate_token!
    with_lock do
      token = mint_token
      update_columns(previous_token_digest: token_digest,
                     previous_valid_until: Time.current + ROTATION_GRACE,
                     token_digest: self.class.digest(token))
      token
    end
  end

  def revoke!
    update!(revoked_at: Time.current, token_digest: nil, previous_token_digest: nil, previous_valid_until: nil)
  end

  def revoked?
    revoked_at.present?
  end

  def live?(now = Time.current)
    last_heartbeat.present? && last_heartbeat > now - LIVE_SECONDS
  end

  # Could this worker take a waiting `grade` job right now (JudgeRouting.unclaimable
  # reads this)? Mirrors the policy checks of JudgePool::Claim (revoked, paused,
  # kinds); max_concurrency is a transient limit and is not counted.
  def can_take_grade_jobs?(now = Time.current)
    !revoked? && live?(now) && !paused_any? && kinds.include?('grade')
  end

  def paused_any?
    paused || auto_paused_at.present?
  end

  # allowed_kinds NULL means every kind the server knows.
  def kinds
    allowed_kinds.present? ? allowed_kinds.split(',').map(&:strip) : KINDS
  end

  def policy(lost: [])
    { paused: paused_any?, pause_reason: (paused ? pause_reason : auto_pause_reason), max_concurrency: max_concurrency,
      max_runners_per_job: max_runners_per_job, allowed_kinds: kinds,
      lease_seconds: JudgePool::LEASE_SECONDS, poll_ms: POLL_MS, lost: lost }
  end

  private

  def allowed_kinds_known
    return if allowed_kinds.blank?
    unknown = allowed_kinds.split(',').map(&:strip) - KINDS
    errors.add(:allowed_kinds, "has unknown kind: #{unknown.join(', ')}") if unknown.any?
  end

  def mint_token
    "cjw_#{id}_#{SecureRandom.urlsafe_base64(32)}"
  end
end
