class CafeJudge::Compiler::Rust < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:rust)),
      "-o #{q(bin)}",
      "-O",
      q(source)
    ]
    return cmd.join ' '
  end
end
