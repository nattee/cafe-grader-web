module Replay
  # Re-grades stored submissions through the real grading chain (EngineSmoke:
  # real isolate, row restored afterwards) and compares the fresh grade with a
  # saved earlier run of the same submissions. Used to prove that an engine
  # change did not change a grade: save a baseline on the unchanged engine
  # (`bin/rails engine:replay SAVE=...`), then run `AGAINST=...` after each
  # change. Records hold submission ids and grades; they live under tmp/replay/
  # and are never committed.
  class EngineReplay
    VERDICT_RANK = { exact: 0, benign: 1, mismatch: 2, structural: 3 }.freeze

    def initialize(box_id: 99, smoke: EngineSmoke)
      @box_id = box_id
      @smoke = smoke
    end

    # One record per submission; yields each record as it is finished.
    def run(submissions)
      submissions.map do |sub|
        record = grade(sub)
        yield record if block_given?
        record
      end
    end

    # baseline / new: record lists (hashes with symbol or string keys, as read
    # back from JSON). Compares `fresh` with `fresh`. `errored` counts only
    # errors the baseline did not have; `details` lists everything not exact.
    def self.compare(baseline_records, new_records)
      baseline = baseline_records.map(&:deep_symbolize_keys)
      by_id = new_records.map(&:deep_symbolize_keys).index_by { |r| r[:submission_id] }
      out = { exact: 0, benign: 0, mismatch: 0, structural: 0, errored: 0, known_errors: 0, details: [] }
      baseline.each do |old|
        id = old[:submission_id]
        new = by_id[id]
        if old[:error]
          out[:known_errors] += 1
        elsif new.nil?
          out[:structural] += 1
          out[:details] << { submission_id: id, verdict: :structural, note: 'missing from the new run' }
        elsif new[:error]
          out[:errored] += 1
          out[:details] << { submission_id: id, verdict: :errored, note: new[:error] }
        else
          verdict, detail = compare_one(old, new)
          out[verdict] += 1
          out[:details] << detail.merge(submission_id: id, verdict: verdict) unless verdict == :exact
        end
      end
      out
    end

    def self.compare_one(old, new)
      o = old[:fresh]
      n = new[:fresh]
      whole = ReplayDiff.classify(o[:grader_comment], o[:points], n[:grader_comment], n[:points])
      tcs = ReplayDiff.classify_testcases(rows(old[:testcases]), rows(new[:testcases]))
      verdicts = [whole[:verdict], *tcs.map { |t| t[:kind] }]
      verdict = verdicts.max_by { |v| VERDICT_RANK.fetch(v) }
      [verdict, { grader_comment: [o[:grader_comment], n[:grader_comment]], points: [o[:points], n[:points]],
                  note: whole[:note], testcases: tcs }]
    end

    def self.rows(list)
      (list || []).map { |r| r.slice(:testcase_id, :result, :score) }
    end

    # Deterministic sample of stored submissions to re-grade.
    #   languages        names ("cpp"); nil = every language
    #   evaluation_types dataset evaluation types; when given the groups are
    #                    the types, otherwise the languages
    #   per_group        most submissions per group, spread over problems
    # A dataset is skipped when a file it needs is not in local storage, or
    # when it has network access (needs the host's gate). `report` (a Hash) is
    # filled with the group sizes and the skipped dataset counts.
    def self.sample(languages: nil, evaluation_types: nil, per_group: 100, report: {})
      present = DatasetFiles.new
      datasets = Dataset.where(id: Problem.where.not(live_dataset_id: nil)
                                          .where.not(compilation_type: Problem.compilation_types[:viva_exam])
                                          .select(:live_dataset_id)).to_a
      report.merge!(groups: {}, skipped_network: 0, skipped_files: 0)
      usable = datasets.select do |ds|
        if ds.network_access?
          report[:skipped_network] += 1
          false
        elsif !present.complete?(ds)
          report[:skipped_files] += 1
          false
        else
          true
        end
      end
      usable = usable.select { |ds| evaluation_types.include?(ds.evaluation_type) } if evaluation_types.present?
      problems = Problem.where(live_dataset_id: usable.map(&:id)).order(:id).to_a
      type_of = usable.to_h { |ds| [ds.id, ds.evaluation_type] }

      groups = if evaluation_types.present?
        evaluation_types.index_with { |t| [problems.select { |p| type_of[p.live_dataset_id] == t }, languages] }
      else
        (languages.presence || Language.order(:id).pluck(:name)).index_with { |l| [problems, [l]] }
      end

      groups.flat_map do |name, (probs, langs)|
        picked = pick_group(probs, langs, per_group)
        report[:groups][name] = picked.size
        picked
      end
    end

    # Up to per_group submissions over the problems, interleaved problem by
    # problem so one big problem cannot fill the group.
    def self.pick_group(problems, languages, per_group)
      with_subs = problems.select do |p|
        scope = Submission.regular.done.where(problem_id: p.id)
        scope = scope.joins(:language).where(languages: { name: languages }) if languages.present?
        scope.exists?
      end
      return [] if with_subs.empty?

      limit = [(per_group.to_f / with_subs.size).ceil, 1].max
      picked = {}
      open = with_subs
      loop do
        open.each { |p| picked[p.id] = usable_submissions(p, languages, limit) }
        break if picked.values.sum(&:size) >= per_group
        open = open.select { |p| picked[p.id].size == limit }
        break if open.empty?
        limit *= 2
      end
      lists = with_subs.map { |p| picked[p.id].dup }
      ReplaySampler.round_robin(lists, per_group)
    end

    # What a regrade can reproduce: a plain done submission, in a language its
    # problem still accepts (grading relabels it otherwise).
    def self.usable_submissions(problem, languages, limit)
      ReplaySampler.sample(problem, limit: limit * 3, languages: languages.presence)[:submissions].select do |s|
        s.done? && s.repaired_from_id.nil? && !s.test_drive &&
          problem.get_permitted_lang_as_ids(when_blank: [s.language_id]).include?(s.language_id)
      end.first(limit)
    end

    # Whether every file a dataset needs is in local storage. One query for the
    # attachments of all datasets, then a stat per file; nothing is downloaded.
    class DatasetFiles
      def initialize
        @missing = nil
      end

      def complete?(dataset)
        load_all unless @missing
        !@missing.include?(dataset.id)
      end

      private

      def load_all
        @missing = Set.new
        service = ActiveStorage::Blob.service
        tc_to_ds = Testcase.pluck(:id, :dataset_id).to_h
        attachments = ActiveStorage::Attachment.joins(:blob)
          .where(record_type: %w[Dataset Testcase])
          .pluck(:record_type, :record_id, 'active_storage_blobs.key')
        attachments.each do |type, id, key|
          ds_id = type == 'Dataset' ? id : tc_to_ds[id]
          next if ds_id.nil? || @missing.include?(ds_id)
          @missing << ds_id unless service.exist?(key)
        end
        # a dataset with no testcase has nothing to grade
        no_testcases = Dataset.where.not(id: Testcase.select(:dataset_id)).pluck(:id)
        @missing.merge(no_testcases)
      end
    end

    private

    def grade(sub)
      record = { submission_id: sub.id, dataset_id: sub.problem.live_dataset_id, language: sub.language&.name,
                 evaluation_type: sub.problem.live_dataset&.evaluation_type,
                 stored: nil, fresh: nil, testcases: [], error: nil }
      report = @smoke.new(sub, box_id: @box_id).run
      record[:dataset_id] = report.dataset_id
      record[:stored] = grade_of(report.before)
      record[:fresh] = grade_of(report.after)
      record[:testcases] = report.evaluations.map { |e| { testcase_id: e[:testcase_id], result: e[:result], score: e[:score]&.to_s } }
      record[:error] = "#{report.error.class}: #{report.error.message}" if report.error
      record
    rescue => e
      record.merge(error: "#{e.class}: #{e.message}")
    end

    def grade_of(g)
      { points: g[:points]&.to_s, grader_comment: g[:grader_comment], status: g[:status] }
    end
  end
end
