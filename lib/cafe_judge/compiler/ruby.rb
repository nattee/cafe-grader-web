class CafeJudge::Compiler::Ruby < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:ruby)),
      "-c #{dq(source)}",
    ]
    return cmd.join ' '
  end

  def post_compile
    source_text = File.read(@source_file)

    bin_text = "#!#{@host.compiler(:ruby)}\n"+source_text
    write_compiled(@exec_file, bin_text)
  end
end
