require 'test_helper'

# CafeJudge::SandboxDetect works out the host-dependent isolate options that
# `bin/rails engine:detect` writes to worker.yml. The JDK layouts are built in
# a temp dir: <root>/jdk/bin/javac plus conf/ and lib/ entries, with <root>/etc
# standing in for the host's /etc.
class SandboxDetectTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir('sandbox_detect')).realpath
    @jdk = @root + 'jdk'
    (@jdk + 'bin').mkpath
    (@jdk + 'conf/security').mkpath
    (@jdk + 'lib').mkpath
    FileUtils.touch(@jdk + 'bin/javac')
  end

  teardown { FileUtils.rm_rf(@root) }

  # the temp JDK itself counts as visible, the way /usr/lib/jvm is
  def detect(javac: (@jdk + 'bin/javac').to_s)
    CafeJudge::SandboxDetect.new(compilers: { javac: javac }, visible: [@jdk.to_s])
  end

  def outside(relative)
    file = @root + relative
    file.dirname.mkpath
    FileUtils.touch(file)
    file
  end

  test 'a JDK whose conf files are real files needs no option' do
    FileUtils.touch(@jdk + 'conf/security/java.security')
    assert_equal [], detect.java_mounts
    assert_equal({}, detect.options)
  end

  test 'conf files symlinked outside the sandbox give one mount for the outside directory' do
    etc = @root + 'etc/java-21-openjdk'
    File.symlink(outside('etc/java-21-openjdk/security/java.security'), @jdk + 'conf/security/java.security')
    File.symlink(outside('etc/java-21-openjdk/net.properties'), @jdk + 'conf/net.properties')
    File.symlink(outside('etc/java-21-openjdk/jvm-amd64.cfg'), @jdk + 'lib/jvm.cfg')

    # the mount is the first two path components of the target; in the temp
    # tree that is the temp root's parent pair, on a real host /etc/java-21-openjdk
    expected = "/#{etc.to_s.split('/').reject(&:empty?).first(2).join('/')}"
    assert_equal [expected], detect.java_mounts
    assert_equal({ 'java' => "-d #{expected}" }, detect.options)
  end

  test 'on a real-looking layout the mount is /etc/java-<N>-openjdk' do
    # mount_for only does path arithmetic on the resolved target, so a fake
    # Pathname is enough to pin the /etc case without touching /etc
    link = Struct.new(:realpath).new(Pathname.new('/etc/java-21-openjdk/security/java.security'))
    assert_equal '/etc/java-21-openjdk', CafeJudge::SandboxDetect.new(compilers: {}).send(:mount_for, link)
  end

  test 'symlinks that stay inside what the sandbox sees are ignored' do
    FileUtils.touch(@jdk + 'lib/real.cfg')
    File.symlink(@jdk + 'lib/real.cfg', @jdk + 'lib/alias.cfg')
    visible = Struct.new(:realpath).new(Pathname.new('/etc/alternatives/java'))
    assert_equal [], detect.java_mounts
    assert_nil CafeJudge::SandboxDetect.new(compilers: {}).send(:mount_for, visible)
  end

  test 'a dangling symlink is ignored' do
    File.symlink(@root + 'etc/gone/java.security', @jdk + 'conf/security/java.security')
    assert_equal [], detect.java_mounts
  end

  test 'javac reached through a chain of symlinks resolves to the real JDK' do
    File.symlink(outside('etc/java-21-openjdk/security/java.security'), @jdk + 'conf/security/java.security')
    (@root + 'alternatives').mkpath
    File.symlink(@jdk + 'bin/javac', @root + 'alternatives/javac')
    File.symlink(@root + 'alternatives/javac', @root + 'javac')
    assert_equal 1, detect(javac: (@root + 'javac').to_s).java_mounts.size
  end

  test 'no javac configured, or a path that is not there, needs no option' do
    assert_equal({}, detect(javac: '').options)
    assert_equal({}, detect(javac: nil).options)
    assert_equal({}, detect(javac: (@root + 'nope/javac').to_s).options)
  end

  # --- problems: is what the graders use still right for this host? ---

  def detect_needing(dir)
    d = detect
    d.define_singleton_method(:options) { { 'java' => "-d #{dir}" } }
    d
  end

  test 'no problem when the effective options carry the detected mount' do
    dir = @root.to_s
    d = detect_needing(dir)
    assert_equal [], d.problems(effective: ->(_) { "-p -d /etc/alternatives -d #{dir}" }, host: { java: "-d #{dir}" }, compiler: {})
  end

  test 'a detected mount that no option provides is reported' do
    d = detect_needing('/etc/java-21-openjdk')
    found = d.problems(effective: ->(_) { '-p -d /etc/alternatives' }, host: {}, compiler: {})
    assert_equal 1, found.size
    assert_match(%r{java: the sandbox does not mount /etc/java-21-openjdk}, found.first)
    assert_match(/engine:detect WRITE=1/, found.first)
  end

  test 'a worker.yml mount that is not on this host is reported (the state a JDK upgrade leaves)' do
    gone = (@root + 'java-17-openjdk').to_s
    found = detect.problems(effective: ->(_) { '' }, host: { java: "-d #{gone}" }, compiler: {})
    assert_equal 1, found.size
    assert_match(/java: worker.yml mounts #{Regexp.escape(gone)}, which does not exist/, found.first)
  end

  test 'mount rules are read in every form isolate accepts; tmp and in-box rules have no host directory' do
    d = detect
    assert_equal %w[/a /out /out2 /etc/x],
                 d.send(:mount_sources, '-p -d /a -d /in=/out:rw --dir=/in2=/out2 --dir /etc/x:maybe -d /gocache:tmp --open-files=9')
  end

  # --- Pascal: the unit directory fpc cannot find without /etc/fpc.cfg ---

  # <root>/fpc/3.2.2/ppcx64 + units/x86_64-linux/rtl/system.ppu, the compiler
  # reached through <root>/bin/ppcx64, and a config file outside the sandbox
  def fpc_tree(config_visible: false, with_units: true)
    home = @root + 'fpc/3.2.2'
    (home + 'units/x86_64-linux/rtl').mkpath
    FileUtils.touch(home + 'units/x86_64-linux/rtl/system.ppu') if with_units
    FileUtils.touch(home + 'ppcx64')
    (@root + 'bin').mkpath
    FileUtils.touch(@root + 'bin/fpc')
    File.symlink(home + 'ppcx64', @root + 'bin/ppcx64')
    real_cfg = outside('etc/fpc-3.2.2.cfg')
    File.symlink(real_cfg, @root + 'fpc.cfg')
    answers = { '-PB' => (@root + 'bin/ppcx64').to_s, '-iTP' => 'x86_64', '-iTO' => 'linux' }
    CafeJudge::SandboxDetect.new(compilers: { pas: (@root + 'bin/fpc').to_s },
                      visible: config_visible ? [@root.to_s] : [(@root + 'fpc').to_s],
                      fpc_config: (@root + 'fpc.cfg').to_s, fpc_query: ->(switch) { answers.fetch(switch) },
                      which: ->(_) { }) # no other compiler installed, whatever this machine has
  end

  test 'fpc whose config file is outside the sandbox gets its unit directory as an -Fu flag' do
    d = fpc_tree
    units = (@root + 'fpc/3.2.2/units/x86_64-linux').to_s
    assert_equal units, d.pascal_unit_path
    assert_equal({ 'pas' => "-Fu#{units}/*" }, d.compiler_options)
    assert_equal({ 'compiler_options' => { 'pas' => "-Fu#{units}/*" } }, d.all)
  end

  test 'fpc whose config file the sandbox can see needs no flag' do
    assert_equal({}, fpc_tree(config_visible: true).compiler_options)
  end

  test 'no flag is invented when the units are not where the compiler binary says' do
    assert_equal({}, fpc_tree(with_units: false).compiler_options)
  end

  test 'no fpc configured, or no config file on the host, needs no flag' do
    assert_equal({}, CafeJudge::SandboxDetect.new(compilers: {}).compiler_options)
    d = CafeJudge::SandboxDetect.new(compilers: { pas: (@jdk + 'bin/javac').to_s }, fpc_config: (@root + 'nope.cfg').to_s,
                          fpc_query: ->(_) { flunk 'fpc must not be asked when there is no config file' })
    assert_equal({}, d.compiler_options)
  end

  test 'a detected compiler flag that worker.yml does not carry is reported' do
    d = fpc_tree
    found = d.problems(effective: ->(_) { '' }, host: {}, compiler: {})
    assert_equal 1, found.size
    assert_match(/pas: the compiler is not given -Fu.*engine:detect WRITE=1/, found.first)
    assert_equal [], d.problems(effective: ->(_) { '' }, host: {}, compiler: { pas: d.compiler_options['pas'] })
  end

  test 'a compiler_options unit directory that is not on this host is reported (after an fpc upgrade)' do
    found = detect.problems(effective: ->(_) { '' }, host: {}, compiler: { pas: '-Fu/usr/lib/fpc/9.9.9/units/x86_64-linux/*' })
    assert_equal 1, found.size
    assert_match(%r{pas: worker.yml compiler_options names /usr/lib/fpc/9.9.9/units/x86_64-linux, which does not exist}, found.first)
  end

  # --- a compiler path worker.yml lacks ---

  test 'an installed compiler with no line in worker.yml gets its path' do
    d = CafeJudge::SandboxDetect.new(compilers: { cpp: '/usr/bin/g++' }, which: ->(program) { "/usr/bin/#{program}" })
    assert_equal({ 'php' => '/usr/bin/php' }, d.compiler_paths)
    assert_equal({ 'php' => '/usr/bin/php' }, d.all['compiler'])
  end

  test 'a path worker.yml already has is kept as it is, wherever the program is installed' do
    d = CafeJudge::SandboxDetect.new(compilers: { php: '/opt/php/bin/php' }, which: ->(_) { '/usr/bin/php' })
    assert_equal({ 'php' => '/opt/php/bin/php' }, d.compiler_paths)
  end

  test 'a compiler that is not installed is left out' do
    d = CafeJudge::SandboxDetect.new(compilers: {}, which: ->(_) { nil })
    assert_equal({}, d.compiler_paths)
    assert_nil d.all['compiler']
  end

  test 'the default lookup finds a program on PATH' do
    assert_equal '/bin/sh', CafeJudge::SandboxDetect.new(compilers: {}).instance_variable_get(:@which).call('sh').sub(%r{\A/usr}, '')
  end

  test 'find_on_path takes the first executable on the given path' do
    assert_nil CafeJudge::SandboxDetect.find_on_path('sh', @root.to_s)
    assert_equal '/bin/sh', CafeJudge::SandboxDetect.find_on_path('sh', "#{@root}:/bin:/usr/bin")
  end

  # --- the checker and initializer boxes: interpreters outside the box ---

  def interpreter(relative)
    file = outside(relative)
    File.chmod(0o755, file)
    file.to_s
  end

  test 'a Ruby outside what the box sees: its installation directory, for the checker and the initializer boxes' do
    ruby = interpreter('opt/ruby/bin/ruby')
    d = CafeJudge::SandboxDetect.new(compilers: { ruby: ruby }, which: ->(_) { })
    mount = "-d #{@root}/opt/ruby"
    assert_equal ["#{@root}/opt/ruby"], d.interpreter_mounts
    assert_equal({ 'checker' => mount, 'initializer' => mount }, d.options)
    assert_equal({ 'checker' => mount, 'initializer' => mount }, d.all['isolate_options'])
    assert_equal [], d.refused
  end

  test 'a virtualenv Python (a link into /usr) mounts the virtualenv, not what the link resolves to' do
    venv = @root + 'venv/grader/bin'
    venv.mkpath
    File.symlink(File.realpath('/bin/sh'), venv + 'python3')
    d = CafeJudge::SandboxDetect.new(compilers: { python: (venv + 'python3').to_s }, which: ->(_) { })
    assert_equal ["#{@root}/venv/grader"], d.interpreter_mounts
  end

  test 'an interpreter the box already sees, or none configured, needs no mount' do
    ruby = interpreter('rubies/bin/ruby')
    assert_equal({}, CafeJudge::SandboxDetect.new(compilers: { ruby: ruby }, visible: [@root.to_s]).options)
    assert_equal({}, CafeJudge::SandboxDetect.new(compilers: { ruby: '', python: (@root + 'nope/python3').to_s }).options)
    assert_equal [], CafeJudge::SandboxDetect.new(compilers: { python: '/usr/bin/python3' }).interpreter_mounts
  end

  test 'Ruby and Python in two places give both mounts, sorted, once each' do
    d = CafeJudge::SandboxDetect.new(compilers: { ruby: interpreter('opt/ruby/bin/ruby'), python: interpreter('opt/py/bin/python3') })
    assert_equal "-d #{@root}/opt/py -d #{@root}/opt/ruby", d.options['checker']
  end

  test 'a mount that is or holds the judge directory, the Rails root or a home directory is refused, with a line saying so' do
    loose = interpreter('srv/grader/bin/ruby')
    judge = @root + 'srv/grader/cafe_grader/judge'
    judge.mkpath
    d = CafeJudge::SandboxDetect.new(compilers: { ruby: loose }, judge_dir: judge, homes: [])
    assert_equal [], d.interpreter_mounts
    assert_equal({}, d.options)
    assert_equal ["checker, initializer: cannot propose a mount for #{loose}: #{@root}/srv/grader is or holds the judge directory; " \
                  'install the interpreter under a system path or mount it by hand'], d.refused
    assert_match(/is or holds the application root;/,
                 CafeJudge::SandboxDetect.new(compilers: { ruby: loose }, rails_root: @root + 'srv/grader/app', homes: []).refused.first)
    home = @root + 'home/grader'
    assert_match(/is or holds a home directory;/,
                 CafeJudge::SandboxDetect.new(compilers: { ruby: interpreter('home/grader/bin/ruby') }, homes: [home]).refused.first)
    assert_match(/is or holds a home directory;/,
                 CafeJudge::SandboxDetect.new(compilers: { ruby: interpreter('home/bin/ruby') }, homes: [home]).refused.first,
                 'a directory above a home directory too')
    rvm = interpreter('home/grader/.rvm/rubies/ruby-3.4.4/bin/ruby')
    assert_equal ["#{home}/.rvm/rubies/ruby-3.4.4"],
                 CafeJudge::SandboxDetect.new(compilers: { ruby: rvm }, homes: [home], judge_dir: home + 'judge').interpreter_mounts,
                 'the Ruby installation itself, which is inside the home directory but holds none of them'
  end

  test 'the comparison is on real paths: a judge directory reached through a link still counts' do
    real_judge = @root + 'data/judge'
    real_judge.mkpath
    (@root + 'opt').mkpath
    File.symlink(real_judge, @root + 'opt/judge')
    d = CafeJudge::SandboxDetect.new(compilers: { python: interpreter('data/bin/python3') }, judge_dir: @root + 'opt/judge', homes: [])
    assert_equal [], d.interpreter_mounts
    assert_match(/is or holds the judge directory/, d.refused.first)
  end

  test 'the default home directories: /home, /root, every /home/*, and the passwd homes of this user and the judge directory owner' do
    homes = CafeJudge::SandboxDetect.home_dirs(@root)
    assert_equal %w[/home /root], homes.first(2)
    assert_empty Dir.glob('/home/*').select { |dir| File.directory?(dir) } - homes
    assert_includes homes, Etc.getpwuid(Process.uid).dir
    assert_equal homes.uniq, homes
  end

  test 'a home directory outside /home, from the user database, is refused too' do
    ruby = interpreter('srv/grader/bin/ruby')
    Etc.stub(:getpwuid, Struct.new(:dir).new((@root + 'srv/grader').to_s)) do
      d = CafeJudge::SandboxDetect.new(compilers: { ruby: ruby })
      assert_equal [], d.interpreter_mounts
      assert_match(/is or holds a home directory;/, d.refused.first)
    end
  end

  test "merged_line keeps a person's checker line and adds only the mounts it lacks" do
    d = CafeJudge::SandboxDetect.new(compilers: {})
    assert_equal '--env=GEM_PATH=/opt/gems -d /opt/ruby -d /venv/grader',
                 d.merged_line('--env=GEM_PATH=/opt/gems -d /opt/ruby', '-d /opt/ruby -d /venv/grader')
    assert_equal '--env=X=1', d.merged_line(' --env=X=1 ', nil), 'nothing detected: the line as it is'
    assert_equal '-d /opt/ruby', d.merged_line(nil, '-d /opt/ruby')
    assert_equal '', d.merged_line(nil, nil)
    assert_equal({ 'isolate_options' => %w[checker initializer] }, CafeJudge::SandboxDetect::SHARED)
  end

  test 'a checker or initializer box without the detected interpreter mount is reported' do
    d = CafeJudge::SandboxDetect.new(compilers: { ruby: interpreter('opt/ruby/bin/ruby') })
    found = d.problems(effective: ->(_) { '' }, host: {}, compiler: {})
    assert_equal %w[checker initializer].map { |box| "#{box}: the sandbox does not mount #{@root}/opt/ruby — run `bin/rails engine:detect WRITE=1`" },
                 found
    found = d.problems(effective: ->(box) { box == 'checker' ? "-d #{@root}/opt/ruby" : '' }, host: {}, compiler: {})
    assert_equal ["initializer: the sandbox does not mount #{@root}/opt/ruby — run `bin/rails engine:detect WRITE=1`"], found
    assert_equal [], d.problems(effective: ->(_) { "-d #{@root}/opt/ruby --env=X=1" }, host: {}, compiler: {})
  end

  test 'a host option that mounts something at /dev or /tmp, or the host /dev or /tmp elsewhere, is reported' do
    d = detect
    host = { haskell: '-d /tmp:rw', checker: '--env=X=1 --dir=/dev/shm=/dev/shm:rw', java: '-d /etc/java-21-openjdk',
             go: '-d /x=/tmp/cache', c: '--dir /dev' }
    found = d.private_area_problems(host)
    assert_equal ['haskell: worker.yml `isolate_options:` mounts /tmp:rw; the sandboxes keep their own /dev and /tmp — remove it',
                  'checker: worker.yml `isolate_options:` mounts /dev/shm=/dev/shm:rw; the sandboxes keep their own /dev and /tmp — remove it',
                  'go: worker.yml `isolate_options:` mounts /x=/tmp/cache; the sandboxes keep their own /dev and /tmp — remove it',
                  'c: worker.yml `isolate_options:` mounts /dev; the sandboxes keep their own /dev and /tmp — remove it'], found
    assert_equal [], d.private_area_problems(java: '-d /etc/java-21-openjdk', go: '-d /gocache:tmp', x: '-d /tmpfoo')
  end

  test 'a mount in a checker line that is gone is for the operator to remove: detect never removes it' do
    gone = (@root + 'opt/ruby-old').to_s
    found = detect.problems(effective: ->(_) { '' }, host: { checker: "--env=X=1 -d #{gone}", java: "-d #{gone}" }, compiler: {})
    assert_equal ["checker: worker.yml mounts #{gone}, which does not exist on this host — remove it from that line by hand " \
                  '(engine:detect never removes a mount from a `checker:` line)',
                  "java: worker.yml mounts #{gone}, which does not exist on this host — run `bin/rails engine:detect WRITE=1`"], found
  end
end
