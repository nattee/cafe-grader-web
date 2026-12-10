class CafeJudge::Compiler::Java < CafeJudge::Compiler
  def pre_compile
    @classname = nil
    new_source = []

    @envelope.submission.source_bytes.each_line do |line|
      line.encode!('UTF-8', 'UTF-8', invalid: :replace, replace: '')
      md = /\s*public\s*class\s*(\w*)/.match(line)
      if md
        @classname=md[1]
        log "detect classname #{@classname}"
      end
      new_source << line unless line =~ /\s*package\s*[\w\.]+\s*\;/
    end

    if @classname
      @new_source_file = @workspace.source_dir + "#{@classname}.java"
      File.write(@new_source_file, new_source.join("\n"))
      log "writing new file to #{@new_source_file}"
    else
      raise CafeJudge::Error.new("Cannot find a public class in the file")
    end
  end

  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:javac)),
      "-encoding utf8",
      q(CafeJudge::BoxPaths::SOURCE + "#{@classname}.java"),
      "-d #{CafeJudge::BoxPaths::BIN}",
    ]
    return cmd.join ' '
  end

  # build a script that runs the java file
  def post_compile
    bin_text = "#!/bin/sh\njava -cp #{CafeJudge::BoxPaths::BIN} #{@classname}"
    write_compiled(@exec_file, bin_text)
  end
end
