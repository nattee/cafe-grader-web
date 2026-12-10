# The judge's log, log/judge.log, written by every grader process of the
# host. It rotates by size: when the file reaches MEGABYTES it becomes
# judge.log.0 (the older ones move up one number) and the oldest beyond
# FILES is deleted, so the log never takes more than about
# FILES x MEGABYTES of disk. Ruby's Logger does the rotation under a file
# lock, so several processes writing one file rotate it once.
#
# Both numbers can be set per host in config/worker.yml:
#
#   judge_log:
#     files: 20
#     megabytes: 1024
class JudgeLogger
  DEFAULT_FILES = 20
  DEFAULT_MEGABYTES = 1024

  @@logger_filename = Rails.root.join 'log', 'judge.log'

  def self.logger
    @@logger ||= build(@@logger_filename)
    if @@logger_filename.exist? == false
      @@logger = build(@@logger_filename)
    end
    return @@logger
  end

  def self.build(path, config = Rails.configuration.worker[:judge_log])
    files, megabytes = rotation(config)
    Logger.new(path, files, megabytes * 1024 * 1024)
  end

  # [number of files kept, megabytes per file]
  def self.rotation(config)
    config = (config || {}).to_h.transform_keys(&:to_s)
    files = config.fetch('files', DEFAULT_FILES)
    megabytes = config.fetch('megabytes', DEFAULT_MEGABYTES)
    [['files', files], ['megabytes', megabytes]].each do |name, n|
      next if n.is_a?(Integer) && n >= 1
      raise ArgumentError, "worker.yml judge_log #{name} is not a positive whole number: #{n.inspect}"
    end
    [files, megabytes]
  end
end
