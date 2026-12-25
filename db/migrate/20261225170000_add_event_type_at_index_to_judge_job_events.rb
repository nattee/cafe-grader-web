# Drives the fault-escalation count (JudgePool::Quarantine) and the quarantine
# list: recent `failed` / `swept` events, then a join to jobs by primary key.
class AddEventTypeAtIndexToJudgeJobEvents < ActiveRecord::Migration[8.1]
  def change
    add_index :judge_job_events, %i[event_type at], name: 'index_judge_job_events_on_event_type_and_at'
  end
end
