class CafeJudge::Compiler::Rust < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      "#{@host.compiler(:rust)}",
      "-o #{bin}",
      "-O",
      source
    ]
    return cmd.join ' '
  end
end
