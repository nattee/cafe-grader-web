class CafeJudge::Compiler::Go < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:go)),
      "build",
      "-o #{q(bin)}",
      q(source)
    ]
    return cmd.join ' '
  end
end
