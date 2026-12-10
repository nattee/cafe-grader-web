require 'fileutils'

class CafeJudge::Compiler::Python < CafeJudge::Compiler
  def build_compile_command(isolate_source, isolate_bin)
    cmd = [
      q(@host.compiler(:python)),
      "-c #{dq("import py_compile; py_compile.compile(#{py_str(isolate_source)},#{py_str("#{isolate_bin}c")})")}",
    ]
    return cmd.join ' '
  end

  def check_compile_result(out, err, status, meta)
    if File.exist?("#{@exec_file}c")
      # compiler finished successfully
      return CafeJudge::CompileResult.new(ok: true, message: out)
    else
      # compiler found some error
      return CafeJudge::CompileResult.new(ok: false, message: err)
    end
  end

  # in managers mode, even though we have compiled the file,
  # we directly run the source file and also copy any managers
  def post_compile
    # also copy any managers
    if @envelope.dataset.with_managers?
      # in managers modes, we copy all managers and the submission source file
      # as the compiled result and create another script that runs the main file
      Dir.glob(@workspace.manager_dir + '*').each do |fn|
        copy_into_compile_dir(fn)
      end
      copy_into_compile_dir(@source_file)

      bin_text = "#!/bin/sh\n" +
        "#{q(@host.compiler(:python))} #{q(CafeJudge::BoxPaths::BIN + @envelope.dataset.main_filename)}"
      write_compiled(@exec_file, bin_text)
    else
      # build script with shebang
      source_text = File.read(@source_file)
      bin_text = "#!#{@host.compiler(:python)}\n"+source_text
      write_compiled(@exec_file, bin_text)
    end
  end
end
