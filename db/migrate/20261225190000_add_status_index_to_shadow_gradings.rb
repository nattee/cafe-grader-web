# Serves the sweep's catch-up (status = 'graded' AND diff_verdict IS NULL ... ORDER BY id)
# and the cleanup's pending-row settling, which neither (submission_id, status) nor
# (created_at) can.
class AddStatusIndexToShadowGradings < ActiveRecord::Migration[8.0]
  def change
    add_index :shadow_gradings, [:status, :diff_verdict]
  end
end
