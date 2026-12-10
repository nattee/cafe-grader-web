require 'open3'

module CafeJudge
  # Run argv (no shell) and give up after `timeout` seconds of wall clock.
  # The command gets its own process group, so on expiry the KILL reaches
  # whatever it forked too (a shell-script checker, psql under an
  # initializer). Open3.capture3 and system have no bound: a checker stuck in
  # a loop held its grader, and the job, forever. Returns
  # [out, err, status, timed_out]; timed_out is also true when the command
  # exited but something it forked kept the output pipes open past the bound.
  #
  # max_bytes: nil, or how much of each stream is kept; the rest is read and
  # dropped (so the command never blocks on a full pipe). A UTF-8 character
  # cut in two at the limit is dropped; every other byte is kept as read.
  module BoundedRun
    CHUNK = 65_536

    def self.call(cmd, timeout:, max_bytes: nil)
      Open3.popen3(*cmd, pgroup: true) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        readers = [stdout, stderr].map { |io| Thread.new { max_bytes ? read_capped(io, max_bytes) : io.read } }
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

    # The first max bytes of io, in the encoding io.read would give.
    def self.read_capped(io, max)
      kept = String.new(encoding: Encoding::BINARY)
      while (chunk = io.read(CHUNK))
        kept << chunk.byteslice(0, max - kept.bytesize) if kept.bytesize < max
      end
      kept.force_encoding(io.external_encoding || Encoding.default_external)
      kept.bytesize == max ? without_cut_character(kept) : kept
    end

    # text without the last character when the limit cut it: a UTF-8 lead
    # byte near the end with fewer continuation bytes after it than it needs.
    def self.without_cut_character(text)
      return text unless text.encoding == Encoding::UTF_8

      size = text.bytesize
      lead = size - 1
      lead -= 1 while lead >= 0 && size - lead < 4 && (text.getbyte(lead) & 0xC0) == 0x80
      return text if lead.negative?

      byte = text.getbyte(lead)
      needs = case byte
      when 0xC2..0xDF then 2
      when 0xE0..0xEF then 3
      when 0xF0..0xF4 then 4
      else 1 # ASCII, or a byte that starts no character: nothing was cut
      end
      size - lead < needs ? text.byteslice(0, lead) : text
    end
  end
end
