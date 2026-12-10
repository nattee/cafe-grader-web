require 'test_helper'

class JudgeLoggerTest < ActiveSupport::TestCase
  test 'rotation: 20 files of 1024 MB unless worker.yml says otherwise' do
    assert_equal [20, 1024], JudgeLogger.rotation(nil)
    assert_equal [5, 1024], JudgeLogger.rotation(files: 5)
    assert_equal [3, 10], JudgeLogger.rotation('files' => 3, 'megabytes' => 10)
  end

  test 'rotation refuses a number that is not a positive whole number' do
    [{ files: 0 }, { megabytes: '100' }, { megabytes: 1.5 }].each do |bad|
      assert_raises(ArgumentError) { JudgeLogger.rotation(bad) }
    end
  end

  test 'the log is rotated by size and the oldest file is deleted' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'judge.log')
      logger = JudgeLogger.build(path, files: 2, megabytes: 1)
      line = 'x' * 1000
      3500.times { logger.info(line) } # about 3.6 MB into 1 MB files
      logger.close
      assert_equal %w[judge.log judge.log.0], Dir.children(dir).sort
      assert_operator File.size(path), :<=, 1024 * 1024 + 2000
    end
  end
end
