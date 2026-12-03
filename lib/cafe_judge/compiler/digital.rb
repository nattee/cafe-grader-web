require 'fileutils'

class CafeJudge::Compiler::Digital < CafeJudge::Compiler
  SUBMIT_DIGITAL_FILENAME = 'submitted.dig'
  def build_compile_command(source, bin)
    # this basically is no-op
    cmd = [
      "/usr/bin/echo "
    ]
    return cmd.join ' '
  end

  def post_compile
    # running script
    digital_jar = @host.compiler(:digital)
    bin_text = "#!/bin/sh\njava -cp /my_lib/Digital.jar " +
      "CLI test " +
      "-circ #{CafeJudge::BoxPaths::BIN}/#{SUBMIT_DIGITAL_FILENAME} " +
      "-tests #{CafeJudge::BoxPaths::INPUT_FILE}\n"
    write_compiled(@exec_file, bin_text)

    # the submitted file
    write_compiled(@workspace.compile_dir + SUBMIT_DIGITAL_FILENAME, File.binread(@source_file), File.stat(@source_file).mode & 0o7777)
  end
end
