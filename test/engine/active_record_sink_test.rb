require 'test_helper'

# ActiveRecordSink writes what the library reports exactly as Compiler#compile
# wrote it before the move, and turns a library error into the GraderError
# the job chain handles.
class ActiveRecordSinkTest < ActiveSupport::TestCase
  setup do
    @sub = submissions(:add1_by_admin)
    @sub.update_columns(status: Submission.statuses[:submitted], points: 40, grader_comment: 'P-',
                        graded_at: Time.zone.parse('2026-01-01 10:00'), compiler_message: 'old')
    @sub.reload
    @sink = ActiveRecordSink.new(@sub)
  end

  def changed = @sub.previous_changes.keys.sort - %w[updated_at]

  test 'is a ResultSink' do
    assert_kind_of CafeJudge::ResultSink, @sink
  end

  test 'compiled, ok: the status and the message, nothing else' do
    @sink.compiled(CafeJudge::CompileResult.new(ok: true, message: 'fine', elapsed_ms: 900))
    assert_equal %w[compiler_message status], changed
    @sub.reload
    assert_equal ['compilation_success', 'fine', 40, 'P-'], [@sub.status, @sub.compiler_message, @sub.points, @sub.grader_comment]
  end

  test 'compiled, not ok: also zero points, the comment and the grading time' do
    @sink.compiled(CafeJudge::CompileResult.new(ok: false, message: 'error: x'))
    assert_equal %w[compiler_message graded_at grader_comment points status], changed
    @sub.reload
    assert_equal ['compilation_error', 'error: x', 0, 'Compilation error'],
                 [@sub.status, @sub.compiler_message, @sub.points, @sub.grader_comment]
    assert_in_delta Time.zone.now, @sub.graded_at, 60
  end

  test 'a 20,000-character message is stored as 15,000' do
    [true, false].each do |ok|
      @sink.compiled(CafeJudge::CompileResult.new(ok: ok, message: 'm' * 20_000))
      assert_equal "#{'m' * 14_997}...", @sub.reload.compiler_message
    end
  end

  test 'failed raises a GraderError carrying the message, the submission and the three flags' do
    error = CafeJudge::Error.new('staff text', message_for_user: 'student text', end_job: false, update_submission: false)
    raised = assert_raises(GraderError) { @sink.failed(error) }
    assert_equal ['staff text', @sub.id, 'student text', false, false],
                 [raised.message, raised.submission_id, raised.message_for_user, raised.end_job, raised.update_submission]

    defaults = assert_raises(GraderError) { @sink.failed(CafeJudge::Error.new('only staff text')) }
    assert_equal ['only staff text', true, true], [defaults.message_for_user, defaults.end_job, defaults.update_submission]
  end
end
