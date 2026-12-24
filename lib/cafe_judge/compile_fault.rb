module CafeJudge
  # Why a compile failed, when the cause is a limit of the compile box and
  # not what the compiler said about the program. Read from isolate's meta
  # file and from the compiler's output.
  #
  # Three stay a compile error, with a sentence in front of the compiler's
  # output; the first two are the program's doing:
  #   :cpu_time  the compiler worked longer than the CPU limit: a program
  #              too heavy to compile, in any language. The box may report
  #              it as its wall-clock limit instead (isolate lets a
  #              program run some extra CPU time past its limit before
  #              killing it, and the wall clock, about twice the CPU
  #              limit, can pass first: a busy g++ did, 2026-12-24), so a
  #              wall-clock end counts as this one whenever the CPU time
  #              used had reached the limit.
  #   :memory    the compiler ran out of the memory a compile may use.
  #   :time      the wall-clock limit passed and the CPU time used is not
  #              known. Without cgroups isolate counts only the CPU time
  #              of the program it started, and a compiler driver (g++,
  #              gcc, fpc) leaves the work to child processes: a g++ busy
  #              for 21 s showed 0.005 s. Most likely the program is too
  #              heavy; it may be a busy host. Tried twice, then a compile
  #              error that says both.
  # Two are the judge host's doing and become a grader error
  # (Compiler::HostFault), so that the student is not told their program is
  # wrong and staff see it:
  #   :wall_clock     the wall-clock limit passed with less CPU time
  #                   used than the CPU limit, in a box whose CPU time
  #                   is counted for all its processes (cgroups): the
  #                   compiler was waiting more than half of the time (a
  #                   busy host). Tried twice before it is given up.
  #   :process_limit  the compiler could not start a process or a thread:
  #                   the number in LanguageProfile#compile_process_limit,
  #                   or the host's own, is too small for this host.
  #
  # :process_limit and :memory are read from the compiler's words, and a
  # program can make a compiler print any words (an `#error` line), so a
  # student can turn their own compile error into a grader error that tells
  # them to submit again. It gains them nothing: the submission still counts
  # and scores 0.
  module CompileFault
    HOST = %i[wall_clock process_limit].freeze
    # worth one more try: the cause may have been the host at that moment
    RETRIED = %i[wall_clock time].freeze

    # g++/gcc ("cannot execute 'as': vfork: Resource temporarily
    # unavailable"), go ("fork/exec ...: resource temporarily unavailable",
    # "runtime: failed to create new OS thread"),
    # ghc ("failed to create OS thread"), the JVM ("Could not create the Java
    # Virtual Machine", "pthread_create failed", "unable to create native
    # thread"), rustc ("failed to spawn"), a shell ("Cannot fork").
    PROCESS = Regexp.union(/resource temporarily unavailable/i, /failed to create (?:new )?OS thread/i,
                           /could not create the java virtual machine/i, /pthread_create failed/i,
                           /unable to create (?:a )?(?:new )?native thread/i, /failed to spawn/i, /cannot fork/i)
    MEMORY = /virtual memory exhausted|cannot allocate memory|out of memory|OutOfMemoryError|std::bad_alloc|memory allocation of \d+ bytes failed/i

    # meta: isolate's meta file as a Hash; output: everything the compiler
    # printed; cpu_limit: the CPU seconds a compile of the language may use;
    # cpu_known: whether meta's CPU time covers every process of the box
    # (a box with cgroups).
    def self.of(meta, output, cpu_limit:, cpu_known:)
      meta ||= {}
      text = output.to_s
      if meta['status'].to_s == 'TO'
        return :cpu_time unless meta['message'].to_s.match?(/wall/i)
        return :time unless cpu_known

        return meta['time'].to_f < cpu_limit ? :wall_clock : :cpu_time
      end
      return :process_limit if text.match?(PROCESS)
      return :memory if meta['cg-oom-killed'].to_i == 1 || text.match?(MEMORY)

      nil
    end

    def self.host?(fault) = HOST.include?(fault)
    def self.retried?(fault) = RETRIED.include?(fault)
  end
end
