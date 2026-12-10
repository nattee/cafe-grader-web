class CafeJudge::Compiler::Pascal < CafeJudge::Compiler
  def build_compile_command(source, bin)
    cmd = [
      q(@host.compiler(:pas)),
      "-O1 -XS -dCONTEST",
      # worker.yml `compiler_options: pas:` (written by `bin/rails engine:detect`):
      # fpc learns its unit path from /etc/fpc.cfg, a single file the sandbox
      # cannot mount (isolate binds directories only)
      @host.compiler_options_for('pas'),
      "-o#{q(bin)}",
      q(source)
    ]
    return cmd.join ' '
  end
end
