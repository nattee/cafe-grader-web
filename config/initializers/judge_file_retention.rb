# Dataset and testcase files are not purged when their attachment is destroyed
# (the models say `dependent: false`); the blob goes 24 hours later, if no
# attachment points at it then. The constants are autoloaded, so they are named
# only inside the callback.
ActiveSupport.on_load(:active_storage_attachment) do
  after_destroy_commit do
    if JudgePool::FileRetention::SNAPSHOT_ATTACHMENTS[record_type]&.include?(name)
      JudgeFilePurgeJob.set(wait: JudgePool::FileRetention::HOLD).perform_later(blob_id)
    end
  end
end
