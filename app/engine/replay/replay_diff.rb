module Replay
  # Pure classifier: compares a stored grading string against a fresh re-grade.
  # Only T->P and x->P (machine speed / memory) are benign; everything else is a
  # real mismatch. Grading chars: P pass, T tle, x invalid/mle, - wrong, s partial.
  module ReplayDiff
    module_function

    BENIGN = [%w[T P].freeze, %w[x P].freeze].freeze
    # The same two transitions, as Evaluation#result names (per-testcase form).
    BENIGN_RESULTS = [%w[time_limit correct].freeze, %w[crash correct].freeze].freeze

    def classify(orig_gc, orig_points, new_gc, new_points)
      orig_gc = orig_gc.to_s
      new_gc  = new_gc.to_s
      if orig_gc.length != new_gc.length
        return { verdict: :structural, positions: [], points: [orig_points, new_points],
                 note: "grader_comment length differs (#{orig_gc.length} vs #{new_gc.length})" }
      end

      positions = []
      orig_gc.chars.each_with_index do |from, i|
        to = new_gc[i]
        next if from == to
        kind = BENIGN.include?([from, to]) ? :benign : :mismatch
        positions << { i: i, from: from, to: to, kind: kind }
      end

      verdict = if positions.empty?
        :exact
      elsif positions.all? { |p| p[:kind] == :benign }
        :benign
      else
        :mismatch
      end
      result = { verdict: verdict, positions: positions, points: [orig_points, new_points] }
      # Same grading string, different points: only a benign position may move
      # the points (it raises them); with none, the score itself changed.
      if verdict == :exact && !same_number?(orig_points, new_points)
        result[:verdict] = :mismatch
        result[:note] = 'points differ'
      end
      result
    end

    # before_rows / after_rows: [{testcase_id:, result:, score:}]. One row per
    # testcase whose result or score differs; a testcase on one side only is
    # :structural, time_limit->correct and crash->correct are :benign.
    def classify_testcases(before_rows, after_rows)
      before = before_rows.index_by { |r| r[:testcase_id] }
      after = after_rows.index_by { |r| r[:testcase_id] }
      (before.keys | after.keys).sort.filter_map do |id|
        b = before[id]
        a = after[id]
        if b.nil? || a.nil?
          next { testcase_id: id, from: b && b[:result], to: a && a[:result], kind: :structural }
        end
        next if b[:result].to_s == a[:result].to_s && same_number?(b[:score], a[:score])
        kind = BENIGN_RESULTS.include?([b[:result].to_s, a[:result].to_s]) ? :benign : :mismatch
        { testcase_id: id, from: b[:result], to: a[:result], kind: kind }
      end
    end

    # Decimal equality; nil only equals nil.
    def same_number?(a, b)
      return a.nil? && b.nil? if a.nil? || b.nil?
      a.to_d == b.to_d
    end
  end
end
