require 'fileutils'

class CafeJudge::Compiler::Python < CafeJudge::Compiler
  def build_compile_command(isolate_source, isolate_bin)
    cmd = [
      "#{@host.compiler(:python)}",
      "-c \"import py_compile; py_compile.compile('#{isolate_source}','#{isolate_bin}c')\"",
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
        FileUtils.cp(fn, @workspace.compile_dir)
      end
      FileUtils.cp(@source_file, @workspace.compile_dir)

      bin_text = "#!/bin/sh\n" +
        "#{@host.compiler(:python)} #{CafeJudge::BoxPaths::BIN + @envelope.dataset.main_filename}"
      File.write(@exec_file, bin_text)
    else
      # build script with shebang
      source_text = File.read(@source_file)
      bin_text = "#!#{@host.compiler(:python)}\n"+source_text
      File.write(@exec_file, bin_text)
    end
  end
end
