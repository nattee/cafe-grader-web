require 'pathname'

module CafeJudge
  # Where things are INSIDE the sandbox. These are mount points that isolate
  # sees; the directories behind them on the judge host are the Workspace.
  module BoxPaths
    BIN = Pathname.new('/mybin')
    SOURCE = Pathname.new('/source')
    SOURCE_MANAGER = Pathname.new('/source_manager')
    INPUT = Pathname.new('/input')
    OUTPUT = Pathname.new('/output')
    DATA = Pathname.new('/data')
    INPUT_FILE = INPUT + 'input.txt'
    STDOUT_FILE = OUTPUT + 'stdout.txt'
  end
end
