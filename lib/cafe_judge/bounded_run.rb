require 'open3'

module CafeJudge
  # Run argv (no shell) and give up after `timeout` seconds of wall clock.
  # The command gets its own process group, so on expiry the KILL reaches
  # whatever it forked too (a shell-script checker, psql under an
  # initializer). Open3.capture3 and system have no bound: a checker stuck in
  # a loop held its grader, and the job, forever. Returns
  # [out, err, status, timed_out]; timed_out is also true when the command
  # exited but something it forked kept the output pipes open past the bound.
  module BoundedRun
    def self.call(cmd, timeout:)
      Open3.popen3(*cmd, pgroup: true) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        readers = [stdout, stderr].map { |io| Thread.new { io.read } }
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        left = -> { [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max }
        finished = wait_thr.join(left.call) && readers.all? { |t| t.join(left.call) }
        unless finished
          begin
            Process.kill('KILL', -wait_thr.pid)
          rescue Errno::ESRCH
            # the group is already gone
          end
          wait_thr.join
          # a process that left the group (setsid) can still hold a pipe open
          readers.each { |t| t.join(1) }
        end
        out, err = readers.map do |t|
          next t.value unless t.alive?
          t.kill
          ''
        end
        [out, err, wait_thr.value, !finished]
      end
    end
  end
end
