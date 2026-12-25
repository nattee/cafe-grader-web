# A dataset or testcase file that is replaced or deleted stays in storage for
# HOLD, so a stored job description that names it by SHA-256 can still be served
# (see config/initializers/judge_file_retention.rb and JudgeFilePurgeJob).
module JudgePool
  module FileRetention
    HOLD = 24.hours

    SNAPSHOT_ATTACHMENTS = {
      'Dataset' => %w[checker managers initializers data_files],
      'Testcase' => %w[inp_file ans_file]
    }.freeze
  end
end
