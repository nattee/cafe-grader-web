# Judge worker pool, phase 1: the columns a `grade` job (one whole submission,
# claimed over HTTP by a remote worker) needs. Add-only, so MySQL 8 does each
# instantly. JSON columns carry no default (MySQL refuses a literal one): they
# are nullable and the code reads nil as empty.
class AddJudgePoolColumns < ActiveRecord::Migration[8.0]
  def change
    add_column :jobs, :judge_worker_id, :bigint
    add_column :jobs, :lease_token, :string
    add_column :jobs, :lease_expires_at, :datetime
    add_column :jobs, :deadline_at, :datetime
    add_column :jobs, :attempts, :integer, default: 0, null: false
    add_column :jobs, :shadow, :boolean, default: false, null: false
    add_column :jobs, :envelope, :json
    add_column :jobs, :requires, :json
    add_column :jobs, :dataset_id, :bigint
    add_column :jobs, :excluded_worker_ids, :json
    add_column :jobs, :resnapshot_of_id, :bigint
    add_index :jobs, [:status, :job_type, :priority, :id], order: {priority: :desc}, name: 'index_jobs_on_claim_order'
    add_index :jobs, [:status, :lease_expires_at]
    add_index :jobs, [:status, :deadline_at]

    add_column :submissions, :current_job_id, :bigint

    add_column :datasets, :judge_quarantined_at, :datetime
    add_column :datasets, :judge_quarantine_reason, :string
  end
end
