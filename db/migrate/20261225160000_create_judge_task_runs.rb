class CreateJudgeTaskRuns < ActiveRecord::Migration[8.0]
  def change
    create_table :judge_task_runs, charset: 'utf8mb4', collation: 'utf8mb4_0900_ai_ci' do |t|
      t.string :name, null: false
      t.datetime :last_run_at, precision: 6, null: false
      t.json :last_result
    end
    add_index :judge_task_runs, :name, unique: true
  end
end
