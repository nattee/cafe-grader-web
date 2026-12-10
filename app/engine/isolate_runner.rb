require 'open3'

# Thin adapter over CafeJudge::Isolate (lib/cafe_judge/isolate.rb), which holds
# the mechanics and the notes on how a run is bounded in time.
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
  EXTRA_TIME = CafeJudge::Isolate::EXTRA_TIME

  def self.wall_limit_for(time_limit)
    CafeJudge::Isolate.wall_limit_for(time_limit)
  end

  def self.kill_point_for(time_limit, extra_time = EXTRA_TIME)
    CafeJudge::Isolate.kill_point_for(time_limit, extra_time)
  end

  def setup_isolate(box_id, cg = false)
    @isolate_cmd = LegacyHost.config.isolate_path
    @box_id = box_id
    @isolate = new_isolate
    @isolate.setup(cg)
  end

  # Run isolate; the arguments are documented on CafeJudge::Isolate#run.
  # extra_time is how far past time_limit the CPU time may go before the kill.
  def run_isolate(prog, input: {}, output: {}, time_limit: 1, wall_limit: IsolateRunner.wall_limit_for(time_limit),
                  extra_time: EXTRA_TIME, mem_limit: 1024,
                  isolate_args: [], meta: MetaFilename, cg: false, uid: false)
    isolate_box.run(prog, input: input, output: output, time_limit: time_limit,
                          cpu_kill: IsolateRunner.kill_point_for(time_limit, extra_time),
                          wall_limit: wall_limit, mem_limit: mem_limit,
                          isolate_args: isolate_args, meta: meta, cg: cg, uid: uid)
  end

  def cleanup_isolate(cg = false)
    isolate_box.cleanup(cg)
  end

  # load the filename and parse it
  # return a hash
  def parse_meta(filename)
    CafeJudge::Isolate.parse_meta(filename)
  end

  private

  def new_isolate
    CafeJudge::Isolate.new(path: @isolate_cmd, box_id: @box_id, log: method(:judge_log))
  end

  # the box set up by setup_isolate, or one built from @isolate_cmd / @box_id
  # when a caller sets those directly; rebuilt when either has changed since
  def isolate_box
    @isolate = new_isolate unless @isolate && @isolate.path == @isolate_cmd && @isolate.box_id == @box_id
    @isolate
  end
end
