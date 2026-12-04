require 'open3'

module IsolateRunner
  MetaFilename = 'meta.json'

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
  # backstop that only a program which waits instead of computing can reach
  # (a computing program always reaches the CPU limit first).
  #
  # isolate does not kill at the CPU limit itself but EXTRA_TIME later, so
  # that the stored time shows a run went over ("1.2 s" on a 1 s limit). The
  # verdict does not depend on it: a run that ends by itself at 1.1 s of CPU
  # on a 1 s limit is timed out all the same.
  #
  # The wall-clock formula is the one CMS uses (cms/grading/steps/
  # evaluation.py). Up to 4.8.0 both the kill point and the wall clock
  # were limit + 0.5 s, which timed out a run that was under its CPU limit
  # whenever the host was busy.
  EXTRA_TIME = 0.2

  def self.wall_limit_for(time_limit)
    2 * time_limit + 1
  end

  # What goes to `isolate --extra-time`. isolate (2.1, measured 2026-11-27)
  # counts it from zero, not from the limit — it kills once CPU time is past
  # BOTH --time and --extra-time — although its manual reads as if it were
  # added. `-t 1 -x 0.2` kills at 1.0 s; `-t 1 -x 1.2` kills at 1.2 s.
  def self.kill_point_for(time_limit, extra_time = EXTRA_TIME)
    time_limit + extra_time
  end

  def setup_isolate(box_id, cg = false)
    @isolate_cmd = Rails.configuration.worker.isolate_path
    @box_id = box_id

    cmd = "#{@isolate_cmd} --init #{'--cg' if cg} -b #{@box_id}"
    judge_log "ISOLATE setup command: #{cmd}", Logger::DEBUG
    Open3.capture3(cmd)
  end

  # Run isolate,
  # time_limit, wall_limit, extra_time are in second, fractional is allowed;
  # extra_time is how far past time_limit the CPU time may go before the kill
  # mem_limit is in MB
  # time_limit is in sec
  # uid is only available when the command is ran as root
  def run_isolate(prog, input: {}, output: {}, time_limit: 1, wall_limit: IsolateRunner.wall_limit_for(time_limit),
                  extra_time: EXTRA_TIME, mem_limit: 1024,
                  isolate_args: [], meta: MetaFilename, cg: false, uid: false)
    # mount directory for input /output
    dir_args = []
    output.each { |k, v| dir_args << ['-d', "#{k}=#{v}:rw"] } # these are mounted read/write
    input.each { |k, v| dir_args << ['-d', "#{k}=#{v}"] }     # these are mounted readonly

    limit_arg = "-t #{time_limit} -x #{IsolateRunner.kill_point_for(time_limit, extra_time)} -w #{wall_limit} #{cg ? '--cg-mem' : '-m'} #{mem_limit * 1024}"
    all_arg  = "#{limit_arg} #{dir_args.join ' '} #{isolate_args.join ' '}"

    # set uid that runs the isolate so that the file created by the isolate is owned by the current user
    # this is only possible when isolate is run as root
    all_arg += " --as-uid=${UID}" if uid == true

    cmd = "#{@isolate_cmd} #{'--cg' if cg} --run -b #{@box_id} #{"--meta=#{meta}" if meta} #{all_arg} -- #{prog}"
    judge_log("ISOLATE run command: #{Rainbow(cmd).color(JudgeBase::COLOR_ISOLATE_CMD)}", Logger::DEBUG)
    out, err, status = Open3.capture3(cmd)
    judge_log("ISOLATE run completed: status #{status}, stdout size = #{out.length}", Logger::DEBUG)

    return out, err, status, parse_meta(meta)
  end

  def cleanup_isolate(cg = false)
    cmd = "#{@isolate_cmd} --cleanup -b #{@box_id} #{'--cg' if cg}"
    judge_log "ISOLATE cleanup command: #{cmd}", Logger::DEBUG
    system(cmd)
  end

  # load the filename and parse it
  # return a hash
  def parse_meta(filename)
    result = Hash.new
    return result unless filename
    File.open(filename, 'r').each do |line|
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
    return result
  end
end
