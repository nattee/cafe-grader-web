# Shadow grading (spec 7.1): the result the pool gave to a submission the
# legacy path graded for real, kept apart from the submission and compared with
# the live result. Database default collation (the schema collation test reads
# the dumped schema).
class CreateShadowGradings < ActiveRecord::Migration[8.0]
  def change
    create_table :shadow_gradings do |t|
      # no foreign key on purpose: rows are deleted by ShadowGrading.cleanup! and
      # submissions are never destroyed in bulk (no destroy path in the app)
      t.bigint :submission_id, null: false
      t.bigint :job_id, null: false          # the shadow job
      t.bigint :live_job_id, null: false     # the legacy generation it shadows
      t.bigint :judge_worker_id
      t.decimal :points, precision: 16, scale: 6
      t.text :grader_comment
      t.boolean :compile_ok
      t.json :evaluations                    # {"<testcase id>": {result, score, time, memory}}
      t.string :status, null: false, default: 'pending' # pending | graded | failed | superseded
      t.string :diff_verdict                 # same | benign | timing | mismatch | structural
      t.json :failure
      t.timestamps
    end
    add_index :shadow_gradings, :job_id, unique: true
    add_index :shadow_gradings, [:submission_id, :status]
    add_index :shadow_gradings, :created_at
  end
end
