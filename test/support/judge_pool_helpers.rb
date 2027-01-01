# Helpers for the tests of the judge pool (a `grade` job and its envelope).
module JudgePoolHelpers
  # A submission and its live dataset, with an input and an answer file
  # attached to every testcase (what a stored envelope needs). `other: true`
  # gives a second submission of the same problem instead of the fixture one.
  # Returns [submission, dataset].
  def poolable_submission(other: false)
    sub = submissions(:add1_by_admin)
    ds = sub.problem.live_dataset
    ds.testcases.each do |tc|
      tc.inp_file.attach(io: StringIO.new(tc.input.to_s), filename: 'in.txt') unless tc.inp_file.attached?
      tc.ans_file.attach(io: StringIO.new(tc.sol.to_s), filename: 'ans.txt') unless tc.ans_file.attached?
    end
    if other
      sub = sub.dup
      sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
      sub.save!(validate: false)
    end
    [sub, ds]
  end
end
