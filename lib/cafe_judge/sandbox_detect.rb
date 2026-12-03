require 'pathname'
require 'etc'

# Works out the options that depend on this HOST rather than on the language
# — extra isolate options (worker.yml `isolate_options:`) and extra compiler
# flags (`compiler_options:`) — so they can be written to worker.yml instead
# of being guessed while grading. Entry point: `bin/rails engine:detect`
# (lib/tasks/engine.rake). The grader never calls this — it only reads
# worker.yml (JudgeBase#isolate_options_by_lang) — so what a box uses is
# always a plain line in that file.
#
# Java (isolate option). Debian/Ubuntu's OpenJDK replaces the files under
# <jdk>/conf (and a few under <jdk>/lib) with symlinks into
# /etc/java-<N>-openjdk; the sandbox sees /usr but not /etc, so javac dies at
# start with "InternalError: Error loading java.security file" (every Java
# submission on cp-grader from 2025-08 to 2026-11). The directory name changes
# with the JDK major version; a JDK unpacked from a tarball has real files and
# needs nothing.
#
# Pascal (compiler flag). fpc learns where its units are from /etc/fpc.cfg,
# which on Debian/Ubuntu is a link chain ending at /etc/fpc-<version>.cfg. A
# single file cannot be mounted (isolate binds directories only), so without
# it fpc stops with "Can't find unit system used by Program". The unit
# directory is passed as an -Fu flag instead; it depends on the fpc version,
# the CPU and the distribution's library layout.
#
# Uploaded checkers (isolate options of the pseudo-language `checker`). They
# run in a box of their own, and a script among them names its interpreter
# as `#!/usr/bin/env ruby` or `python3`, found through the grader's PATH. An
# interpreter installed outside what the box sees (a Ruby under /opt, a
# Python virtualenv) is mounted there: its installation directory, the
# parent of its bin/. Never a directory that is or holds a home directory,
# the Rails root or the judge directory: those are reported (refused)
# instead. The line is the operator's too (an extra mount, an environment
# variable): detection only adds a mount it lacks, never removes or rewrites
# one (SHARED). Dataset initializers get the same line once they run in a
# box of their own (`initializer`, added to UPLOADED_BOXES then).
module CafeJudge
  class SandboxDetect
    # What a sandbox sees without any host option: isolate's default rules plus
    # the `-d /etc/alternatives` the built-in Java options already carry.
    VISIBLE = %w[/usr /bin /lib /lib64 /etc/alternatives].freeze

    # worker.yml section => the languages engine:detect owns a line for in it.
    # A line for any other language is a person's and is never touched.
    OWNED = { 'isolate_options' => %w[java], 'compiler_options' => %w[pas], 'compiler' => %w[php] }.freeze

    # The boxes that run uploaded programs, and the `compiler:` keys of the
    # interpreters an uploaded script may ask for.
    UPLOADED_BOXES = %w[checker].freeze
    INTERPRETER_KEYS = %i[ruby python].freeze

    # worker.yml section => lines detection adds its mounts to, which a person
    # may also write: an existing line keeps everything it has (merged_line).
    SHARED = { 'isolate_options' => UPLOADED_BOXES }.freeze

    # Home directories, which no proposed mount may be or hold: /home, /root,
    # every /home/*, and from the user database the home of the user running
    # this and of the grader's user (the owner of the judge directory),
    # wherever they are.
    def self.home_dirs(judge_dir = nil)
      users = [Process.uid]
      users << File.stat(judge_dir.to_s).uid if judge_dir && File.exist?(judge_dir.to_s)
      from_passwd = users.uniq.filter_map do |uid|
        Etc.getpwuid(uid)&.dir
      rescue ArgumentError
        nil
      end
      (['/home', '/root'] + Dir.glob('/home/*').select { |dir| File.directory?(dir) } + from_passwd).uniq
    end

    # The first executable called program on path (a PATH-style list), or nil.
    def self.find_on_path(program, path = ENV.fetch('PATH', ''))
      path.split(':').map { |dir| File.join(dir, program) }.find { |f| File.file?(f) && File.executable?(f) }
    end

    # `compiler:` key => the program it names. A key listed here is added to
    # worker.yml when the file has no line for it and the program is installed;
    # a line that is already there is never changed. PHP is the case: no
    # worker.yml written before 2026-11 has `php:`, so every PHP submission was
    # a compilation error with an empty message.
    COMPILER_PROGRAMS = { 'php' => 'php' }.freeze

    FPC_CONFIG = '/etc/fpc.cfg'

    # fpc_query runs the configured fpc with one info switch (-iV, -iTP, -iTO,
    # -PB) and returns its output; tests pass a lambda.
    # judge_dir (worker.yml's judge_path), rails_root, homes: an interpreter
    # mount that is or holds one of them (the judge directory holds every
    # testcase's answer, the Rails root the grader's configuration) is never
    # proposed; see #refused. homes defaults to SandboxDetect.home_dirs.
    def initialize(compilers:, visible: VISIBLE,
                   fpc_config: FPC_CONFIG, fpc_query: nil, which: nil, judge_dir: nil, rails_root: nil, homes: nil)
      @compilers = compilers.to_h.transform_keys(&:to_sym)
      @which = which || ->(program) { self.class.find_on_path(program) }
      @visible = visible
      @fpc_config = fpc_config
      @fpc_query = fpc_query || ->(switch) { IO.popen([@compilers[:pas].to_s, switch], err: File::NULL, &:read).to_s.strip }
      @protected = (homes || self.class.home_dirs(judge_dir)).map { |dir| ['a home directory', real(dir)] }
      @protected << ['the application root', real(rails_root)] if rails_root
      @protected << ['the judge directory', real(judge_dir)] if judge_dir
    end

    # { section => { language => option string } } — everything engine:detect
    # would write; a section or language that needs nothing is absent.
    def all
      { 'isolate_options' => options, 'compiler_options' => compiler_options, 'compiler' => compiler_paths }.reject { |_, langs| langs.empty? }
    end

    # { language name => option string }, only for languages that need one;
    # the two boxes of uploaded programs count as languages here.
    def options
      found = {}
      java = java_mounts
      found['java'] = java.map { |dir| "-d #{dir}" }.join(' ') unless java.empty?
      interpreters = interpreter_mounts
      UPLOADED_BOXES.each { |box| found[box] = interpreters.map { |dir| "-d #{dir}" }.join(' ') } unless interpreters.empty?
      found
    end

    # Installation directories of the configured Ruby and Python
    # (`compiler: ruby:` / `python:`) that the sandbox does not see, as the
    # path is written and as it resolves: /opt/ruby for /opt/ruby/bin/ruby,
    # /venv/grader for a virtualenv's bin/python3 (a link to /usr/bin).
    # Without those #refused names.
    def interpreter_mounts
      interpreter_roots.reject { |_, _, why| why }.map { |_, dir, _| dir }.uniq.sort
    end

    # One line per interpreter whose installation directory would have to
    # be mounted but may not be.
    def refused
      interpreter_roots.select { |_, _, why| why }.map do |path, dir, why|
        "#{UPLOADED_BOXES.join(', ')}: cannot propose a mount for #{path}: #{dir} is or holds #{why}; " \
          'install the interpreter under a system path or mount it by hand'
      end.uniq
    end

    # The line worker.yml should have for a SHARED key: the current line,
    # with every mount of `wanted` it does not have appended. The current
    # line as it is when nothing is missing (also when nothing is wanted).
    def merged_line(current, wanted)
      current = current.to_s.strip
      missing = mount_sources(wanted) - mount_sources(current)
      ([current] + missing.map { |dir| "-d #{dir}" }).reject(&:empty?).join(' ')
    end

    # Directories outside the sandbox that the JDK behind the configured javac
    # reaches through symlinks in <jdk>/conf/** and <jdk>/lib/*.
    def java_mounts
      javac = @compilers[:javac].to_s
      return [] if javac.empty? || !File.exist?(javac)

      home = Pathname.new(File.realpath(javac)).parent.parent
      links = Pathname.glob(home + 'conf/**/*') + Pathname.glob(home + 'lib/*')
      links.select(&:symlink?).filter_map { |link| mount_for(link) }.uniq.sort
    end

    # { compiler key => path } for the keys of COMPILER_PROGRAMS: the path
    # worker.yml already has, else where the program is installed. A key with
    # neither is absent (the language stays "not configured").
    def compiler_paths
      COMPILER_PROGRAMS.each_with_object({}) do |(key, program), paths|
        path = @compilers[key.to_sym].to_s.strip
        path = @which.call(program).to_s if path.empty?
        paths[key] = path unless path.empty?
      end
    end

    # { language name => compiler flags }, only for languages that need some.
    def compiler_options
      units = pascal_unit_path
      units ? { 'pas' => "-Fu#{units}/*" } : {}
    end

    # The directory of fpc's compiled units (it holds rtl/system.ppu), when fpc
    # cannot find it by itself inside the sandbox: its config file exists on the
    # host but resolves to somewhere the sandbox does not see. nil when fpc is
    # not configured, the config is visible anyway, or the units are not where
    # the compiler binary says (then engine:langcheck shows the real error).
    def pascal_unit_path
      fpc = @compilers[:pas].to_s
      return nil if fpc.empty? || !File.exist?(fpc)
      return nil unless File.exist?(@fpc_config)
      return nil if visible?(File.realpath(@fpc_config))

      binary = @fpc_query.call('-PB') # e.g. /usr/bin/ppcx64, a link into the fpc tree
      return nil if binary.empty? || !File.exist?(binary)
      units = Pathname.new(File.realpath(binary)).parent + 'units' + "#{@fpc_query.call('-iTP')}-#{@fpc_query.call('-iTO')}"
      (units + 'rtl' + 'system.ppu').exist? ? units.to_s : nil
    end

    # Human-readable problems with the options this host has in effect:
    #   - a mount detection says is needed but no option provides;
    #   - a mount worker.yml asks for that is not on this host (isolate refuses
    #     to start a sandbox with a missing directory — the state a JDK upgrade
    #     leaves an old `-d /etc/java-<N>-openjdk` line in).
    # `effective` maps a language name to the full option string a grader uses.
    # `compiler` is worker.yml's compiler_options.
    def problems(effective:, host:, compiler:)
      compiler = compiler.to_h.transform_keys(&:to_s)
      found = []
      compiler_options.each do |lang, wanted|
        next if compiler[lang].to_s.split.include?(wanted)
        found << "#{lang}: the compiler is not given #{wanted} — run `bin/rails engine:detect WRITE=1`"
      end
      compiler.each do |lang, opts|
        gone = opts.to_s.scan(/-Fu(\S+)/).flatten.map { |dir| dir.sub(%r{/\*\z}, '') }.reject { |dir| File.exist?(dir) }
        next if gone.empty?
        found << "#{lang}: worker.yml compiler_options names #{gone.join(', ')}, which does not exist on this host — run `bin/rails engine:detect WRITE=1`"
      end
      options.each do |lang, wanted|
        have = mount_sources(effective.call(lang))
        missing = mount_sources(wanted) - have
        next if missing.empty?
        found << "#{lang}: the sandbox does not mount #{missing.join(', ')} — run `bin/rails engine:detect WRITE=1`"
      end
      host.each do |lang, opts|
        gone = mount_sources(opts.to_s).reject { |dir| File.exist?(dir) }
        next if gone.empty?
        fix = if OWNED['isolate_options'].include?(lang.to_s)
          'run `bin/rails engine:detect WRITE=1`'
        else
          "remove it from that line by hand (engine:detect never removes a mount from a `#{lang}:` line)"
        end
        found << "#{lang}: worker.yml mounts #{gone.join(', ')}, which does not exist on this host — #{fix}"
      end
      found
    end

    # The boxes have a /dev and a /tmp of their own; a host option that
    # mounts something there (or mounts the host's /dev or /tmp elsewhere)
    # undoes that. One line per such option.
    def private_area_problems(host)
      host.to_h.flat_map do |lang, opts|
        mount_rules(opts.to_s).select { |rule| private_area?(rule) }.map do |rule|
          "#{lang}: worker.yml `isolate_options:` mounts #{rule}; the sandboxes keep their own /dev and /tmp — remove it"
        end
      end
    end

    private

    # The top of the outside tree a symlink leads to: /etc/java-21-openjdk for
    # /etc/java-21-openjdk/security/java.security. nil when the target is
    # already visible in the sandbox, or is dangling.
    def mount_for(link)
      target = link.realpath.to_s
      return nil if visible?(target)
      parts = target.split('/').reject(&:empty?)
      parts.size > 2 ? "/#{parts.first(2).join('/')}" : nil
    rescue Errno::ENOENT
      nil
    end

    def visible?(path)
      @visible.any? { |dir| path == dir || path.start_with?("#{dir}/") }
    end

    # [interpreter path, directory to mount, nil or why it may not be] for
    # each configured interpreter the box does not see.
    def interpreter_roots
      INTERPRETER_KEYS.flat_map do |key|
        path = @compilers[key].to_s.strip
        next [] if path.empty? || !File.exist?(path)

        [File.expand_path(path), File.realpath(path)].filter_map do |p|
          dir = interpreter_root(p)
          dir && [path, dir, forbidden(dir)]
        end
      end
    end

    # <root> for <root>/bin/<interpreter>, else the interpreter's own
    # directory; nil when the box sees the path already.
    def interpreter_root(path)
      return nil if visible?(path)

      dir = File.dirname(path)
      File.basename(dir) == 'bin' ? File.dirname(dir) : dir
    end

    # What a mount of dir would expose that it must not, or nil; real paths
    # on both sides.
    def forbidden(dir)
      dir = real(dir)
      return 'the whole file system' if dir == '/'

      @protected.find { |_, p| p == dir || p.start_with?("#{dir}/") }&.first
    end

    def real(dir)
      File.exist?(dir.to_s) ? File.realpath(dir.to_s) : File.expand_path(dir.to_s)
    end

    # Every `-d` / `--dir` rule of an option string, as written after the flag.
    def mount_rules(option_string)
      option_string.to_s.scan(/(?:-d\s+|--dir[=\s])(\S+)/).flatten
    end

    def private_area?(rule)
      path, = rule.split(':')
      path.to_s.split('=', 2).any? { |dir| %w[/dev /tmp].any? { |area| dir == area || dir.start_with?("#{area}/") } }
    end

    # Host-side directories of every `-d` / `--dir` rule in an option string:
    # `-d /a`, `-d /in=/out`, `--dir=/in=/out:rw`. Rules without a host
    # directory (`:tmp`, a bare `/in=`) are skipped.
    def mount_sources(option_string)
      rules = option_string.to_s.scan(/(?:-d\s+|--dir[=\s])(\S+)/).flatten
      rules.filter_map do |rule|
        path, *flags = rule.split(':')
        next if flags.include?('tmp')
        inside, outside = path.split('=', 2)
        dir = outside.nil? ? inside : outside
        dir.to_s.start_with?('/') ? dir : nil
      end
    end
  end
end
