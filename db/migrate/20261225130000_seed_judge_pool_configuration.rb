class SeedJudgePoolConfiguration < ActiveRecord::Migration[8.0]
  # Data migration (the reason is that of SeedLlmAssistSpendingLimitConfiguration):
  # a deployed server only runs db:migrate, so without this the four settings
  # would never appear on the Configuration page. All created at 0 or empty,
  # which sends no submission to a judge worker. Idempotent: a key already
  # present is left untouched, value included.
  WARNING = "Do not change this during a contest or on an exam day.".freeze
  SETTINGS = [
    { key: 'judge.pool_share', value_type: 'integer', value: '0',
      description: "The share, from 0 to 100, of submissions graded by a judge worker instead of a grader " \
                   "process (chosen by submission number, so the same submission always goes the same way). " \
                   "Leave it at 0 until a judge worker is installed. #{WARNING}" },
    { key: 'judge.pool_languages', value_type: 'string', value: '',
      description: "Comma-separated language names; when not empty, only submissions in these languages " \
                   "can go to a judge worker. #{WARNING}" },
    { key: 'judge.pool_problems', value_type: 'string', value: '',
      description: "Comma-separated problem ids; when not empty, only submissions to these problems " \
                   "can go to a judge worker. #{WARNING}" },
    { key: 'judge.shadow_share', value_type: 'integer', value: '0',
      description: "The share, from 0 to 100, of submissions that a judge worker also grades as a " \
                   "silent second copy, kept only to compare with the real result. #{WARNING}" }
  ].freeze

  def up
    ::Current.actor_note = "Migration: #{self.class.name}"
    SETTINGS.each do |attrs|
      next if GraderConfiguration.exists?(key: attrs[:key])

      GraderConfiguration.create!(attrs)
    end
  end

  def down
    # Reversible: remove the rows this migration seeds.
    GraderConfiguration.where(key: SETTINGS.map { |s| s[:key] }).destroy_all
  end
end
