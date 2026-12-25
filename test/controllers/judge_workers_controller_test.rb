require 'test_helper'

class JudgeWorkersControllerTest < ActionDispatch::IntegrationTest
  def ts = { as: :turbo_stream }

  test 'a normal user and a group editor are redirected from every action' do
    w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
    [['john', 'hello'], ['mary', 'mary']].each do |login, pw|
      sign_in_as(login, pw)
      post judge_workers_path, params: { name: 'x' }, **ts
      assert_redirected_to list_main_path
      patch judge_worker_path(w), params: { max_concurrency: 2 }, **ts
      assert_redirected_to list_main_path
      %i[rotate revoke pause resume].each do |a|
        post send("#{a}_judge_worker_path", w), **ts
        assert_redirected_to list_main_path
      end
      get logout_main_path if respond_to?(:logout_main_path)
    end
    assert_nil JudgeWorker.find_by(name: 'x')
    assert_equal 0, AuditLog.where(auditable: w, action: %w[rotate_token revoke_token]).count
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
