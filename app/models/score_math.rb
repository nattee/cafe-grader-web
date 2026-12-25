# The arithmetic of a submission's score, on plain values: the three score
# types of Dataset#score_type and the grading text. It is the code of the
# legacy Scorer moved here, so that the legacy path (rows read from the
# evaluations) and the judge pool (rows built from a job's snapshot) compute
# the same numbers. It names no table and no column: a legacy judge host may
# run it on a database that has not been migrated.
#
# Semantics are documented in doc/dataset-scoring-and-evaluation.md; keep that
# file in sync when modifying this one.
#
# `rows` are hashes {testcase_id:, group:, code_name:, weight:, score:, result:}
# (result an Evaluation.results key, as a String or Symbol), ALREADY IN ORDER:
# group, code name, testcase id, a nil group first. The order is MySQL's (the
# column collation decides how code names compare), so the caller gets it from
# a query; this module never sorts.
module ScoreMath
  # The weights that count are all zero (the score would divide by zero).
  class ZeroWeight < StandardError; end

  # The legacy scorer failed with a NoMethodError where this is raised: no
  # testcase has a group, or the groups are all 0 or below and a testcase with
  # no group sorts first, so no group number is found to count from. The legacy
  # grader retried three times and ended in its generic grading error; the pool
  # ends the job at once (T6b).
  class NoGroup < StandardError
    def initialize(msg = 'the scoring needs a testcase group and found none to use') = super
  end

  # The text of Evaluation::RESULT_CODE, by result key (kept here so this file
  # needs no model).
  RESULT_CODE = { 'waiting' => '?', 'correct' => 'P', 'wrong' => '-', 'partial' => 's', 'time_limit' => 'T',
                  'memory_limit' => 'M', 'crash' => 'x', 'unknown_error' => 'E', 'grader_error' => '!' }.freeze

  FALLBACK_POINTS_MAX = 9999.9999.to_d

  # BigDecimal. Raises ZeroWeight for `sum` and `group_min` when all weights are zero.
  def self.points(score_type, rows)
    case score_type.to_s
    when 'sum' then sum_of_all_testcases(rows)
    when 'group_min' then group_min(rows)
    when 'raw_sum' then raw_sum(rows)
    else nil
    end
  end

  # score_type :sum — weighted sum / total weight x 100. Full score is always
  # 100 regardless of testcase weights. Default for most problems.
  def self.sum_of_all_testcases(rows)
    sum_user_score, sum_total_weight = 0.to_d, 0.to_d
    rows.each do |r|
      score = r[:score] || 0
      weight = r[:weight] || 0
      sum_user_score += score * weight
      sum_total_weight += weight
    end
    raise ZeroWeight, 'All testcase weights are zero' if sum_total_weight.zero?
    sum_user_score / sum_total_weight * 100.to_d
  end

  # score_type :group_min — IOI/ICPC subtask style. For each group take the
  # minimum testcase score, multiply by the group's weight, then normalize to
  # 100. One failure in a group drags the whole group to its min. A group has
  # ONE weight by convention (CMS semantics); if weights inside a group differ,
  # the minimum weight is used — the importer warns about such packages.
  # The testcases with no group form a group of their own.
  def self.group_min(rows)
    evs = rows.map { |r| { group: r[:group], score: r[:score], weight: r[:weight] } }
    return 0.to_d if evs.empty?
    max_group = evs.max_by { |x| x[:group] || 0 }
    raise NoGroup if max_group[:group].nil?
    max_group_no = max_group[:group]
    evs << { group: max_group_no + 1 } # this is sentinel, the after final group

    last_group = max_group_no + 2
    sum_user_score, sum_total_weight = 0.to_d, 0.to_d
    min_score = 0
    group_weight = 0
    evs.each do |ev|
      group = ev[:group]
      score = ev[:score] || 0
      weight = ev[:weight] || 0

      # process group
      if last_group != group
        # found new group, save old group result
        # the first pass has min_score, group_weight as 0
        sum_user_score += min_score * group_weight
        sum_total_weight += group_weight

        # reset group tally
        min_score = score
        group_weight = weight
      else
        min_score = [min_score, score].min
        group_weight = [group_weight, weight].min
      end
      last_group = group
    end

    raise ZeroWeight, 'All testcase weights are zero' if sum_total_weight.zero?
    sum_user_score / sum_total_weight * 100.to_d
  end

  # score_type :raw_sum — literal sum of per-testcase scores. No weighting, no
  # scaling. Designed to pair with evaluation_type :custom_testlib_raw, where
  # the custom checker emits the score it wants summed directly.
  def self.raw_sum(rows)
    sum_user_score = 0.to_d
    rows.each { |r| sum_user_score += (r[:score] || 0) }
    sum_user_score
  end

  # A combined short string that represents the evaluation results of the
  # whole dataset: one code per testcase, a group of several in [ ]. (The
  # testcases with no group are left out, as the Scorer always did.)
  def self.grading_text(rows)
    result = ''
    evs = rows.map { |r| { group: r[:group], result: r[:result] } }
    return '' if evs.empty?
    max_group = evs.max_by { |x| x[:group] || 0 }
    raise NoGroup if max_group[:group].nil?
    evs << { group: max_group[:group] + 1, result: '' } # this is sentinel

    last_group = max_group[:group] + 2 # some group number that is not in the data and not sentinel
    group_result = ''
    current_group_count = 0
    evs.each do |ev|
      group = ev[:group]
      result_code = RESULT_CODE[ev[:result].to_s] || ''

      # process end of group
      if last_group != group
        # found new group, save old group result
        if last_group != nil
          if current_group_count <= 1
            result += group_result
          else
            # multiple testcase in group
            result += '[' + group_result + ']'
          end
        end

        # reset group tally
        group_result = ''
        current_group_count = 0
      end

      group_result += result_code
      current_group_count += 1
      last_group = group
    end
    result
  end

  # The submission's points column bounds, from its precision and scale
  # (`precision`/`scale` as the column reports them; nil: the fallback).
  def self.max_points(precision: nil, scale: nil)
    scale ||= 0
    if precision.present? && precision > scale
      (10.to_d**(precision - scale)) - (1.to_d / (10.to_d**scale))
    else
      FALLBACK_POINTS_MAX
    end
  end

  # Clamp to the column: nil stays nil.
  def self.normalize_point_for_storage(point, max_point)
    return nil if point.nil?
    numeric_point = point.to_d
    return max_point if numeric_point > max_point
    return -max_point if numeric_point < -max_point
    numeric_point
  end
end
