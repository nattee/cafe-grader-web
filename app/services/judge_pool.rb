module JudgePool
  # The submission cannot be described to a judge worker (a testcase with no
  # attached file, an unusable file name, ...). It is graded on the legacy path.
  class NotPoolable < StandardError; end
end
