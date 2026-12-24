module CafeJudge
  # Outcome of compiling a submission. fault: nil for a compile that worked
  # or that the compiler itself refused (an ordinary compile error), else
  # the limit of the compile box that ended it — see CompileFault.
  CompileResult = Struct.new(:ok, :message, :elapsed_ms, :fault, keyword_init: true)
end
