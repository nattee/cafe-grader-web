module CafeJudge
  # A sink that remembers what it was told, as [name, argument] pairs.
  class RecordingSink
    include ResultSink

    attr_reader :calls

    def initialize
      @calls = []
    end

    def compiled(result) = @calls << [:compiled, result]
    def testcase(result) = @calls << [:testcase, result]
    def done(summary) = @calls << [:done, summary]
    def failed(error) = @calls << [:failed, error]
  end
end
