module CafeJudge
  # What the engine knows about each language, in one frozen table: the name
  # of the program a compile leaves in the box, whether the box needs cgroups,
  # the language's own isolate options, the number of processes its run box
  # may hold, the compile CPU limit, whether the run redirects stdin, the `compiler:` keys of worker.yml the compiler class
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
    # isolate's own default: the program and nothing else.
    DEFAULT_PROCESS_LIMIT = 1
    DEFAULT_COMPILE_PROCESS_LIMIT = 64

    # The values of one language. `compiler_class_name` is a constant of
    # CafeJudge::Compiler, nil for a language with no compiler class.
    Entry = Data.define(:exec_filename, :need_cg, :isolate_options, :process_limit, :compile_process_limit,
                        :compile_time_limit,
                        :input_redirect, :compiler_keys, :compiler_class_name)

    def self.entry(compiler_class_name, keys, exec_filename: DEFAULT_EXEC_FILENAME, need_cg: false, isolate_options: '',
                   process_limit: DEFAULT_PROCESS_LIMIT, compile_process_limit: DEFAULT_COMPILE_PROCESS_LIMIT,
                   compile_time_limit: DEFAULT_COMPILE_TIME_LIMIT, input_redirect: true)
      Entry.new(exec_filename: exec_filename, need_cg: need_cg, isolate_options: isolate_options.freeze,
                process_limit: process_limit, compile_process_limit: compile_process_limit,
                compile_time_limit: compile_time_limit, input_redirect: input_redirect,
                compiler_keys: keys.freeze, compiler_class_name: compiler_class_name)
    end
    private_class_method :entry

    # Options of the sandbox of a language, for both its compile and its run;
    # whatever a host adds in worker.yml `isolate_options:` comes after them
    # (#isolate_options_with).
    #
    # process_limit: how many processes and threads the run box of a language
    # may hold at once (isolate --processes; the compile box has its own
    # number, compile_process_limit). 1 unless the language's runtime starts threads of its own. Measured
    # on a 32-core machine with the langcheck program (2026-12-06): Java needs
    # 20, Go 5 or 6, Haskell 2 (its timer thread), the others 1. The Java
    # runtime and Go start more threads the more cores the host has and the
    # harder the program works its memory, and a JVM that cannot start one
    # prints a warning into the program's output, so those get 256; a
    # language whose programs may start a helper process or a few threads
    # gets 64. A host with far more cores gives its own number in worker.yml
    # `process_limits:` (HostConfig#process_limit_for).
    #
    # compile_process_limit: the same for the compile box. A compiler is a
    # driver that starts other programs, and some start a worker per core, so
    # no language gets 1. The smallest number under which the langcheck
    # program still compiled, on a 32-core machine (2026-12-24): Go 86, Java
    # 20, Haskell 9, Rust 5, C, C++ and Pascal 3, Python, Ruby and PHP 1.
    # Every language gets 64 but the two whose need grows with the host's
    # cores: Java 256 and Go 512. A host with far more cores gives its own
    # number in worker.yml `compile_process_limits:`
    # (HostConfig#compile_process_limit_for).
    TABLE = {
      'cpp' => entry('Cpp', %i[cpp], exec_filename: 'a.out'),
      'c' => entry('C', %i[c]),
      # The two *_NUM_THREADS: numpy's OpenBLAS starts one thread per core of
      # the host at import, and the CPU limit counts every thread — a bare
      # `import numpy` cost 1.3-1.7 s of CPU on a 20-core judge host against
      # 0.08 s with one thread (2026-11-20), so the verdict depended on the
      # host's core count.
      'python' => entry('Python', %i[python], exec_filename: 'cafe_code.py', need_cg: true,
                        process_limit: 64, isolate_options: '-d /venv -E HOME -d /etc/alternatives ' \
                                         '--env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1'),
      'ruby' => entry('Ruby', %i[ruby]),
      # for java and digital, the compilation creates a shell script (run.sh)
      # that runs the program
      'java' => entry('Java', %i[javac], exec_filename: 'run.sh', need_cg: true,
                      process_limit: 256, compile_process_limit: 256, isolate_options: '-d /etc/alternatives'),
      # Digital's run script reads /input/input.txt itself, so the run
      # redirects no stdin.
      'digital' => entry('Digital', %i[digital], exec_filename: 'run.sh', need_cg: true,
                         process_limit: 256, isolate_options: '-d /etc --dir=/tmp:tmp', input_redirect: false),
      # process_limit: the runtime of GHC 9.x starts a timer thread at program
      # start, and with isolate's default of one process every run died
      # with "Ticker: Failed to spawn thread" (signal 6) from the judge hosts'
      # move to Ubuntu 24.04 in 2025-07 until 2026-11.
      'haskell' => entry('Haskell', %i[haskell], process_limit: 64, isolate_options: '-d /var/lib/ghc --dir=/tmp:tmp'),
      'php' => entry('Php', %i[php], isolate_options: '-d /etc/alternatives'),
      'pas' => entry('Pascal', %i[pas], isolate_options: '-d /etc/alternatives'),
      'rust' => entry('Rust', %i[rust], process_limit: 64, isolate_options: '-d /etc/alternatives'),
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
                    process_limit: 256, compile_process_limit: 512, isolate_options: '-d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024'),
      # need_cg: the run is a Ruby script that starts psql and reads it with
      # threads. Without cgroups the memory limit is a limit on address
      # space (isolate -m), and under it Ruby now and then cannot start a
      # thread: 2 to 3 of every 100 runs of one testcase ended as a crash
      # (Ruby 3.4.13) or sat until the wall clock (Ruby 3.4.4), on a
      # 32-core machine, 2026-12-10. With the memory counted by the cgroup:
      # 0 of 300.
      'postgres' => entry('Postgres', %i[ruby], need_cg: true, process_limit: 64, isolate_options: '--share-net'),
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
    def process_limit = @entry.process_limit
    def compile_process_limit = @entry.compile_process_limit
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
