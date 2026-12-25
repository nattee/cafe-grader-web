require 'test_helper'

class JudgeWorkerTest < ActiveSupport::TestCase
  test 'a token authenticates its worker and no other string does' do
    w, token = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    assert_match(/\Acjw_#{w.id}_[\w-]{43}\z/, token)
    assert_equal w, JudgeWorker.authenticate(token)
    assert_nil JudgeWorker.authenticate(token.chop + 'x')
    assert_nil JudgeWorker.authenticate("cjw_#{w.id + 1}_#{token.split('_', 3).last}")
    assert_nil JudgeWorker.authenticate(nil)
    refute_includes w.reload.attributes.values.map(&:to_s), token # never stored
  end

  test 'after a rotation both tokens work for 10 minutes, then only the new one' do
    w, old = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    new = w.rotate_token!
    assert_equal w, JudgeWorker.authenticate(old)
    assert_equal w, JudgeWorker.authenticate(new)
    travel 10.minutes + 1.second do
      assert_nil JudgeWorker.authenticate(old)
      assert_equal w, JudgeWorker.authenticate(new)
    end
  end

  test 'a revoked worker authenticates with neither token' do
    w, old = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    new = w.rotate_token!
    w.revoke!
    assert_nil JudgeWorker.authenticate(old)
    assert_nil JudgeWorker.authenticate(new)
  end

  test 'the default policy' do
    w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    assert_equal({ paused: false, pause_reason: nil, max_concurrency: nil, max_runners_per_job: nil,
                   allowed_kinds: ['grade'], lease_seconds: 120, poll_ms: 200, lost: [7] }, w.policy(lost: [7]))
  end

  test 'live is a heartbeat under 60 seconds old; paused_any covers auto pause' do
    w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    refute w.live?
    w.update!(last_heartbeat: 59.seconds.ago)
    assert w.live?
    w.update!(last_heartbeat: 61.seconds.ago)
    refute w.live?
    refute w.paused_any?
    w.update!(auto_paused_at: Time.current)
    assert w.paused_any?
  end

  test 'validations and the NULL kinds meaning' do
    w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    assert_equal JudgeWorker::KINDS, w.kinds
    refute w.update(max_concurrency: 0)
    refute w.update(max_runners_per_job: 1.5)
    refute w.update(allowed_kinds: 'grade,x')
    w.reload
    assert w.update(max_concurrency: 2, allowed_kinds: ' ')
    assert_nil w.allowed_kinds
  end

  test 'digests are not in the audit log' do
    w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    w.rotate_token!
    w.update!(paused: true)
    assert AuditLog.where(auditable: w).any?
    refute AuditLog.where(auditable: w).any? { |a| a.object_changes.to_s.include?('digest') }
  end
end
