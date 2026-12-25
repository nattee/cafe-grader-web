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

  test 'pause stores the reason and writes an audited update row; resume leaves auto_paused_at alone' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    w.update_columns(auto_paused_at: 5.minutes.ago, auto_pause_reason: 'disk')
    assert_difference -> { AuditLog.where(auditable: w, action: 'update').count } => 1 do
      post pause_judge_worker_path(w), params: { reason: ' maintenance ' }, **ts
    end
    assert_equal 'maintenance', w.reload.pause_reason
    row = AuditLog.where(auditable: w, action: 'update').last
    assert_equal admin_id, row.user_id
    assert_equal [false, true], row.object_changes['paused']
    post resume_judge_worker_path(w), **ts
    w.reload
    refute w.paused
    assert_not_nil w.auto_paused_at
    assert_equal 'disk', w.auto_pause_reason
  end

  test 'every action answers with the workers card drawn again, showing the new state' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post pause_judge_worker_path(w), params: { reason: 'why not' }, **ts
    assert_select "turbo-stream[action=replace][target=judge-workers]"
    assert_select '#judge-workers .judge-paused-manual', 'Paused by admin: why not'
    post resume_judge_worker_path(w), **ts
    assert_select '#judge-workers .judge-paused-manual', 0
    post judge_workers_path, params: { name: 'beta' }, **ts
    assert_select "turbo-stream[action=replace][target=judge-workers]"
    assert_select '#judge-workers', /beta/
    assert_select 'code', /\Acjw_/
    patch judge_worker_path(w), params: { judge_worker: { max_concurrency: 3 } }, **ts
    assert_select "turbo-stream[action=replace][target=judge-workers]"
    post revoke_judge_worker_path(w), **ts
    assert_select '#judge-workers tr', /alpha.*revoked/m
  end

  test 'the per worker forms and fields have unique ids' do
    sign_in_as('admin', 'admin')
    2.times { |i| JudgeWorker.issue!(name: "w#{i}", created_by: users(:admin)) }
    get grader_processes_path
    ids = css_select('#judge-workers [id]').map { |n| n['id'] }
    assert_equal ids.uniq.size, ids.size
    assert_select '#judge-workers .modal', 4
  end

  def admin_id = users(:admin).id

  test 'a second pause leaves the first reason and the first admin' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post pause_judge_worker_path(w), params: { reason: 'first' }, **ts
    assert_difference -> { AuditLog.where(auditable: w).count } => 0 do
      post pause_judge_worker_path(w), params: { reason: 'second' }, **ts
    end
    assert_match(/already paused/, response.body)
    assert_match(/warning/, response.body)
    assert_select "turbo-stream[action=replace][target=judge-workers]"
    assert_equal 'first', w.reload.pause_reason
    assert_select '#judge-workers .judge-paused-manual', 'Paused by admin: first'
  end

  test 'the audit row of a pause carries the reason' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post pause_judge_worker_path(w), params: { reason: 'disk swap' }, **ts
    row = AuditLog.where(auditable: w, action: 'update').last
    assert_equal [nil, 'disk swap'], row.object_changes['pause_reason']
  end

  test 'rotate re-renders the card along with the token' do
    sign_in_as('admin', 'admin')
    w, = JudgeWorker.issue!(name: 'alpha', created_by: users(:admin))
    post rotate_judge_worker_path(w), **ts
    assert_select 'turbo-stream[action=replace][target=judge-workers]'
    assert_select 'turbo-stream[action=update][target=judge-worker-token] code'
  end
end
