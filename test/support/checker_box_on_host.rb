require 'open3'
require 'shellwords'
require 'bigdecimal'

# A stand-in for CafeJudge::Isolate in tests of the checker box
# (CafeJudge::Checker#check_in_box). It runs the program ON THE HOST, with
# every in-box path of its argv mapped back to the host directory mounted
# there, so a real checker script runs; its stdout and stderr come back as
# isolate's would under -s (cut at max_output), and it writes the meta
# isolate would (exitcode, RE, SG, and TO once the box's wall limit passes).
# Records every call. It shows what the checker is given and how its result is read; what
# the box hides from the checker only the real sandbox can show
# (`bin/rails engine:langcheck`).
#
# The tests' own fakes of the run box hand the checker's runs (a program
# under /cj/) to CheckerBoxOnHost.execute.
class CheckerBoxOnHost
  Run = Struct.new(:prog, :input, :output, :time_limit, :cpu_kill, :wall_limit, :mem_limit, :isolate_args, :meta, :cg,
                   :bound, :max_output, keyword_init: true)

  # The real bound, taken before any test stubs CafeJudge::BoundedRun.call.
  BOUNDED_RUN = CafeJudge::BoundedRun.method(:call)

  attr_reader :runs, :calls

  # meta: a meta Hash to answer with instead of running anything (TO, XX).
  def initialize(meta: nil)
    @canned = meta
    @runs = []
    @calls = []
  end

  def setup(cg = false) = @calls << [:setup, cg]
  def cleanup(cg = false) = @calls << [:cleanup, cg]

  def run(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024, isolate_args: [],
          meta: nil, cg: false, uid: false, bound: nil, max_output: nil)
    @calls << [:run, prog]
    @runs << Run.new(prog: prog, input: input, output: output, time_limit: time_limit, cpu_kill: cpu_kill,
                     wall_limit: wall_limit, mem_limit: mem_limit, isolate_args: isolate_args, meta: meta, cg: cg,
                     bound: bound, max_output: max_output)
    return ['', '', nil, @canned, false] if @canned # under -s isolate prints no status line

    self.class.execute(prog, input: input, output: output, wall_limit: wall_limit, meta: meta, max_output: max_output,
                             isolate_args: isolate_args)
  end

  # What CafeJudge::Isolate#run with a bound returns for prog in the checker box.
  def self.execute(prog, input:, output:, wall_limit:, meta: nil, max_output: nil, **)
    mounts = input.merge(output).map { |inside, dir| [inside.to_s, dir.to_s] }.sort_by { |inside, _| -inside.size }
    on_host = lambda do |path|
      inside, dir = mounts.find { |i, _| path == i || path.start_with?("#{i}/") }
      inside ? dir + path.delete_prefix(inside) : path
    end

    out, err, status, timed_out = BOUNDED_RUN.call(prog.shellsplit.map(&on_host), timeout: wall_limit, max_bytes: max_output)
    meta_hash = { 'time' => BigDecimal('0.001'), 'time-wall' => BigDecimal('0.002') }.merge(
      if timed_out
        { 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)' }
      elsif status.exitstatus.nil?
        { 'exitsig' => BigDecimal(status.termsig), 'status' => 'SG', 'message' => "Caught fatal signal #{status.termsig}" }
      elsif status.exitstatus.zero?
        { 'exitcode' => 0 }
      else
        { 'exitcode' => status.exitstatus, 'status' => 'RE', 'message' => "Exited with error status #{status.exitstatus}" }
      end
    )
    File.write(meta, meta_hash.map { |k, v| "#{k}:#{v}\n" }.join) if meta
    [out, err, nil, meta_hash, false]
  end
end
