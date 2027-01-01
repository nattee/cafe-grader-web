# SHA-256 of an Active Storage blob's content. A stored job description names
# dataset and testcase files by this value and the files endpoint serves them by it.
class BlobDigest < ApplicationRecord
  belongs_to :blob, class_name: 'ActiveStorage::Blob'

  SHA256_FORMAT = /\A[0-9a-f]{64}\z/

  # A row here makes the blob fetchable by any authenticated judge worker
  # (`/judge/v1/files/:sha256`): call this only for dataset and testcase files
  # and a submission's source.
  def self.sha256_for(blob)
    existing = find_by(blob_id: blob.id)
    return existing.sha256 if existing

    sha = Digest::SHA256.new
    blob.download { |chunk| sha.update(chunk) }
    create_or_find_by!(blob_id: blob.id) { |d| d.sha256 = sha.hexdigest; d.byte_size = blob.byte_size }.sha256
  end

  def self.blob_for(sha256)
    return nil unless sha256.is_a?(String) && SHA256_FORMAT.match?(sha256)

    ActiveStorage::Blob.joins('INNER JOIN blob_digests ON blob_digests.blob_id = active_storage_blobs.id')
                       .where(blob_digests: { sha256: sha256 }).order(:id).first
  end
end
