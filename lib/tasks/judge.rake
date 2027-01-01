namespace :judge do
  desc 'Store the SHA-256 of every dataset and testcase file that has none yet (safe to run twice)'
  task backfill_digests: :environment do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    blobs = ActiveStorage::Blob.where(id: ActiveStorage::Attachment
                                            .where(JudgePool::FileRetention::SNAPSHOT_ATTACHMENTS.map { |type, names|
                                              ActiveStorage::Attachment.arel_table[:record_type].eq(type)
                                                .and(ActiveStorage::Attachment.arel_table[:name].in(names))
                                            }.reduce(:or))
                                            .select(:blob_id))
                               .where.not(id: BlobDigest.select(:blob_id))
    done = bytes = missing = failed = 0
    blobs.find_each do |blob|
      BlobDigest.sha256_for(blob)
      done += 1
      bytes += blob.byte_size
    rescue ActiveStorage::FileNotFoundError
      missing += 1
    rescue StandardError => e
      # one unreadable file (permissions, an I/O error, a lost connection on
      # its row) is counted and the run goes on; a second run retries it
      failed += 1
      warn "blob #{blob.id}: #{e.class}: #{e.message.to_s.truncate(200)}"
    end
    seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    puts "blobs digested: #{done}, bytes read: #{bytes}, seconds: #{seconds.round(1)}, " \
         "blobs with no file: #{missing}, blobs that failed: #{failed}"
  end
end
