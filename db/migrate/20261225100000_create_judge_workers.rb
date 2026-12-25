class CreateJudgeWorkers < ActiveRecord::Migration[8.0]
  def change
    create_table :judge_workers do |t|
      t.string :name, null: false
      t.string :token_digest
      t.string :previous_token_digest
      t.datetime :previous_valid_until
      t.integer :protocol_version
      t.string :agent_version
      t.json :capabilities
      t.integer :runners_total
      t.integer :runners_busy
      t.integer :disk_free_mb
      t.datetime :last_heartbeat
      t.boolean :paused, null: false, default: false
      t.string :pause_reason
      t.datetime :auto_paused_at
      t.string :auto_pause_reason
      t.integer :max_concurrency
      t.integer :max_runners_per_job
      t.string :allowed_kinds
      t.json :last_failure
      t.bigint :created_by_id
      t.datetime :revoked_at
      t.timestamps
    end
    add_index :judge_workers, :name, unique: true
  end
end
