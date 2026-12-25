module JudgePool
  # The score of a `grade` job, from its stored snapshot (spec 7.4): the
  # score type, and each testcase's group, code name and weight, come from the
  # envelope, never from the live dataset, so changing a testcase after the job
  # was queued does not move the points. The arithmetic is ScoreMath's, the
  # same as the legacy Scorer's.
  class SnapshotScorer
    # envelope: the job's stored envelope (string keys).
    # results: [{testcase_id:, result:, score:, time:, memory:}], from the
    # evaluation rows (time in ms, memory in KB).
    def initialize(envelope, results)
      @envelope = envelope
      @results = results
    end

    # {points:, grading_text:, max_time:, max_mem:}. Raises ScoreMath::ZeroWeight or ScoreMath::NoGroup.
    def call
      testcases = Array(@envelope.dig('dataset', 'testcases'))
      return { points: 0, grading_text: 'No testcase', max_time: nil, max_mem: nil } if testcases.empty?

      by_id = @results.index_by { |r| r[:testcase_id] }
      rank = code_name_rank(testcases.map { |t| t['id'] })
      rows = testcases.map do |tc|
        r = by_id[tc['id']] || {}
        { testcase_id: tc['id'], group: tc['group'], code_name: tc['code_name'], weight: tc['weight'],
          score: r[:score], result: r[:result] }
      end
      rows = rows.sort_by { |r| [r[:group].nil? ? 0 : 1, r[:group] || 0, rank.fetch(r[:testcase_id], rank.size), r[:testcase_id]] }
      points = ScoreMath.points(@envelope.dig('dataset', 'score_type'), rows)
      col = Submission.columns_hash['points']
      points = ScoreMath.normalize_point_for_storage(points, ScoreMath.max_points(precision: col&.precision, scale: col&.scale))
      { points: points,
        grading_text: ScoreMath.grading_text(rows),
        max_time: @results.map { |r| r[:time] || 0 }.max,
        max_mem: @results.map { |r| r[:memory] || 0 }.max }
    end

    private

    # The order of code names inside a group is MySQL's (the column's
    # collation: `1_2` before `10`, `a_1` before `a1`, accents ignored), as the
    # legacy scorer's ORDER BY gave it. The rank of each testcase comes from the
    # same ORDER BY (code name, then id) over the rows of the snapshot's ids;
    # groups and weights stay the snapshot's. A code name changed after the job
    # was queued can only reorder the letters of the grading text.
    def code_name_rank(ids)
      Testcase.where(id: ids).order(:code_name, :id).pluck(:id).each_with_index.to_h
    end
  end
end
