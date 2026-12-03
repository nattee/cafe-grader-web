require 'tmpdir'
require 'fileutils'
require_relative 'checker_box_on_host'

# A stand-in for CafeJudge::Isolate in tests of the dataset initializer's
# box (CafeJudge::InitializerRun): CheckerBoxOnHost, with two differences
# the initializer needs. A path under a /cj/ mount is mapped back to the host
# directory wherever it appears in an argument, since the first argument is
# JSON naming files; and a `--dir=/cj/<x>:tmp` option is a fresh temporary
# directory for the one run, removed afterwards, as isolate's is. The /etc
# mount is not mapped: the program runs on the host and sees the host's.
# What the box hides from the program only the real sandbox can show
# (`bin/rails engine:langcheck`, row initializer:ruby).
class InitializerBoxOnHost < CheckerBoxOnHost
  def self.execute(prog, input:, output:, wall_limit:, meta: nil, max_output: nil, isolate_args: [], **)
    Dir.mktmpdir('initializer-box-') do |tmp|
      own = isolate_args.join(' ').scan(%r{--dir=(/cj/\S+):tmp}).flatten.to_h { |inside| [inside, File.join(tmp, inside.tr('/', '_'))] }
      own.each_value { |dir| FileUtils.mkdir_p(dir) }
      mounts = input.merge(output).to_h { |inside, dir| [inside.to_s, dir.to_s] }.select { |inside, _| inside.start_with?('/cj/') }
      ordered = mounts.merge(own).sort_by { |inside, _| -inside.size }
      argv = prog.shellsplit.map do |arg|
        ordered.reduce(arg) { |text, (inside, dir)| text.gsub(%r{#{Regexp.escape(inside)}(?=/|"|\z)}) { dir } }
      end
      super(argv.shelljoin, input: {}, output: {}, wall_limit: wall_limit, meta: meta, max_output: max_output)
    end
  end
end
