class CafeJudge::Compiler::Go < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      "#{@host.compiler(:go)}",
      "build",
      "-o #{bin}",
      source
    ]
    return cmd.join ' '
  end
end
