module CafeJudge
  # Outcome of compiling a submission.
  CompileResult = Struct.new(:ok, :message, :elapsed_ms, keyword_init: true)
end
