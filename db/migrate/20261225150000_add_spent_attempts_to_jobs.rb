# `attempts` counts the claims of a job and never goes down (it is the attempt
# number of the envelope and of every timeline event); `spent_attempts` counts
# the attempts that count against JudgePool::MAX_ATTEMPTS.
class AddSpentAttemptsToJobs < ActiveRecord::Migration[8.0]
  def change
    add_column :jobs, :spent_attempts, :integer, default: 0, null: false
  end
end
