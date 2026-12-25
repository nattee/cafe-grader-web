# When each recurring task last FINISHED a run (spec 7.5, ruling 12). Solid
# Queue's own record says a run was scheduled, not that a worker ran it.
#
# The table may not exist yet (a host running this code before its web host has
# migrated) and the recurring command also wraps an older task, so recording is
# best effort: it never changes what the wrapped block does or returns.
class JudgeTaskRun < ApplicationRecord
  # Not memoised when false: a host that migrates later must start recording.
  def self.table_present?
    return true if @table_present
    @table_present = connection.data_source_exists?(table_name)
  rescue StandardError => e
    Rails.logger.warn("[JudgeTaskRun] table lookup failed: #{e.class}")
    false
  end

  # Runs the block and returns its value. A raising block records nothing and
  # the error propagates. Afterwards the row for `name` gets the time and, when
  # the value is a Hash, the value.
  def self.record(name)
    value = yield
    store(name.to_s, value)
    value
  end

  # Time of the last recorded run, or nil (also when the table is missing).
  def self.last_run(name)
    return nil unless table_present?
    where(name: name.to_s).pick(:last_run_at)
  rescue StandardError
    nil
  end

  # One INSERT ... ON DUPLICATE KEY UPDATE on the unique name index: two processes recording the same name
  # at once cannot collide.
  def self.store(name, value)
    return unless table_present?
    upsert({ name: name, last_run_at: Time.current, last_result: value.is_a?(Hash) ? value : nil })
  rescue StandardError => e
    Rails.logger.warn("[JudgeTaskRun] could not record #{name}: #{e.class}: #{e.message.to_s.truncate(200)}")
  end
  private_class_method :store
end
