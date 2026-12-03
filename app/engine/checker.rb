# The checker moved into the library (CafeJudge::Checker,
# lib/cafe_judge/checker.rb), which CafeJudge::Evaluator runs after each
# testcase. This class keeps the name Checker.get_checker returns and stays
# the lightest class that mixes JudgeBase in, for the tests of JudgeBase.
class Checker
  include JudgeBase

  # return appropriate checker class for the submission
  def self.get_checker(submission)
    # TODO: should return appropriate scorer class
    return self
  end
end
