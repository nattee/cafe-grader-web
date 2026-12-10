class CafeJudge::Compiler::Haskell < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:haskell)),
      "-odir /mybin",
      "-outputdir /mybin",
      "-o #{q(bin)}",
      q(source)
    ]
    return cmd.join ' '
  end
end
