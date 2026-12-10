module CafeJudge
  # Removes or inspects directory entries that a sandbox could have written,
  # without ever following a link, even when names change while it works.
  # Each directory is held open (O_NOFOLLOW, checked with fstat) and its
  # entries are reached as /proc/self/fd/<that descriptor>/<name>, so every
  # name is looked up in the directory that was opened: the effect of
  # openat/unlinkat, which Ruby does not offer. Linux only.
  #
  # Errors on single entries (gone already, changed meanwhile, not ours to
  # remove) leave that entry in place and the walk goes on.
  module SecureRemove
    OPEN_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    # Everything inside the directory at path (the directory stays).
    def self.contents(path)
      each_entry(path) { |entry, stat| remove_one(entry, stat) }
    end

    # The entry path (a file, a link, a directory and all under it). Its
    # parent directory is resolved as given and must be one the box cannot
    # change.
    def self.entry(path)
      parent, name = File.split(path.to_s)
      with_directory(parent) do |dir|
        entry = in_dir(dir, name)
        stat = File.lstat(entry)
        walk(entry) { |e, s| remove_one(e, s) } if stat.directory?
        remove_one(entry, stat)
      end
    rescue SystemCallError
      nil
    end

    # Calls block(entry, lstat) for every entry under the directory at path,
    # depth first, a directory after its contents; entry is valid only
    # inside the block.
    def self.each_entry(path, &block)
      walk(path.to_s, &block)
    end

    def self.walk(path, &block)
      with_directory(path) do |dir|
        Dir.children(in_dir(dir)).each do |name|
          entry = in_dir(dir, name)
          stat = File.lstat(entry)
          walk(entry, &block) if stat.directory?
          block.call(entry, stat)
        rescue SystemCallError
          next
        end
      end
    end

    # Yields the directory at path, opened without following a link; nothing
    # when path is not a directory (any more).
    def self.with_directory(path)
      File.open(path, OPEN_FLAGS) { |dir| yield dir if dir.stat.directory? }
    rescue SystemCallError
      nil
    end

    def self.in_dir(dir, name = nil) = ["/proc/self/fd/#{dir.fileno}", name].compact.join('/')

    def self.remove_one(entry, stat)
      stat.directory? ? Dir.rmdir(entry) : File.unlink(entry)
    end
  end
end
