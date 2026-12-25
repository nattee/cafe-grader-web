module JudgePool
  # Version of the judge API (/judge/v1) a worker and the server must share.
  PROTOCOL = 1

  # The submission cannot be described to a judge worker (a testcase with no
  # attached file, an unusable file name, ...). It is graded on the legacy path.
  class NotPoolable < StandardError; end
end
