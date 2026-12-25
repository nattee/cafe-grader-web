require 'test_helper'

class JudgeFilePurgeJobTest < ActiveJob::TestCase
  test 'purges a detached blob, leaves one that was attached again, ignores a missing id' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('x'), filename: 'x')
    ds = datasets(:ds_add); ds.data_files.attach(blob)
    JudgeFilePurgeJob.perform_now(blob.id); assert ActiveStorage::Blob.exists?(blob.id)
    ds.data_files.first.destroy
    JudgeFilePurgeJob.perform_now(blob.id); assert_not ActiveStorage::Blob.exists?(blob.id)
    assert_nothing_raised { JudgeFilePurgeJob.perform_now(blob.id) }
  end
end
