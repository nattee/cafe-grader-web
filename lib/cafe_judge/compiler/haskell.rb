class CafeJudge::Compiler::Haskell < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      "#{@host.compiler(:haskell)}",
      "-odir /mybin",
      "-outputdir /mybin",
      "-o #{bin}",
      source
    ]
    return cmd.join ' '
  end
end
