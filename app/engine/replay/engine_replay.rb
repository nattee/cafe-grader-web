module Replay
  # Re-grades stored submissions through the real grading chain (EngineSmoke:
  # real isolate, row restored afterwards) and compares the fresh grade with a
  # saved earlier run of the same submissions. Used to prove that an engine
  # change did not change a grade: save a baseline on the unchanged engine
  # (`bin/rails engine:replay SAVE=...`), then run `AGAINST=...` after each
  # change. Records hold submission ids and grades; they live under tmp/replay/
  # and are never committed.
  class EngineReplay
    VERDICT_RANK = { exact: 0, benign: 1, timing: 2, mismatch: 3, structural: 4 }.freeze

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
      out = { exact: 0, benign: 0, timing: 0, mismatch: 0, structural: 0, errored: 0, known_errors: 0, recovered: 0, details: [] }
      baseline.each do |old|
        id = old[:submission_id]
        new = by_id[id]
        if new.nil?
          out[:structural] += 1
          out[:details] << { submission_id: id, verdict: :structural, note: 'missing from the new run' }
        elsif old[:error] && new[:error]
          out[:known_errors] += 1
        elsif old[:error]
          out[:recovered] += 1
          out[:details] << { submission_id: id, verdict: :recovered, note: "baseline error: #{old[:error]}" }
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
      status_differs = o[:status].to_s != n[:status].to_s
      verdicts = [whole[:verdict], *tcs.map { |t| t[:kind] }]
      verdicts << :mismatch if status_differs
      verdict = verdicts.max_by { |v| VERDICT_RANK.fetch(v) }
      note = status_differs ? 'status differs' : whole[:note]
      [verdict, { grader_comment: [o[:grader_comment], n[:grader_comment]], points: [o[:points], n[:points]],
                  status: [o[:status], n[:status]], note: note, testcases: tcs }]
    end

    def self.rows(list)
      (list || []).map { |r| r.slice(:testcase_id, :result, :score) }
    end

    # Deterministic sample of stored submissions to re-grade.
    #   languages        names ("cpp"); nil = every language
    #   evaluation_types dataset evaluation types. When given, the unit is the
    #                    problem: up to per_problem submissions from EVERY
    #                    problem of each type (no cut), grouped by type.
    #                    Otherwise the groups are languages: per_group
    #                    submissions each, spread over the problems.
    # A dataset is skipped when a file it needs is not in local storage, or
    # when it has network access (needs the host's gate). `report` (a Hash) is
    # filled with :skipped_files / :skipped_network (dataset counts),
    # :warnings, :groups (name => submissions) and :coverage (name => problems
    # total / with files / yielding submissions / yielding none, submissions).
    def self.sample(languages: nil, evaluation_types: nil, per_group: 100, per_problem: 10, report: {})
      present = DatasetFiles.new
      problems_all = Problem.where.not(live_dataset_id: nil)
                            .where.not(compilation_type: Problem.compilation_types[:viva_exam]).order(:id).to_a
      datasets = Dataset.where(id: problems_all.map(&:live_dataset_id)).index_by(&:id)
      report.merge!(groups: {}, coverage: {}, warnings: [], skipped_network: 0, skipped_files: 0)
      usable = Set.new
      datasets.each_value do |ds|
        if ds.network_access?
          report[:skipped_network] += 1
        elsif !present.complete?(ds)
          report[:skipped_files] += 1
        else
          usable << ds.id
        end
      end

      known_langs = Language.pluck(:name)
      Array(languages).reject { |l| known_langs.include?(l) }.each { |l| report[:warnings] << "unknown language #{l.inspect}" }
      Array(evaluation_types).reject { |t| Dataset.evaluation_types.key?(t) }.each { |t| report[:warnings] << "unknown evaluation type #{t.inspect}" }

      lists = {}
      if evaluation_types.present?
        evaluation_types.each do |t|
          probs = problems_all.select { |p| datasets[p.live_dataset_id].evaluation_type == t }
          lists[t] = [probs, languages, nil]
        end
      else
        (languages.presence || known_langs).each do |l|
          with_sub = Submission.regular.done.joins(:language).where(languages: { name: l }).distinct.pluck(:problem_id).to_set
          lists[l] = [problems_all.select { |p| with_sub.include?(p.id) }, [l], per_group]
        end
      end

      lists.flat_map do |name, (probs, langs, cut)|
        usable_probs = probs.select { |p| usable.include?(p.live_dataset_id) }
        picked = if cut
          pick_group(usable_probs, langs, cut)
        else
          usable_probs.flat_map { |p| usable_submissions(p, langs, per_problem) }
        end
        yielded = picked.map(&:problem_id).uniq.size
        report[:groups][name] = picked.size
        report[:coverage][name] = { problems_total: probs.size, problems_with_files: usable_probs.size,
                                    problems_with_submissions: yielded,
                                    problems_without_submissions: usable_probs.size - yielded,
                                    submissions: picked.size }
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
      record = { submission_id: sub.id, dataset_id: nil, language: nil, evaluation_type: nil,
                 stored: nil, fresh: nil, testcases: [], error: nil }
      begin
        record[:dataset_id] = sub.problem.live_dataset_id
        record[:language] = sub.language&.name
        record[:evaluation_type] = sub.problem.live_dataset&.evaluation_type
        report = @smoke.new(sub, box_id: @box_id).run
        record[:dataset_id] = report.dataset_id
        record[:stored] = grade_of(report.before)
        record[:fresh] = grade_of(report.after)
        record[:testcases] = report.evaluations.map { |e| { testcase_id: e[:testcase_id], result: e[:result], score: e[:score]&.to_s } }
        record[:error] = "#{report.error.class}: #{report.error.message}" if report.error
      rescue => e
        record[:error] = "#{e.class}: #{e.message}"
      end
      record
    end

    def grade_of(g)
      { points: g[:points]&.to_s, grader_comment: g[:grader_comment], status: g[:status] }
    end
  end
end
