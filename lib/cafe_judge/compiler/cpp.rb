class CafeJudge::Compiler::Cpp < CafeJudge::Compiler
  def build_compile_command(source, bin)
    sources = [ source ]

    glob_dir = [
      [@workspace.source_dir, CafeJudge::BoxPaths::SOURCE],
      [@workspace.manager_dir, CafeJudge::BoxPaths::SOURCE_MANAGER],
    ]

    glob_dir.each do |dir|
      # find all .c or .cpp in the manager path
      base_pathname = Pathname.new(dir[0])
      # The glob pattern is updated to find both .c and .cpp files.
      # No special flag is needed.
      base_pathname.glob('**/*.cpp').each do |pn|
        relative_pn = pn.relative_path_from(dir[0])
        isolate_fn = dir[1] + relative_pn.to_s
        sources << isolate_fn unless sources.include? isolate_fn
      end
    end

    cmd = [
      q(@host.compiler(:cpp)),
      "-o #{q(bin)}",
      "-iquote #{CafeJudge::BoxPaths::SOURCE}",
      "-iquote #{CafeJudge::BoxPaths::SOURCE_MANAGER}",
      "-DEVAL -std=gnu++17 -O2 -pipe -s -static",
      sources.map { |file| q(file) }.join(' ')
    ]
    return cmd.join ' '
  end
end
