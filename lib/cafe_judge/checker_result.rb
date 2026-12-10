require 'bigdecimal'

module CafeJudge
  # Verdict of a checker on one testcase.
  CheckerResult = Struct.new(:result,   # :correct, :wrong, :partial, :time_limit, :grader_error, ...
                             :score,    # the score from 0.00 to 1.00
                             :comment   # additional comment (displayed to the user)
                            ) do
    def self.correct(score: BigDecimal('1'), comment: nil)
      new(result: :correct, score: score, comment: comment)
    end

    def self.wrong(score: BigDecimal('0'), comment: nil)
      new(result: :wrong, score: score, comment: comment)
    end

    def self.partial(score:, comment: nil)
      new(result: :partial, score: score, comment: comment)
    end

    def self.grader_error(comment:)
      new(result: :grader_error, score: nil, comment: comment)
    end

    def self.by_score(score:, comment: nil)
      if score.to_f == 1
        correct(comment: comment)
      elsif score.to_f == 0
        wrong(comment: comment)
      else
        partial(score: score, comment: comment)
      end
    end
  end
end
