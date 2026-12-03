require 'open3'
require 'shellwords'
require 'logger'
require 'bigdecimal'
require 'bigdecimal/util'

module CafeJudge
  # A thin wrapper around the `isolate` sandbox binary for one box.
  #
  # How a run is bounded in time — the full story with worked examples is in
  # doc/Execution-Time-Limits.md. Two clocks run on every testcase:
  #
  # * CPU time: seconds the program spent computing, summed over all its
  #   threads. It stands still while the program sleeps, waits for input, or
  #   is not given a processor because the host is busy.
  # * Wall clock: real elapsed seconds, whatever the program was doing.
  #
  # A run is "timed out" when its CPU time passes the time limit, OR when the
  # wall clock passes 2 x limit + 1 s. The first is the rule; the second is a
  # backstop that only a program which waits instead of computing can reach.
  #
  # isolate does not kill at the CPU limit itself but EXTRA_TIME later, so
  # that the stored time shows a run went over ("1.2 s" on a 1 s limit). The
  # verdict does not depend on it. The wall-clock formula is the one CMS uses.
  #
  # `log` is nil or a callable ->(message, severity = Logger::INFO).
  #
  # Every command line goes through a shell, so every host path in it (the
  # isolate binary, the meta file, the outside half of each mount) is
  # shell-quoted: a directory name is one argument whatever it contains.
  # Quoting leaves an ordinary path as it is.
  class Isolate
    EXTRA_TIME = 0.2
    META_FILENAME = 'meta.json'

    # The /dev of every box that runs a program: the host's device nodes
    # only, and a /dev/shm of the box's own. Compile, run and checker boxes
    # put it right after `-E PATH`.
    PRIVATE_DEV = %w[--dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp].freeze

    def self.wall_limit_for(time_limit)
      2 * time_limit + 1
    end

    # What goes to `isolate --extra-time`. isolate (2.1, measured 2026-11-27)
    # counts it from zero, not from the limit — it kills once CPU time is past
    # BOTH --time and --extra-time. `-t 1 -x 0.2` kills at 1.0 s;
    # `-t 1 -x 1.2` kills at 1.2 s.
    def self.kill_point_for(time_limit, extra = EXTRA_TIME)
      time_limit + extra
    end

    # Reads an isolate meta file into a Hash: exitcode Integer, status and
    # message stripped strings, everything else (time, time-wall, max-rss, ...)
    # BigDecimal. Returns {} for a nil filename.
    def self.parse_meta(filename)
      result = {}
      return result unless filename
      File.foreach(filename) do |line|
        a, b = line.split(':')
        case a
        when 'exitcode'
          result[a] = b.to_i
        when 'status', 'message'
          result[a] = b.strip
        else
          result[a] = b.to_d
        end
      end
      result
    end

    attr_reader :path, :box_id

    def initialize(path:, box_id:, log: nil)
      @path = path
      @box_id = box_id
      @log = log
    end

    def setup(cg = false)
      cmd = "#{quoted_path} --init #{'--cg' if cg} -b #{@box_id}"
      log "ISOLATE setup command: #{cmd}"
      Open3.capture3(cmd)
    end

    # time_limit, cpu_kill and wall_limit are in seconds (fractions allowed);
    # cpu_kill is where isolate kills on CPU time (default: limit + EXTRA_TIME).
    # mem_limit is in MB. input mounts read-only and output read-write, each a
    # Hash{inside_path => outside_path}. uid: true runs as the current user
    # (only possible when isolate itself runs as root).
    # Returns [out, err, status, meta_hash].
    #
    # bound: seconds of wall clock after which isolate itself is killed
    # (BoundedRun), a backstop for a box whose own limits did not end the
    # run. With a bound the result has a fifth element, timed_out; when it is
    # true the meta is {}. A meta file isolate did not write (it could not
    # start) is {} too, instead of an exception. max_output (bytes, with a
    # bound only): how much of isolate's stdout and stderr is kept.
    def run(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024,
            isolate_args: [], meta: META_FILENAME, cg: false, uid: false, bound: nil, max_output: nil)
      cmd = command_for(prog, input: input, output: output, time_limit: time_limit, cpu_kill: cpu_kill,
                              wall_limit: wall_limit, mem_limit: mem_limit, isolate_args: isolate_args,
                              meta: meta, cg: cg, uid: uid)
      log "ISOLATE run command: #{cmd}"
      return bounded_run(cmd, meta, bound, max_output) if bound

      out, err, status = Open3.capture3(cmd)
      log "ISOLATE run completed: status #{status}, stdout size = #{out.length}"

      [out, err, status, self.class.parse_meta(meta)]
    end

    def cleanup(cg = false)
      cmd = "#{quoted_path} --cleanup -b #{@box_id} #{'--cg' if cg}"
      log "ISOLATE cleanup command: #{cmd}"
      system(cmd)
    end

    # The exact command line `run` executes (through a shell).
    def command_for(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024,
                    isolate_args: [], meta: META_FILENAME, cg: false, uid: false)
      cpu_kill ||= self.class.kill_point_for(time_limit)
      wall_limit ||= self.class.wall_limit_for(time_limit)

      dir_args = []
      output.each { |k, v| dir_args << ['-d', "#{k}=#{Shellwords.escape(v.to_s)}:rw"] } # mounted read/write
      input.each { |k, v| dir_args << ['-d', "#{k}=#{Shellwords.escape(v.to_s)}"] }     # mounted read-only

      limit_arg = "-t #{time_limit} -x #{cpu_kill} -w #{wall_limit} #{cg ? '--cg-mem' : '-m'} #{mem_limit * 1024}"
      all_arg = "#{limit_arg} #{dir_args.join ' '} #{isolate_args.join ' '}"
      all_arg += ' --as-uid=${UID}' if uid == true

      "#{quoted_path} #{'--cg' if cg} --run -b #{@box_id} #{"--meta=#{Shellwords.escape(meta.to_s)}" if meta} #{all_arg} -- #{prog}"
    end

    private

    def quoted_path = Shellwords.escape(@path.to_s)

    # The command line through a shell, as Open3.capture3(cmd) runs it.
    def bounded_run(cmd, meta, bound, max_output)
      out, err, status, timed_out = BoundedRun.call(['/bin/sh', '-c', cmd], timeout: bound, max_bytes: max_output)
      log "ISOLATE run completed: status #{status}#{", killed after #{bound} s" if timed_out}"
      meta_hash = timed_out || meta.nil? || !File.exist?(meta.to_s) ? {} : self.class.parse_meta(meta)
      [out, err, status, meta_hash, timed_out]
    end

    def log(message, severity = Logger::DEBUG)
      @log&.call(message, severity)
    end
  end
end
