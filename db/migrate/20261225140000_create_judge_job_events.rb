class CreateJudgeJobEvents < ActiveRecord::Migration[8.0]
  def change
    create_table :judge_job_events, charset: 'utf8mb4', collation: 'utf8mb4_0900_ai_ci' do |t|
      t.bigint :job_id, null: false
      t.integer :attempt, null: false, default: 0
      t.bigint :judge_worker_id
      t.integer :seq
      t.string :event_type, null: false
      t.datetime :at, precision: 6, null: false
      t.json :payload
    end
    # NULL seq (events the server writes itself) never collides: the index
    # makes an agent's (attempt, seq) unique per job.
    add_index :judge_job_events, %i[job_id attempt seq], unique: true, name: 'index_judge_job_events_on_job_attempt_seq'
    add_index :judge_job_events, %i[job_id id], name: 'index_judge_job_events_on_job_id_and_id'
  end
end
