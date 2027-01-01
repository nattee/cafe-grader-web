# Removes a dataset or testcase file that was detached at least
# JudgePool::FileRetention::HOLD ago, unless it was attached again meanwhile.
class JudgeFilePurgeJob < ApplicationJob
  queue_as :default

  def perform(blob_id)
    blob = ActiveStorage::Blob.find_by(id: blob_id)
    return unless blob
    return if blob.attachments.exists?

    blob.purge
  end
end
