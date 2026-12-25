require 'test_helper'

class JudgeWorkersControllerTest < ActionDispatch::IntegrationTest
  def ts = { as: :turbo_stream }

  { 'a normal user' => %w[john hello], 'a group editor' => %w[mary mary] }.each do |who, (login, pw)|
    test "#{who} is redirected from every action" do
      w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
      sign_in_as(login, pw)
      post judge_workers_path, params: { name: 'x' }, **ts
      assert_redirected_to list_main_path
      patch judge_worker_path(w), params: { judge_worker: { max_concurrency: 2 } }, **ts
      assert_redirected_to list_main_path
      %i[rotate revoke pause resume].each do |a|
        post send("#{a}_judge_worker_path", w), **ts
        assert_redirected_to list_main_path
      end
      assert_nil JudgeWorker.find_by(name: 'x')
      assert_nil w.reload.max_concurrency
      assert_nil w.revoked_at
      assert_equal 0, AuditLog.where(auditable: w, action: %w[rotate_token revoke_token]).count
    end
  end

  test 'a valid update changes the row and is audited' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    patch judge_worker_path(w), params: { judge_worker: { max_concurrency: 3, max_runners_per_job: 2, allowed_kinds: 'grade' } }, **ts
    w.reload
    assert_equal [3, 2, 'grade'], [w.max_concurrency, w.max_runners_per_job, w.allowed_kinds]
    assert AuditLog.where(auditable: w, action: 'update').any?
  end

  test 'a negative max_concurrency is refused with a warning and the row is unchanged' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    patch judge_worker_path(w), params: { judge_worker: { max_concurrency: -1 } }, **ts
    assert_nil w.reload.max_concurrency
    assert_match(/greater than 0/, response.body)
    assert_match(/warning/, response.body)
  end

  test 'an unknown kind is refused and a blank allowed_kinds is stored as nil' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    patch judge_worker_path(w), params: { judge_worker: { allowed_kinds: 'grade,bogus' } }, **ts
    assert_nil w.reload.allowed_kinds
    assert_match(/unknown kind/, response.body)
    w.update!(allowed_kinds: 'grade')
    patch judge_worker_path(w), params: { judge_worker: { allowed_kinds: '' } }, **ts
    assert_nil w.reload.allowed_kinds
  end

  test 'a failed audit write loses no worker' do
    sign_in_as('admin', 'admin')
    AuditLog.stub(:record!, ->(**) { raise 'audit down' }) do
      assert_no_difference -> { JudgeWorker.count } do
        assert_raises(RuntimeError) { post judge_workers_path, params: { name: 'alpha' }, **ts }
      end
    end
  end

  test 'a revoked worker refuses every action with a warning and no second audit row' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post revoke_judge_worker_path(w), **ts
    at = w.reload.revoked_at
    assert_no_difference -> { AuditLog.count } do
      post revoke_judge_worker_path(w), **ts
      assert_match(/is revoked/, response.body)
      post rotate_judge_worker_path(w), **ts
      assert_select 'code', 0
      post pause_judge_worker_path(w), **ts
      post resume_judge_worker_path(w), **ts
      patch judge_worker_path(w), params: { judge_worker: { max_concurrency: 2 } }, **ts
    end
    w.reload
    assert_equal at, w.revoked_at
    refute w.paused
    assert_nil w.max_concurrency
  end

  test 'create shows the token once and writes one create_worker row' do
    sign_in_as('admin', 'admin')
    assert_difference -> { JudgeWorker.count } => 1, -> { AuditLog.where(action: 'create_worker').count } => 1 do
      post judge_workers_path, params: { name: 'alpha' }, **ts
    end
    assert_response :success
    assert_select 'code', /\Acjw_/
    assert_equal 1, AuditLog.where(auditable: JudgeWorker.find_by!(name: 'alpha')).count
  end

  test 'a duplicate name gives a warning toast and no row' do
    sign_in_as('admin', 'admin')
    JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    assert_no_difference -> { JudgeWorker.count } do
      post judge_workers_path, params: { name: 'alpha' }, **ts
    end
    assert_response :success
    assert_select 'code', 0
    assert_match(/taken/, response.body)
  end

  test 'rotate renders a new token and writes one rotate_token row' do
    sign_in_as('admin', 'admin')
    w, old = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    assert_difference -> { AuditLog.where(action: 'rotate_token').count } => 1 do
      post rotate_judge_worker_path(w), **ts
    end
    assert_select 'code', /\Acjw_#{w.id}_/
    assert_not_includes response.body, old
  end

  test 'revoke writes revoke_token and the index form asks for confirmation' do
    sign_in_as('admin', 'admin')
    w, token = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    get grader_processes_path
    assert_select "form[action='#{revoke_judge_worker_path(w)}'][data-turbo-confirm]"
    assert_difference -> { AuditLog.where(action: 'revoke_token').count } => 1 do
      post revoke_judge_worker_path(w), **ts
    end
    assert_nil JudgeWorker.authenticate(token)
  end

  test 'pause and resume update the worker with a reason' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post pause_judge_worker_path(w), params: { reason: 'maintenance' }, **ts
    assert w.reload.paused
    assert_equal 'maintenance', w.pause_reason
    post resume_judge_worker_path(w), **ts
    refute w.reload.paused
    assert_nil w.pause_reason
  end

  test 'the index lists workers and never a digest' do
    sign_in_as('admin', 'admin')
    w, token = JudgeWorker.issue!(name: 'alpha-worker', created_by: users(:admin))
    get grader_processes_path
    assert_response :success
    assert_select '#judge-workers', /alpha-worker/
    assert_not_includes response.body, w.token_digest
    assert_not_includes response.body, token
  end
end
