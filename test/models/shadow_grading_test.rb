require 'test_helper'

# Shadow grading (spec 7.2, 7.8 T2, T6-T9, T12, T16). THE ONE RULE under test:
# nothing a shadow job does changes the live submission, its evaluations or its
# live jobs, and a failure in shadow code never fails the live grading.
class ShadowGradingTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  def set(key, value) = GraderConfiguration.find_by!(key: key).update!(value: value.to_s)

  # A legacy submission selected by the share, with its shadow job claimable.
  def shadowed(priority: 0)
    set 'judge.shadow_share', '100'
    live = @sub.add_judge_job(@ds, priority)
    row = ShadowGrading.find_by!(submission_id: @sub.id)
    job = Job.find(row.job_id)
    env = job.envelope.deep_dup
    env['job']['requires'] = ['lang:cpp']
    job.update_columns(requires: ['lang:cpp'], envelope: env)
    [row, job.reload, live]
  end

  def shadow_run(result:, compile_ok: true)
    row, job, live = shadowed
    @live_before = live_state(job.id) # BEFORE the first shadow progress call
    job, token = leased(job)
    ids = snapshot_ids(job)
    events = [{ seq: 1, type: 'compiled', ok: compile_ok, compiler_message: 'text a worker wrote' }]
    if compile_ok
      events << { seq: 2, type: 'run_started' }
      ids.each_with_index do |id, i|
        r = result.respond_to?(:call) ? result.call(i) : result
        events << { seq: 3 + i, type: 'testcase', testcase_id: id, result: r, time_ms: 10 + i, memory_kb: 100 + i,
                    score: r == 'correct' ? 1 : 0, result_text: 'free text' }
      end
    end
    assert_equal :ok, progress(job, token, events)
    assert_equal @live_before, live_state(job.id), 'compiled and testcase events must not touch the live side'
    [row, job.reload, token, live]
  end

  # What the legacy scorer leaves: one evaluation row per testcase and the final write.
  def grade_live(results)
    ids = snapshot_ids(Job.find(ShadowGrading.find_by!(submission_id: @sub.id).job_id))
    rows = ids.each_with_index.map do |id, i|
      r = results.respond_to?(:call) ? results.call(i) : results
      Evaluation.create!(submission_id: @sub.id, testcase_id: id, result: r, score: (r == 'correct' ? 1 : 0), time: 10 + i, memory: 100 + i)
      { testcase_id: id, result: r, score: (r == 'correct' ? 1 : 0).to_d, time: 10 + i, memory: 100 + i }
    end
    s = JudgePool::SnapshotScorer.new(@env, rows).call
    @sub.reload.set_grading_complete(s[:points], s[:grading_text], s[:max_time], s[:max_mem])
  end

  # everything of the live side, for the byte-for-byte comparison
  def live_state(shadow_job_id)
    [Submission.find(@sub.id).attributes,
     Evaluation.where(submission_id: @sub.id).order(:id).map(&:attributes),
     Job.where(arg: @sub.id).where.not(id: shadow_job_id).order(:id).map(&:attributes)]
  end

  def sql_of
    seen = []
    cb = ->(*, payload) { seen << payload[:sql] unless payload[:name] == 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') { yield }
    seen
  end

  # ---- T2: the enqueue ----

  test 'T2: a legacy submission selected by the shadow share also gets a shadow job, and nothing of it is touched' do
    set 'judge.shadow_share', '100'
    live = @sub.add_judge_job(@ds)
    row = ShadowGrading.find_by!(submission_id: @sub.id)
    assert live.jt_compile?
    assert_equal live.id, row.live_job_id
    assert_equal 'pending', row.status
    shadow = Job.find(row.job_id)
    assert shadow.shadow
    assert shadow.envelope.dig('job', 'shadow')
    assert_equal live.id, @sub.reload.current_job_id
    assert Job.chain_current?(@sub.id, live.chain_id), 'the shadow row must not overtake the live chain'
    assert_equal 'submitted', @sub.status
  end

  test 'T2: the shadow job queues one behind the live priority' do
    row, job, = shadowed(priority: 5)
    assert_equal 4, job.priority
    assert_equal 4, job.envelope.dig('job', 'priority')
    assert row.pending?
  end

  test 'no shadow for a submission the dial sent to the pool, none at share 0, none for a forced legacy route' do
    set 'judge.shadow_share', '100'
    set 'judge.pool_share', '100'
    job = @sub.add_judge_job(@ds)
    assert job.jt_grade?
    assert_equal 0, ShadowGrading.count
    set 'judge.pool_share', '0'
    set 'judge.shadow_share', '0'
    assert @sub.add_judge_job(@ds).jt_compile?
    assert_equal 0, ShadowGrading.count
    set 'judge.shadow_share', '100'
    assert @sub.add_judge_job(@ds, 0, route: :legacy).jt_compile?
    assert_equal 0, ShadowGrading.count
  end

  test 'the share selects by submission id' do
    set 'judge.shadow_share', '10'
    s = JudgeRouting.settings
    @sub.stub(:id, 109) { assert JudgeRouting.shadow?(@sub, settings: s) }
    @sub.stub(:id, 110) { refute JudgeRouting.shadow?(@sub, settings: s) }
  end

  test 'a shadow job that cannot be built does not stop the live grading' do
    set 'judge.shadow_share', '100'
    [JudgePool::NotPoolable.new('no file'), RuntimeError.new('boom')].each do |err|
      JudgePool::EnvelopeStore.stub(:build, ->(*_a, **_k) { raise err }) do
        live = @sub.add_judge_job(@ds)
        assert live.persisted?
        assert live.wait?
        assert_equal live.id, @sub.reload.current_job_id
      end
    end
    assert_equal 0, ShadowGrading.count
    assert_equal 0, Job.where(job_type: :grade).count
  end

  test 'a database error while creating the shadow cannot roll the live job back' do
    set 'judge.shadow_share', '100'
    Job.stub(:add_grade_job, ->(*_a, **_k) { raise ActiveRecord::Deadlocked, 'deadlock' }) do
      live = @sub.add_judge_job(@ds)
      assert Job.exists?(live.id)
      assert_equal live.id, @sub.reload.current_job_id
    end
    assert_equal 0, ShadowGrading.count
  end

  test 'the shadow is enqueued after an outer transaction commits, not inside it' do
    set 'judge.shadow_share', '100'
    inside = nil
    Submission.transaction do
      @sub.add_judge_job(@ds)
      inside = ShadowGrading.count
    end
    assert_equal 0, inside
    assert_equal 1, ShadowGrading.count
  end

  # ---- results never reach the submission ----

  test 'shadow results never reach the submission' do
    row, job, token, = shadow_run(result: 'wrong')
    assert_equal 200, complete(job, token, outcome: 'done').status
    assert_equal @live_before, live_state(job.id)
    assert_empty Evaluation.where(submission_id: @sub.id)
    row.reload
    assert_equal 'graded', row.status
    assert_equal 0, row.points
    assert_equal '[--]', row.grader_comment
    assert job.reload.success?
  end

  test 'progress of a shadow job writes the shadow row only, and keeps numbers, not worker text' do
    row, job, _token, = shadow_run(result: 'correct')
    assert_equal @live_before, live_state(job.id)
    row.reload
    assert_equal true, row.compile_ok
    assert_equal snapshot_ids(job).map(&:to_s).sort, row.evaluations.keys.sort
    one = row.evaluations.values.first
    assert_equal %w[memory result score time], one.keys.sort
    assert_equal 'correct', one['result']
    assert_equal @worker.id, row.judge_worker_id
    refute_match(/free text|a worker wrote/, row.attributes.to_json)
  end

  test 'a shadow compile error stores 0 points and the live compiler message is untouched' do
    row, job, token, = shadow_run(result: nil, compile_ok: false)
    assert_equal 200, complete(job, token, outcome: 'compilation_error').status
    assert_equal @live_before, live_state(job.id)
    row.reload
    assert_equal 'graded', row.status
    assert_equal false, row.compile_ok
    assert_equal 0, row.points
    assert_equal 'Compilation error', row.grader_comment
  end

  test 'a shadow compilation_error complete is refused when the compile succeeded' do
    row, job, token, = shadow_run(result: 'correct')
    assert_equal 422, complete(job, token, outcome: 'compilation_error').status
    assert job.reload.process?
    assert row.reload.pending?
  end

  test 'T6a for a shadow: results missing is a 422 and writes nothing' do
    row, job, token, = shadowed.then { |r, j, l| [r, *leased(j), l] }
    progress(job, token, [{ seq: 1, type: 'compiled', ok: true, compiler_message: '' },
                          { seq: 2, type: 'testcase', testcase_id: snapshot_ids(job).first, result: 'correct', score: 1 }])
    before = [row.reload.attributes, live_state(job.id)]
    r = complete(job, token, outcome: 'done')
    assert_equal 422, r.status
    assert_equal snapshot_ids(job).drop(1), r.body[:missing]
    assert_equal before, [row.reload.attributes, live_state(job.id)]
    assert job.reload.process?
  end

  test 'T6b for a shadow: zero weights fail the row and the job, and the submission is untouched' do
    row, job, token, = shadow_run(result: 'correct')
    env = job.envelope.deep_dup
    env['dataset']['testcases'].each { |t| t['weight'] = 0 }
    job.update_columns(envelope: env)
    before = live_state(job.id)
    assert_equal 200, complete(job, token, outcome: 'done').status
    assert_equal before, live_state(job.id)
    assert_equal 'failed', row.reload.status
    assert_match(/weights are zero/, row.failure['message'])
    assert job.reload.error?
  end

  test 'T6: a repeated complete of a shadow job is a 200 that changes nothing' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    snap = [row.reload.attributes, job.reload.attributes]
    assert_equal 200, complete(job, token, outcome: 'done').status
    assert_equal snap, [row.reload.attributes, job.reload.attributes]
    assert_equal 409, complete(job, token, outcome: 'done', worker: @other).status
  end

  test 'T7 for a shadow: the dataset changed ends the job, fails the row, starts nothing' do
    row, job, token, = shadow_run(result: 'correct')
    @ds.testcases.create!(problem_id: @ds.problem_id, num: 99, weight: 10, group: 1, input: 'i', sol: 's')
    jobs = Job.count
    before = live_state(job.id)
    r = complete(job, token, outcome: 'done')
    assert_equal 200, r.status
    assert_not r.body[:regraded]
    assert_equal jobs, Job.count
    assert_equal before, live_state(job.id)
    assert_equal 'failed', row.reload.status
    assert_equal 'dataset_changed', row.failure['class']
  end

  # ---- the diff: both orders ----

  test 'the diff runs when the second of the two finishes: shadow first' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    assert_nil row.reload.diff_verdict # the live side is not final yet
    assert_equal 'graded', row.status
    grade_live('correct')
    assert_equal 'same', row.reload.diff_verdict
  end

  test 'the diff runs when the second of the two finishes: live first' do
    row, job, token, = shadow_run(result: 'correct')
    grade_live('correct')
    assert_nil row.reload.diff_verdict # the shadow is not graded yet
    complete(job, token, outcome: 'done')
    assert_equal 'same', row.reload.diff_verdict
  end

  test 'a rejudge between the two supersedes the row; the old shadow is never diffed' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    @sub.add_judge_job(@ds)          # rejudge (share still 100: a new shadow row is made)
    assert_equal 'superseded', row.reload.status
    assert_nil row.diff_verdict
    grade_live('correct')
    assert_equal 'superseded', row.reload.status
    assert_nil row.diff_verdict
  end

  test 'a graded row left by an earlier generation is superseded by the live hook when the dial is back at 0' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    set 'judge.shadow_share', '0'
    @sub.add_judge_job(@ds)          # at share 0 the rejudge pays no query to supersede
    assert_equal 'graded', row.reload.status
    sub = @sub.reload
    sub.set_grading_complete(0, '[-]', 1, 1) # the live hook finds the row and sees the generation moved on
    assert_equal 'superseded', row.reload.status
  end

  test 'T to P is benign' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    grade_live(->(i) { i.zero? ? 'time_limit' : 'correct' })
    assert_equal 'benign', row.reload.diff_verdict
  end

  test 'a different score is a mismatch' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    grade_live('wrong')
    assert_equal 'mismatch', row.reload.diff_verdict
  end

  test 'a compile error on one side is structural, on both sides the same' do
    row, job, token, = shadow_run(result: nil, compile_ok: false)
    complete(job, token, outcome: 'compilation_error')
    grade_live('correct')
    assert_equal 'structural', row.reload.diff_verdict

    ShadowGrading.delete_all
    Evaluation.where(submission_id: @sub.id).delete_all
    row2, job2, token2, = shadow_run(result: nil, compile_ok: false)
    complete(job2, token2, outcome: 'compilation_error')
    @sub.reload.update!(status: :compilation_error, points: 0, grader_comment: 'Compilation error')
    assert_equal 'same', row2.reload.diff_verdict
  end

  test 'a live grading error is not compared: no verdict; Retry then done diffs it; a day of error is structural' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    @sub.reload.set_grading_error('Internal grading error')
    assert_nil row.reload.diff_verdict
    assert_equal 'graded', row.status
    # the catch-up does not look at it
    row.update_columns(updated_at: 10.minutes.ago)
    assert_equal 0, ShadowGrading.catch_up!
    # Retry regrades in place: the same generation reaches a real final status
    grade_live('correct')
    assert_equal 'same', row.reload.diff_verdict

    ShadowGrading.delete_all
    Evaluation.where(submission_id: @sub.id).delete_all
    row2, job2, token2, = shadow_run(result: 'correct')
    complete(job2, token2, outcome: 'done')
    @sub.reload.set_grading_error('Internal grading error')
    row2.update_columns(updated_at: 3.days.ago)   # graded long ago ...
    Submission.where(id: @sub.id).update_all(graded_at: 2.hours.ago) # ... but the live error is recent
    ShadowGrading.cleanup!
    assert_nil row2.reload.diff_verdict
    Submission.where(id: @sub.id).update_all(graded_at: 2.days.ago)
    ShadowGrading.cleanup!
    assert_equal 'structural', row2.reload.diff_verdict
  end

  test 'a time limit that is not benign is timing' do
    row, job, token, = shadow_run(result: ->(i) { i.zero? ? 'time_limit' : 'correct' })
    complete(job, token, outcome: 'done')
    grade_live(->(i) { i.zero? ? 'wrong' : 'correct' })
    assert_equal 'timing', row.reload.diff_verdict
  end

  # ---- T12, T16 ----

  test 'T12 for a shadow: three failures leave the row failed with the report and the submission untouched' do
    row, job, = shadowed
    3.times do |i|
      job.update_columns(updated_at: 2.minutes.ago)
      job, token = leased(job)
      before = live_state(job.id)
      complete(job, token, outcome: 'infrastructure_error', failure: { class: 'agent_exception', phase: 'run', message: "m#{i}" })
      assert_equal before, live_state(job.id)
      job.reload
    end
    assert job.error?
    assert_equal 3, job.spent_attempts
    row.reload
    assert_equal 'failed', row.status
    assert_equal 'agent_exception', row.failure['class']
    assert_equal 'm2', row.failure['message']
    assert_equal 'submitted', @sub.reload.status
  end

  test 'a requeued shadow job starts from a clean row' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'agent_exception', phase: 'run', message: 'x' })
    assert_equal @live_before, live_state(job.id)
    row.reload
    assert_equal({}, row.evaluations)
    assert_nil row.compile_ok
    assert_equal 'pending', row.status
    assert job.reload.wait?
  end

  test 'T12: a shadow whose lease ran out three times is failed by the sweep' do
    row, job, = shadowed
    before = live_state(job.id)
    3.times do
      job.update_columns(updated_at: 2.minutes.ago)
      job, = leased(job)
      job.update_columns(lease_expires_at: 1.minute.ago)
      JudgePool::Sweep.run!
      job.reload
    end
    assert job.error?
    assert_equal 'failed', row.reload.status
    assert_equal 'lease expired', row.failure['result']
    assert_equal before, live_state(job.id)
    assert_equal 'submitted', @sub.reload.status
  end

  test 'T16: a rejudge supersedes the shadow job and its row' do
    row, job, live = shadowed
    assert row.pending?
    @sub.add_judge_job(@ds)
    assert job.reload.error?
    assert_equal Job::SUPERSEDED_RESULT, job.result
    assert_equal 'superseded', row.reload.status
    assert live.reload.error?
    assert_equal 2, ShadowGrading.where(submission_id: @sub.id).count # the new generation has its own
  end

  test 'a leased shadow job that is superseded fails its next request, writing nothing' do
    row, job, token, = shadow_run(result: 'correct')
    @sub.add_judge_job(@ds)
    assert_equal :lost, progress(job, token, [{ seq: 50, type: 'note', text: 'x' }])
    assert_equal 409, complete(job, token, outcome: 'done').status
    assert_equal 'superseded', row.reload.status
  end

  # ---- legacy safety ----

  test 'on a database without the table a submission still reaches done and no query names it' do
    set 'judge.shadow_share', '100'
    ShadowGrading.stub(:table_present?, false) do
      seen = sql_of do
        job = @sub.add_judge_job(@ds)
        assert job.jt_compile?
        assert @sub.reload.set_grading_complete(100, '[P]', 1, 1)
      end
      assert_equal 'done', @sub.reload.status
      assert_empty seen.grep(/shadow_gradings/)
    end
    assert_equal 0, Job.where(shadow: true).count
  end

  test 'without the pool columns add_judge_job and the final-status hook run and no query names the table' do
    set 'judge.shadow_share', '100'
    Job.stub(:pool_schema?, false) do
      seen = sql_of do
        assert @sub.add_judge_job(@ds).jt_compile?
        assert @sub.reload.set_grading_complete(100, '[P]', 1, 1)
      end
      assert_empty seen.grep(/shadow_gradings/)
    end
    assert_equal 0, ShadowGrading.count
  end

  test 'add_judge_job at share 0 issues no query beyond the dial read' do
    set 'judge.shadow_share', '0'
    @sub.add_judge_job(@ds) # warm
    with_shadow = sql_of { @sub.add_judge_job(@ds) }.size
    without = ShadowGrading.stub(:enqueue, nil) do
      ShadowGrading.stub(:supersede_for!, nil) { sql_of { @sub.add_judge_job(@ds) }.size }
    end
    puts "\n[shadow] add_judge_job queries at share 0: #{with_shadow} with the shadow code, #{without} with it stubbed out" if ENV['SHOW_QUERY_COUNTS']
    assert_equal without, with_shadow
    assert_empty sql_of { @sub.add_judge_job(@ds) }.grep(/shadow_gradings/)
  end

  test 'the final-status hook: no query unless status changed to a final one, then one indexed query' do
    @sub.reload
    seen = sql_of { @sub.update!(max_runtime: 3) }
    assert_empty seen.grep(/shadow_gradings/)
    seen = sql_of { @sub.update!(status: :evaluating) }
    assert_empty seen.grep(/shadow_gradings/)
    seen = sql_of { @sub.set_grading_complete(100, '[P]', 1, 1) }
    hits = seen.grep(/shadow_gradings/)
    assert_equal 1, hits.size
    assert_match(/submission_id/, hits.first)
    assert_match(/status/, hits.first)
  end

  test 'a failure of the diff never fails the live final write' do
    ShadowGrading.stub(:where, ->(*_a, **_k) { raise ActiveRecord::StatementInvalid, 'gone' }) do
      assert @sub.set_grading_complete(100, '[P]', 1, 1)
    end
    assert_equal 'done', @sub.reload.status
  end

  test 'a failure of the diff after a shadow complete never changes the answer' do
    row, job, token, = shadow_run(result: 'correct')
    ShadowGrading.stub(:find_by, ->(*_a, **_k) { raise ActiveRecord::StatementInvalid, 'gone' }) do
      assert_equal 200, complete(job, token, outcome: 'done').status
    end
    assert job.reload.success?
    assert_equal 'graded', row.reload.status
  end

  # ---- the card, the cleanup ----

  test 'the card is nil without a row in 7 days, counts per verdict and state, and bounds the list' do
    assert_nil ShadowGrading.card
    old = ShadowGrading.create!(submission_id: 1, job_id: 9_000_001, live_job_id: 1, status: 'graded', diff_verdict: 'mismatch')
    old.update_columns(created_at: 8.days.ago)
    assert_nil ShadowGrading.card
    60.times do |i|
      ShadowGrading.create!(submission_id: 1, job_id: 9_100_000 + i, live_job_id: 1, status: 'graded', diff_verdict: i.even? ? 'mismatch' : 'structural')
    end
    ShadowGrading.create!(submission_id: 2, job_id: 9_200_000, live_job_id: 1, status: 'graded', diff_verdict: 'same')
    ShadowGrading.create!(submission_id: 3, job_id: 9_200_001, live_job_id: 1, status: 'pending')
    card = nil
    seen = sql_of { card = ShadowGrading.card }
    assert_equal 3, seen.size
    assert_empty seen.grep(/evaluations/)
    assert_equal({ 'graded' => 61, 'pending' => 1 }, card.by_status)
    assert_equal 30, card.by_verdict['mismatch']
    assert_equal 1, card.by_verdict['same']
    assert_equal ShadowGrading::CARD_LIST_LIMIT, card.flagged.size
    assert_equal card.flagged.map { |r| r[:id] }.sort.reverse, card.flagged.map { |r| r[:id] }
  end

  test 'cleanup! deletes rows older than 90 days in batches and settles orphaned pending rows' do
    rows = Array.new(5) { |i| ShadowGrading.create!(submission_id: 1, job_id: 9_300_000 + i, live_job_id: 1, status: 'graded') }
    rows.first(4).each { |r| r.update_columns(created_at: 91.days.ago) }
    keep = rows.last
    errored = Job.create!(job_type: :grade, status: :error, arg: 1, shadow: true)
    orphan = ShadowGrading.create!(submission_id: 1, job_id: errored.id, live_job_id: 1, status: 'pending')
    assert_equal 4, ShadowGrading.cleanup!(batch: 2)
    assert ShadowGrading.exists?(keep.id)
    assert_equal 'superseded', orphan.reload.status
  end

  # ---- fix round 1 ----

  # scores: one per snapshot testcase (the fixture has 2); expected: what both sides must store
  def assert_scores_match_live(scores, expected)
    row, job, token, = shadow_run(result: 'correct')
    ids = snapshot_ids(job)
    assert_equal scores.size, ids.size
    events = ids.each_with_index.map do |id, i|
      { seq: 100 + i, type: 'testcase', testcase_id: id, result: 'partial', score: scores[i], time_ms: 1, memory_kb: 1 }
    end
    assert_equal :ok, progress(job, token, events)
    ids.each_with_index { |id, i| assert_equal expected[i].to_d, row.reload.evaluations[id.to_s]['score'].to_d }
    sink = ActiveRecordSink.new(@sub, dataset: @ds, testcases: Testcase.where(id: ids).to_a)
    ids.each_with_index do |id, i|
      sink.testcase(CafeJudge::TestcaseResult.new(testcase_id: id, fields: { result: 'partial', score: scores[i], time: 1, memory: 1 }))
    end
    assert_equal 200, complete(job, token, outcome: 'done').status
    live = Evaluation.where(submission_id: @sub.id).pluck(:testcase_id, :score).to_h
    ids.each_with_index do |id, i|
      assert_equal expected[i].to_d, live[id]
      assert_equal live[id], row.reload.evaluations[id.to_s]['score'].to_d
    end
    rows = ids.map { |id| { testcase_id: id, result: 'partial', score: live[id], time: 1, memory: 1 } }
    s = JudgePool::SnapshotScorer.new(@env, rows).call
    @sub.reload.set_grading_complete(s[:points], s[:grading_text], 1, 1)
    assert_equal 'same', row.reload.diff_verdict
    assert_equal @sub.points, row.points
  end

  test 'a long fraction is rounded to the column scale and an out-of-range score is clamped, on both sides' do
    assert_scores_match_live([0.6666666666666666, 1.7], [0.666667, 1.0])
  end

  test 'a negative score is clamped to 0 and a plain fraction is kept, on both sides' do
    assert_scores_match_live([0.5, -0.3], [0.5, 0.0])
  end

  test 'the catch-up diffs a graded undiffed row 3 minutes old and leaves one of 1 minute' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'done')
    # the live final write whose hook was missed
    Submission.where(id: @sub.id).update_all(status: Submission.statuses[:done])
    grade_ids = snapshot_ids(job)
    grade_ids.each { |id| Evaluation.create!(submission_id: @sub.id, testcase_id: id, result: 'correct', score: 1, time: 10, memory: 100) }
    live = row.reload
    Submission.where(id: @sub.id).update_all(points: live.points, grader_comment: live.grader_comment)
    row.update_columns(updated_at: 1.minute.ago)
    JudgePool::Sweep.run!
    assert_nil row.reload.diff_verdict
    row.update_columns(updated_at: 3.minutes.ago)
    JudgePool::Sweep.run!
    assert_equal 'same', row.reload.diff_verdict
  end

  test 'the catch-up leaves a row whose live side is still grading, and is bounded by id' do
    rows = Array.new(3) { |i| ShadowGrading.create!(submission_id: @sub.id, job_id: 9_600_000 + i, live_job_id: 1, status: 'graded') }
    rows.each { |r| r.update_columns(updated_at: 5.minutes.ago) }
    @sub.update_columns(status: Submission.statuses[:evaluating], current_job_id: 1)
    assert_equal 0, ShadowGrading.catch_up!
    @sub.update_columns(current_job_id: 2) # the generation moved on
    assert_equal 2, ShadowGrading.catch_up!(limit: 2)
    assert_equal %w[superseded superseded graded], rows.map { |r| r.reload.status }
  end

  test 'a shadow job fault never quarantines the dataset and never counts toward the escalation' do
    row, job, = shadowed
    job, token = leased(job)
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'initializer_failed', phase: 'init', message: 'm' })
    assert_nil @ds.reload.judge_quarantined_at
    assert job.reload.error?
    assert_equal 'failed', row.reload.status
    assert_equal 'initializer_failed', row.failure['class']
    # shadow job faults of one class do not count for the live pool's escalation
    3.times do
      sj = Job.create!(job_type: :grade, status: :error, arg: @sub.id, dataset_id: @ds.id, shadow: true)
      JudgeJobEvent.append!(sj, type: 'failed', payload: { 'class' => 'agent_exception' })
    end
    assert_equal 0, JudgePool::Quarantine.recent_fault_jobs(@ds.id, 'agent_exception')
    refute JudgePool::Quarantine.escalate!(@ds.id, 'agent_exception')
    assert_nil @ds.reload.judge_quarantined_at
  end

  test 'a worker fault of a shadow job still writes the worker last_failure' do
    row, job, token, = shadow_run(result: 'correct')
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'disk_full', phase: 'fetch', message: 'm' })
    assert_equal 'disk_full', @worker.reload.last_failure['class']
    assert job.reload.wait?
  end

  test 'the live transaction holds no shadow statement: they follow its release' do
    set 'judge.shadow_share', '100'
    @sub.add_judge_job(@ds) # warm
    seen = []
    cb = ->(*, payload) { seen << payload[:sql] }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') { @sub.add_judge_job(@ds) }
    cur = seen.index { |q| q =~ /UPDATE .submissions. SET .*current_job_id/ }
    rel = seen.each_index.find { |i| i > cur && seen[i] =~ /RELEASE SAVEPOINT/ }
    first_shadow = seen.index { |q| q =~ /shadow_gradings/ }
    assert cur && rel && first_shadow
    assert_operator first_shadow, :>, rel
  end

  test 'a repair-assist copy (Submission#shadow?) never gets a shadow grading' do
    set 'judge.shadow_share', '100'
    @sub.update_columns(repaired_from_id: submissions(:add1_by_admin).id)
    assert @sub.reload.shadow?
    live = @sub.add_judge_job(@ds)
    assert live.jt_compile?
    assert_equal 0, ShadowGrading.where(submission_id: @sub.id).count
    assert_nil ShadowGrading.enqueue(@sub, @ds, live, settings: JudgeRouting.settings)
  end

  test 'enqueue refuses when the live generation is no longer current' do
    set 'judge.shadow_share', '100'
    live = @sub.add_judge_job(@ds)
    ShadowGrading.delete_all
    @sub.update_columns(current_job_id: live.id + 100)
    assert_nil ShadowGrading.enqueue(@sub, @ds, live, settings: JudgeRouting.settings)
    assert_equal 0, ShadowGrading.count
  end

  test 'the sweep ends a shadow job nobody took in an hour: job error, row failed' do
    row, job, = shadowed
    job.update_columns(created_at: 2.hours.ago, updated_at: 2.hours.ago)
    before = live_state(job.id)
    JudgePool::Sweep.run!
    assert job.reload.error?
    assert_equal 'failed', row.reload.status
    assert_equal 'not_claimed', row.failure['class']
    assert_equal before, live_state(job.id)
    # a younger one is left
    row2 = ShadowGrading.create!(submission_id: @sub.id, job_id: (j = Job.create!(job_type: :grade, status: :wait, arg: @sub.id, shadow: true, dataset_id: @ds.id)).id, live_job_id: 1)
    JudgePool::Sweep.run!
    assert j.reload.wait?
    assert row2.reload.pending?
  end

  test 'cleanup! settles a pending row whose job row is gone' do
    r = ShadowGrading.create!(submission_id: 1, job_id: 9_700_001, live_job_id: 1, status: 'pending')
    ShadowGrading.cleanup!
    assert_equal 'superseded', r.reload.status
  end

  test 'the flagged list is newest first by created_at' do
    a = ShadowGrading.create!(submission_id: 1, job_id: 9_800_001, live_job_id: 1, status: 'graded', diff_verdict: 'mismatch')
    b = ShadowGrading.create!(submission_id: 1, job_id: 9_800_002, live_job_id: 1, status: 'graded', diff_verdict: 'mismatch')
    a.update_columns(created_at: 1.minute.ago)
    b.update_columns(created_at: 3.minutes.ago)
    assert_equal [a.id, b.id], ShadowGrading.card.flagged.map { |r| r[:id] }
  end

  test 'after_live_generation of an older generation leaves the newer generation\'s pending row alone' do
    set 'judge.shadow_share', '100'
    old_live = @sub.add_judge_job(@ds)
    new_live = @sub.add_judge_job(@ds)
    fresh = ShadowGrading.find_by!(live_job_id: new_live.id)
    assert fresh.pending?
    ShadowGrading.after_live_generation(@sub, @ds, old_live, settings: JudgeRouting.settings) # the late callback
    assert fresh.reload.pending?
    assert_equal 1, ShadowGrading.where(live_job_id: old_live.id).count
    assert_equal 1, ShadowGrading.where(live_job_id: new_live.id).count
  end

  test 'the one-hour rule counts from the last time the shadow job was queued' do
    row, job, = shadowed
    # claimed once, requeued ten minutes ago: not an hour in the queue yet
    job.update_columns(created_at: 2.hours.ago, updated_at: 10.minutes.ago, attempts: 1)
    JudgePool::Sweep.run!
    assert job.reload.wait?
    assert row.reload.pending?
    # an hour since the requeue: over, like a job never claimed (it used to wait forever)
    job.update_columns(updated_at: 61.minutes.ago)
    JudgePool::Sweep.run!
    assert job.reload.error?
    assert_equal 'not_claimed', row.reload.failure['class']
  end
end
