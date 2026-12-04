module CafeJudge
  # What the engine knows about each language, in one frozen table: the name
  # of the program a compile leaves in the box, whether the box needs cgroups,
  # the language's own isolate options, the compile CPU limit, whether the run
  # redirects stdin, the `compiler:` keys of worker.yml the compiler class
  # reads, and the name of that class.
  #
  #   LanguageProfile.for('go').compile_time_limit  # => 30
  #   LanguageProfile.for('brainfuck').exec_filename # => 'submission' (the default profile)
  #
  # Only language-level values live here. What depends on the machine (the
  # compiler paths, the mounts a host adds) comes from HostConfig, and an
  # envelope carries the profile's values, never the host's.
  class LanguageProfile
    DEFAULT_EXEC_FILENAME = 'submission'
    DEFAULT_COMPILE_TIME_LIMIT = 10

    # The values of one language. `compiler_class_name` is a constant of
    # CafeJudge::Compiler, nil for a language with no compiler class.
    Entry = Data.define(:exec_filename, :need_cg, :isolate_options, :compile_time_limit,
                        :input_redirect, :compiler_keys, :compiler_class_name)

    def self.entry(compiler_class_name, keys, exec_filename: DEFAULT_EXEC_FILENAME, need_cg: false, isolate_options: '',
                   compile_time_limit: DEFAULT_COMPILE_TIME_LIMIT, input_redirect: true)
      Entry.new(exec_filename: exec_filename, need_cg: need_cg, isolate_options: isolate_options.freeze,
                compile_time_limit: compile_time_limit, input_redirect: input_redirect,
                compiler_keys: keys.freeze, compiler_class_name: compiler_class_name)
    end
    private_class_method :entry

    # Options of the sandbox of a language, for both its compile and its run;
    # whatever a host adds in worker.yml `isolate_options:` comes after them
    # (#isolate_options_with).
    TABLE = {
      'cpp' => entry('Cpp', %i[cpp], exec_filename: 'a.out'),
      'c' => entry('C', %i[c]),
      # The two *_NUM_THREADS: numpy's OpenBLAS starts one thread per core of
      # the host at import, and the CPU limit counts every thread — a bare
      # `import numpy` cost 1.3-1.7 s of CPU on a 20-core judge host against
      # 0.08 s with one thread (2026-11-20), so the verdict depended on the
      # host's core count.
      'python' => entry('Python', %i[python], exec_filename: 'cafe_code.py', need_cg: true,
                        isolate_options: '-p -d /venv -E HOME -d /etc/alternatives ' \
                                         '--env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1'),
      'ruby' => entry('Ruby', %i[ruby]),
      # for java and digital, the compilation creates a shell script (run.sh)
      # that runs the program
      'java' => entry('Java', %i[javac], exec_filename: 'run.sh', need_cg: true,
                      isolate_options: '-p -d /etc/alternatives'),
      # Digital's run script reads /input/input.txt itself, so the run
      # redirects no stdin.
      'digital' => entry('Digital', %i[digital], exec_filename: 'run.sh', need_cg: true,
                         isolate_options: '-p -d /etc --dir=/tmp:tmp', input_redirect: false),
      # -p: the runtime of GHC 9.x starts a timer thread at program start, and
      # isolate allows a single process/thread without it — every run died
      # with "Ticker: Failed to spawn thread" (signal 6) from the judge hosts'
      # move to Ubuntu 24.04 in 2025-07 until 2026-11.
      'haskell' => entry('Haskell', %i[haskell], isolate_options: '-p -d /var/lib/ghc --dir=/tmp:tmp'),
      'php' => entry('Php', %i[php], isolate_options: '-d /etc/alternatives'),
      'pas' => entry('Pascal', %i[pas], isolate_options: '-d /etc/alternatives'),
      'rust' => entry('Rust', %i[rust], isolate_options: '-p -d /etc/alternatives'),
      # --open-files: isolate caps the sandbox at 64 open files by default;
      # `go build` of anything importing fmt/os runs out ("pipe2: too many
      # open files", issue #40). Applies to the run phase too — harmless.
      #
      # compile_time_limit: CPU seconds a compile may use (isolate -t counts
      # every thread of every process). Go gets more: its build cache is a
      # fresh tmpfs per compile (GOCACHE=/gocache, see the options), so each
      # `go build` first compiles the standard library — 6.8 CPU seconds for a
      # five-line program on a 32-core dev machine with the judge host's Go
      # 1.22 (2 s of wall clock); on the judge host, under load, compiles
      # crossed the common 10 and came back as "Time limit exceeded" (4 of the
      # last 6 Go submissions on cp-grader, 2026-10).
      'go' => entry('Go', %i[go], need_cg: true, compile_time_limit: 30,
                    isolate_options: '-p -d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024'),
      'postgres' => entry('Postgres', %i[ruby], isolate_options: '-p --share-net'),
      # no program to compile: the Blank compiler class
      'archive' => entry('Blank', []),
      'text' => entry('Blank', [])
    }.freeze

    NO_COMPILER = entry(nil, []).freeze

    attr_reader :name

    # The profile of a language; an unknown name gets the default one (the
    # name is kept, and Compiler.for then reports it as unsupported).
    def self.for(name)
      new(name, TABLE.fetch(name, NO_COMPILER))
    end

    # The names of the languages in the table.
    def self.names = TABLE.keys

    def initialize(name, entry)
      @name = name
      @entry = entry
    end

    def exec_filename = @entry.exec_filename
    def need_cg = @entry.need_cg
    def isolate_options = @entry.isolate_options
    def compile_time_limit = @entry.compile_time_limit
    def input_redirect = @entry.input_redirect
    def compiler_keys = @entry.compiler_keys
    def compiler_class_name = @entry.compiler_class_name

    # The options a sandbox of this language gets on a host: the language's
    # own, then the host's (HostConfig#isolate_options_for), as one string.
    # Compiler#compile_isolate_args and Evaluator#run_isolate_args join the
    # same two parts by hand; the three must keep this order (language
    # options, then host options).
    def isolate_options_with(host)
      [isolate_options, host.isolate_options_for(name)].reject { |part| Text.blank_string?(part) }.join(' ')
    end
  end
end
