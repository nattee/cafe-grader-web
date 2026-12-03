class CafeJudge::Compiler::Ruby < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      "#{@host.compiler(:ruby)}",
      "-c \"#{source}\"",
    ]
    return cmd.join ' '
  end

  def post_compile
    source_text = File.read(@source_file)

    bin_text = "#!#{@host.compiler(:ruby)}\n"+source_text
    File.write(@exec_file, bin_text)
  end
end
