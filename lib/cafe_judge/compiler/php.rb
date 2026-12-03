class CafeJudge::Compiler::Php < CafeJudge::Compiler
  def build_compile_command(source, bin)
    # -l for php is linting
    cmd = [
      q(@host.compiler(:php)),
      "-l",
      q(source)
    ]
    return cmd.join ' '
  end

  def check_compile_result(out, err, status, meta)
    if meta['exitcode'] == 0
      # compiler finished successfully
      return CafeJudge::CompileResult.new(ok: true, message: out)
    else
      # compiler found some error
      # php output there error into out, not err
      return CafeJudge::CompileResult.new(ok: false, message: out)
    end
  end

  def post_compile
    source_text = File.read(@source_file)

    bin_text = "#!#{@host.compiler(:php)}\n"+source_text
    write_compiled(@exec_file, bin_text)
  end
end
