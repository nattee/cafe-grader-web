require 'test_helper'
require 'tmpdir'

# CafeJudge::SecureRemove removes what a sandbox may have written without
# following a link, also when a name changes while it works.
class CafeJudgeSecureRemoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir('secure-remove-')).realpath
    @dir = @root + 'compile'
    @outside = @root + 'outside'
    [@dir, @outside].each(&:mkpath)
    File.write(@outside + 'keep.txt', "keep\n")
  end

  teardown { FileUtils.rm_rf(@root) }

  def plant_everything
    (@dir + 'sub/deeper').mkpath
    File.write(@dir + 'a.out', 'x')
    File.write(@dir + 'sub/deeper/f', 'y')
    File.symlink(@outside, @dir + 'sub/linked_dir')
    File.symlink(@outside + 'keep.txt', @dir + 'linked_file')
    File.mkfifo(@dir + 'fifo')
  end

  test 'contents empties a directory at any depth and leaves what links point to' do
    plant_everything
    CafeJudge::SecureRemove.contents(@dir)
    assert_equal [], Dir.children(@dir)
    assert @dir.directory?
    assert_equal ['keep.txt'], Dir.children(@outside)
  end

  test 'entry removes one name: a directory tree, a link or a fifo' do
    plant_everything
    CafeJudge::SecureRemove.entry(@dir + 'sub')
    CafeJudge::SecureRemove.entry(@dir + 'linked_file')
    CafeJudge::SecureRemove.entry(@dir + 'fifo')
    CafeJudge::SecureRemove.entry(@dir + 'missing')
    assert_equal ['a.out'], Dir.children(@dir)
    assert_equal ['keep.txt'], Dir.children(@outside)
  end

  test 'each_entry gives every entry with its own lstat, a directory after its contents' do
    plant_everything
    seen = []
    CafeJudge::SecureRemove.each_entry(@dir) { |entry, stat| seen << [File.basename(entry), stat.ftype] }
    assert_equal %w[a.out deeper f fifo linked_dir linked_file sub], seen.map(&:first).sort
    assert_operator seen.index(%w[f file]), :<, seen.index(%w[deeper directory])
    assert_equal %w[fifo link link], seen.reject { |_, t| %w[file directory].include?(t) }.map(&:last).sort
  end

  test 'a directory replaced by a link while the walk is at it is not followed' do
    (@dir + 'sub').mkpath
    File.write(@dir + 'sub/f', 'y')
    real_lstat = File.method(:lstat)
    swapped = false
    swap = lambda do |path|
      stat = real_lstat.call(path)
      if !swapped && path.to_s.end_with?('/sub') && stat.directory?
        swapped = true
        File.rename(@dir + 'sub', @root + 'moved')
        File.symlink(@outside, @dir + 'sub')
      end
      stat
    end
    File.stub(:lstat, swap) { CafeJudge::SecureRemove.contents(@dir) }
    assert swapped
    assert_equal ['keep.txt'], Dir.children(@outside), 'what the new link points to is untouched'
  end
end
