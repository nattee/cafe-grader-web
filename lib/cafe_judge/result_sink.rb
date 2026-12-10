module CafeJudge
  # Where a grading reports to. The host implements these four calls.
  module ResultSink
    def compiled(_result) = raise(NotImplementedError)
    def testcase(_result) = raise(NotImplementedError)
    def done(_summary) = raise(NotImplementedError)
    def failed(_error) = raise(NotImplementedError)
  end
end
