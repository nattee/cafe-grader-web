# Judge Worker Pool, Phase 0 (engine extraction) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn the grading engine into a plain-Ruby library that reads a job description (the envelope) and reports results to a sink, with today's grader calling that library and producing the same grades; and move uploaded checkers and dataset initializers inside isolate.

**Architecture:** `lib/cafe_judge/` holds the library: no Rails, no ActiveRecord, no ActiveSupport. It works on three inputs: an `Envelope` (what to grade), a `HostConfig` (what this machine has) and a `Workspace` (directories already filled with the files). `app/engine/` keeps the class names the rest of the app uses (`Compiler`, `Evaluator`, `Checker`, `Grader`) as thin adapters: they build the envelope from ActiveRecord, fill the workspace the way the legacy path does today (worker controller downloads, `worker_datasets`), call the library, and write results through `ActiveRecordSink`. The legacy job chain (compile job, one evaluate job per testcase, score job) and the file transfer are unchanged. Equivalence is proven by re-grading stored submissions before and after each task.

**Tech Stack:** Ruby 3.4.4, Rails 8 (adapters only), isolate 2.1, minitest, `json-schema` gem (already in the bundle through rswag), Zeitwerk (already loads `lib/`).

**Spec:** `docs/superpowers/specs/2026-10-04-judge-worker-pool-design.md` (revision 3, approved 2026-12-03): §6.3 envelope, §9.1 engine library, §9.4 languages, §10 security, §11 testing, §12 slices 0.1–0.5. Also `doc/judge-worker-handoff-2026-10-04.md` §4 (the checker-sandbox test) and `docs/superpowers/specs/2026-12-02-sandbox-network-gate-design.md`.

**Ledger:** `docs/superpowers/plans/2026-12-03-judge-pool-phase-0-ledger.md` (tracked; aggregate counts only). Every task appends its row and its replay table there in the task's own commit.

## Global Constraints

- **Grades do not change.** After every task that touches `app/engine/` or `lib/cafe_judge/`, `bin/rails engine:replay` against the baseline of Task 1 reports only `exact` and `benign` (T→P, x→P). Any `mismatch`, `structural` or new error stops the task.
- **`lib/cafe_judge/` is plain Ruby.** No `Rails`, `ActiveRecord`, `ActiveSupport`, `ActiveStorage`, no `blank?` / `present?` / `presence` / `truncate` / `Time.zone` / `Rails.root`. Allowed requires: `json`, `pathname`, `open3`, `fileutils`, `bigdecimal`, `bigdecimal/util`, `logger`, `shellwords`, `socket`, `digest`, `yaml`, `base64`, `securerandom`, `timeout`. Task 2's guard test enforces this.
- **The library never reads `Rails.configuration.worker`.** Everything about the machine comes from `CafeJudge::HostConfig` (spec §9.1).
- **Host options never enter an envelope.** `language.isolate_options` is language-level only (spec §6.3).
- **Legacy behaviour kept exactly:** an isolate `XX` on one testcase is a `grader_error` evaluation row and grading continues; a checker timeout is `!` on that testcase; the messages and flags of every `GraderError` raised today (`end_job`, `update_submission`, `message_for_user`) are unchanged.
- **Timing rule of rev 2342:** CPU kill point = limit + 0.2 s, wall clock = 2 × limit + 1 s; compile CPU limit 10 s (Go 30 s).
- **All commits on `master`**, with explicit file names, behind the gate `[ "$(hg log -r . --template '{activebookmark}')" = master ]`. No push. No deploy (phase-0 slices never deploy within 7 days of an exam; deploying is dae's step).
- **Build in a throwaway clone** (`hg clone -u master`), with `config/*.yml` copied from the main repo and `storage` symlinked to the main repo's.
- **No personal data in the repo.** Baseline and replay result files hold submission ids and grades: they live under `tmp/replay/` (ignored) and are never committed. The ledger records counts only. `test/no_user_pii_in_repo_test.rb` passes before every commit.
- **Real-sandbox runs use box 99**, a box no grader owns. Never run a replay on a host whose graders are running on the same box id.
- **`CHANGELOG.md`** gets its bullet in the same commit for operator-facing changes (Tasks 1, 9, 10). Pure refactors get none.
- **`bin/rails check`** is green at the end of every task.

## Rulings made while planning (Claude's choices, for dae to check)

Each is recorded here because the spec leaves it open or the code forces it. A reviewer checks the tasks against these.

1. **The replay tool and its baseline come first** (Task 1), before any engine file changes. The spec orders slice 0.5 after 0.2. Reason: the baseline must be measured on the unchanged engine, on this machine, or a later difference cannot be told from a machine difference. Cost if wrong: none; it is the same work, earlier.
2. **Phase 0 does not change how files reach a judge host.** The library works on a `Workspace` of directories that the caller fills. The legacy adapter fills it as today. Fetching by content hash is phase 1.3 and 2.4. So in phase 0 the envelope the legacy adapter builds has no file sections (`EnvelopeBuilder … files: false`); the full form (with SHA-256, computed from the blob) exists and is tested, but nothing on the grading path calls it yet.
3. **Three envelope fields beyond spec §6.3**, because the engine reads them today: `dataset.compilation_type` (`self_contained` / `with_managers`), `language.pretty_name` (used in the "grader is not set up for …" message), and `submission.source.encoding: "base64"` for a source that is not valid UTF-8 (JSON cannot carry it otherwise). Task 3 adds them to the spec's example in the same commit.
4. **Only uploaded programs go inside isolate.** Checkers of type `custom_cafe`, `custom_testlib`, `custom_testlib_raw`, `cms_comparator` and every dataset initializer run in a box. The built-in comparisons (`default`, `exact` = `diff`; `relative`, `postgres` = our own scripts in `lib/checker/`) stay outside, bounded by the 30 s limit as today: they are the engine's own code, and the threat in spec §10 is code that staff upload. Cost if wrong: one more task to move them in.
5. **The checker runs in the job's own box**, after the run's box is cleaned and started again, with a memory limit of 2,048 MB (`limits: checker_memory_mb`). The spec says "their own box" and names no memory limit.
6. **No whole-job driver in phase 0.** A class that runs compile plus every testcase through a sink in one call is what the agent needs (phase 2); the legacy chain calls the two halves from separate jobs. `ResultSink#done` is defined but the legacy path does not call it.

## Review Focus

Inputs the spec implies and that are most likely to bite. Each has its test in the task named.

1. A host whose `worker.yml` already has `isolate_options: digital:` written by hand gets the derived `/my_lib` mount a second time; isolate refuses a duplicate mount. Expected: one mount. (Task 2)
2. A submission whose source is not valid UTF-8, or in the languages `archive` / `text` with no compiler class. Expected: the envelope builds and serialises; the source file on disk is byte-identical to the stored source. (Task 3)
3. A testcase with a blank `code_name`, or a `code_name` with a space. Expected: the same directory name as `Testcase#get_name_for_dir` today. (Task 3)
4. An uploaded checker that is a script (`#!/usr/bin/env python3` or `ruby`) or that writes a temporary file. Expected: it runs in the box and gives the same result as outside; a missing interpreter is reported by `engine:langcheck`, not found by students as `!` on every testcase. (Task 9)
5. A PostgreSQL dataset on a host where the network gate is installed without `postgres: true`. Expected: a grading error that names the setting, not wrong answers on every testcase. (Task 10)

---

## File structure

```
lib/cafe_judge.rb                      module CafeJudge (empty namespace file)
lib/cafe_judge/error.rb                CafeJudge::Error
lib/cafe_judge/host_config.rb          CafeJudge::HostConfig
lib/cafe_judge/envelope.rb             CafeJudge::Envelope (typed reader) + validate!
lib/cafe_judge/envelope_schema.json    JSON schema of the envelope (the contract, reused by phase 1.7)
lib/cafe_judge/box_paths.rb            in-box path constants (/mybin, /source, …)
lib/cafe_judge/workspace.rb            CafeJudge::Workspace, CafeJudge::TestcasePaths
lib/cafe_judge/isolate.rb              CafeJudge::Isolate (init / run / cleanup / parse_meta, timing rule)
lib/cafe_judge/bounded_run.rb          CafeJudge::BoundedRun.call (today's JudgeBase#run_bounded)
lib/cafe_judge/results.rb              CompileResult, TestcaseResult, CheckerResult
lib/cafe_judge/result_sink.rb          CafeJudge::ResultSink (interface), RecordingSink
lib/cafe_judge/compiler.rb             CafeJudge::Compiler (base) + .for(name)
lib/cafe_judge/compiler/*.rb           one class per language (moved from app/engine/compiler/)
lib/cafe_judge/evaluator.rb            CafeJudge::Evaluator
lib/cafe_judge/checker.rb              CafeJudge::Checker
lib/cafe_judge/initializer_run.rb      CafeJudge::InitializerRun
lib/cafe_judge/sandbox_network.rb      moved from app/engine/sandbox_network.rb
lib/cafe_judge/sandbox_detect.rb       moved from app/engine/sandbox_detect.rb
lib/cafe_judge/worker_config_patch.rb  moved from app/engine/worker_config_patch.rb
lib/cafe_judge/lang_check.rb           moved from app/engine/lang_check.rb
lib/cafe_judge/language_profile.rb     CafeJudge::LanguageProfile (Task 11)

app/engine/legacy_host.rb              LegacyHost.config  (worker.yml → HostConfig)
app/engine/envelope_builder.rb         EnvelopeBuilder    (ActiveRecord → envelope hash)
app/engine/active_record_sink.rb       ActiveRecordSink   (today's writes)
app/engine/compiler.rb, evaluator.rb, checker.rb, judge_base.rb, isolate_runner.rb   become adapters
app/engine/replay/replay_diff.rb       compares points and per-testcase results
app/engine/replay/engine_replay.rb     Replay::EngineReplay (re-grade in place, save / compare)
lib/tasks/engine.rake                  + engine:replay
```

`config/application.rb` already autoloads `lib/`; `lib/cafe_judge/` follows Zeitwerk naming, so no `require` lines between library files.

---

### Task 1: Replay tool and baseline (slice 0.5, moved first)

**Files:**
- Modify: `app/engine/replay/replay_diff.rb`, `app/engine/engine_smoke.rb`, `lib/tasks/engine.rake`, `CHANGELOG.md`
- Create: `app/engine/replay/engine_replay.rb`, `test/engine/replay/engine_replay_test.rb`
- Modify test: `test/engine/replay/replay_diff_test.rb` (create if absent), `test/engine/engine_smoke_test.rb`
- Create: `docs/superpowers/plans/2026-12-03-judge-pool-phase-0-ledger.md`

**Interfaces:**
- Produces:
  - `Replay::ReplayDiff.classify(orig_gc, orig_points, new_gc, new_points) → Hash` — unchanged keys, new rule: when the grading strings are equal (or differ only in benign positions) but `orig_points.to_d != new_points.to_d` and no position is benign, verdict is `:mismatch` with `note: "points differ"`. Benign positions may raise points; then verdict stays `:benign`.
  - `Replay::ReplayDiff.classify_testcases(before_rows, after_rows) → Array<Hash>` — rows are `{testcase_id:, result:, score:}`; returns one `{testcase_id:, from:, to:, kind:}` per testcase whose `result` or `score` differs; `kind` is `:benign` only for `time_limit → correct` and `crash → correct`.
  - `EngineSmoke::Report` gains `evaluations_before` (same row shape as `evaluations`).
  - `Replay::EngineReplay.new(box_id: 99).run(submissions) → Array<Hash>` — one record per submission: `{submission_id:, dataset_id:, language:, evaluation_type:, stored: {points:, grader_comment:, status:}, fresh: {points:, grader_comment:, status:}, testcases: [{testcase_id:, result:, score:}], error: String|nil}`. It grades each submission with `EngineSmoke` (which restores the row).
  - `Replay::EngineReplay.compare(baseline_records, new_records) → {exact:, benign:, mismatch:, structural:, errored:, details: [...]}` — pairs by `submission_id`, compares `fresh` to `fresh` with both `ReplayDiff` methods.
  - `Replay::EngineReplay.sample(languages: nil, evaluation_types: nil, per_group: 100) → Array<Submission>` — groups are languages (or datasets when `evaluation_types` is given); uses `Replay::ReplaySampler.sample` per problem; skips a dataset whose files are not all present in local storage and counts it.
  - Rake: `bin/rails engine:replay SAVE=tmp/replay/<name>.json [LANGS=cpp,python] [TYPES=custom_cafe,…] [PER=100] [BOX=99]` writes records; `bin/rails engine:replay AGAINST=tmp/replay/<name>.json [BOX=99]` re-grades the same submission ids and prints the compare table; exit status 1 on any `mismatch`, `structural` or `errored` that the baseline did not have.

- [ ] **Step 1: Tests for `ReplayDiff`**

```ruby
test 'equal grading strings with different points are a mismatch' do
  d = Replay::ReplayDiff.classify('PP-', 66.67, 'PP-', 60)
  assert_equal :mismatch, d[:verdict]
  assert_equal 'points differ', d[:note]
end
test 'a benign position may raise the points' do
  assert_equal :benign, Replay::ReplayDiff.classify('PT', 50, 'PP', 100)[:verdict]
end
test 'points equal as decimals are exact' do
  assert_equal :exact, Replay::ReplayDiff.classify('PP', 100, 'PP', BigDecimal('100.0'))[:verdict]
end
test 'per-testcase: a score change with the same result is a mismatch' do
  before = [{testcase_id: 1, result: 'partial', score: 0.5.to_d}]
  after  = [{testcase_id: 1, result: 'partial', score: 0.4.to_d}]
  assert_equal [:mismatch], Replay::ReplayDiff.classify_testcases(before, after).map { |r| r[:kind] }
end
test 'per-testcase: time_limit to correct is benign, wrong to correct is not' do
  kinds = Replay::ReplayDiff.classify_testcases(
    [{testcase_id: 1, result: 'time_limit', score: nil}, {testcase_id: 2, result: 'wrong', score: 0.to_d}],
    [{testcase_id: 1, result: 'correct', score: 1.to_d}, {testcase_id: 2, result: 'correct', score: 1.to_d}]
  ).map { |r| r[:kind] }
  assert_equal %i[benign mismatch], kinds
end
test 'per-testcase: a testcase present on one side only is structural' do
  assert_equal [:structural], Replay::ReplayDiff.classify_testcases([], [{testcase_id: 1, result: 'correct', score: 1.to_d}]).map { |r| r[:kind] }
end
```

- [ ] **Step 2: Run them, expect failures** — `bin/rails test test/engine/replay/replay_diff_test.rb`
- [ ] **Step 3: Implement the two `ReplayDiff` methods.** Existing callers (`Replay::SubmissionReplay`, `Replay::CmsReplay`) keep working: check their tests still pass.
- [ ] **Step 4: `EngineSmoke::Report#evaluations_before`** — filled from the rows `EngineSmoke#run` already snapshots, in testcase order; one assertion added to `test/engine/engine_smoke_test.rb`.
- [ ] **Step 5: Tests for `EngineReplay.compare`** (pure, no sandbox): two record lists built by hand; cases: identical → all exact; one T→P → benign; one changed score → mismatch with the submission id in `details`; a submission missing from the new list → structural; an `error` present in both → not counted as new.
- [ ] **Step 6: Implement `EngineReplay` and the rake task.** `EngineSmoke` is given through the constructor (`smoke: EngineSmoke`) so the test of `#run` uses a fake that returns a canned `Report`.
- [ ] **Step 7: Capture the baseline on the unchanged engine.**

Run, in the clone, with local storage linked:
```
bin/rails engine:replay SAVE=tmp/replay/baseline-langs.json PER=100 BOX=99
bin/rails engine:replay SAVE=tmp/replay/baseline-checkers.json TYPES=custom_cafe,custom_testlib,custom_testlib_raw,cms_comparator,postgres,relative PER=100 BOX=99
bin/rails engine:replay AGAINST=tmp/replay/baseline-langs.json BOX=99
```
Expected of the third command: only `exact` and `benign` (this measures the machine's own noise; record the benign count as the noise floor). Languages this machine cannot compile (`engine:langcheck` says which) and datasets whose files are not local are listed in the ledger as *not covered here*, with counts. Copy both baseline files to the main repo's `tmp/replay/` so they outlive the clone.
- [ ] **Step 8: Ledger.** Create the ledger file with: the header, the table "Coverage of the baseline" (per language and per evaluation type: datasets, submissions, not covered and why), the noise floor, and an empty table "Replay after each task" (`task | rev | exact | benign | mismatch | structural | errored`).
- [ ] **Step 9: `CHANGELOG.md`** `### Added`: the `engine:replay` task, one line.
- [ ] **Step 10: `bin/rails check`, then commit** — `hg commit -m "engine: replay compares points and per-testcase results; engine:replay with a saved baseline" <files>`

---

### Task 2: `HostConfig` and the split of sandbox options (slice 0.1, first half)

**Files:**
- Create: `lib/cafe_judge.rb`, `lib/cafe_judge/error.rb`, `lib/cafe_judge/host_config.rb`, `app/engine/legacy_host.rb`
- Create tests: `test/lib/cafe_judge/host_config_test.rb`, `test/lib/cafe_judge/plain_ruby_test.rb`
- Modify: `app/engine/judge_base.rb` (`isolate_options_by_lang`, `host_isolate_options`, `host_compiler_options`, `builtin_isolate_options`, `worker_limit`), `test/engine/isolate_options_test.rb`

**Interfaces:**
- Produces:
  - `CafeJudge::Error < StandardError` — `initialize(msg, message_for_user: msg, end_job: true, update_submission: true, failure_class: nil)`, readers for the four.
  - `CafeJudge::HostConfig.from_hash(hash, builtin_checker_dir:) → HostConfig` — `hash` is the worker settings with symbol or string keys.
  - Readers: `#compiler(key) → String` (`''` when absent), `#isolate_path → String`, `#isolate_options_for(language_name) → String`, `#compiler_options_for(language_name) → String`, `#checker_timeout → Numeric` (default 30), `#initializer_timeout → Numeric` (default 120), `#checker_memory_mb → Integer` (default 2048), `#checker_sandbox? → Boolean` (default true; `checker_sandbox: false` in the file turns it off), `#sandbox_network → Hash` (`{}` when absent), `#judge_dir → Pathname`, `#builtin_checker_dir → Pathname`, `#worker_id`.
  - `#isolate_options_for('digital')` is the configured value plus `-d /my_lib=<directory of compiler('digital')>` unless the configured value already mounts `/my_lib`.
  - `LegacyHost.config → CafeJudge::HostConfig` built from `Rails.configuration.worker` on every call (tests change that hash in place), `builtin_checker_dir: Rails.root.join('lib/checker')`.

- [ ] **Step 1: Guard test `plain_ruby_test.rb`**

```ruby
class CafeJudgePlainRubyTest < ActiveSupport::TestCase
  FORBIDDEN = /\bRails\b|ActiveRecord|ActiveSupport|ActiveStorage|\.blank\?|\.present\?|\.presence\b|\.truncate\(|Time\.zone|\.html_safe/
  test 'no library file names Rails or an ActiveSupport extension' do
    offenders = Dir[Rails.root.join('lib/cafe_judge/**/*.rb')].flat_map do |f|
      File.readlines(f).each_with_index.filter_map { |line, i| "#{f}:#{i + 1}" if line !~ /^\s*#/ && line =~ FORBIDDEN }
    end
    assert_empty offenders
  end
  test 'the library loads and eager-loads in a Ruby process without Rails' do
    script = <<~RUBY
      require 'zeitwerk'
      loader = Zeitwerk::Loader.new
      loader.push_dir(ARGV[0])
      loader.setup
      loader.eager_load
      abort 'Rails is loaded' if defined?(Rails) || defined?(ActiveSupport)
      puts CafeJudge::HostConfig.name
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, '-e', script, Rails.root.join('lib').to_s)
    assert status.success?, err
    assert_equal 'CafeJudge::HostConfig', out.strip
  end
end
```
The second test pushes `lib/` itself; the other directories of `lib/` hold no Ruby constant files that would break an eager load except `lib/stats.rb` and `lib/tasks`: if eager load trips on them, push `lib/cafe_judge` with `namespace: CafeJudge` after `module CafeJudge; end` instead. Use whichever loads; keep the assertion.

- [ ] **Step 2: `host_config_test.rb`**

```ruby
H = CafeJudge::HostConfig
def conf(extra = {}) = H.from_hash({compiler: {cpp: '/usr/bin/g++', digital: '/opt/dig/Digital.jar'}, isolate_path: '/usr/local/bin/isolate', directory: {judge_path: '/j'}}.merge(extra), builtin_checker_dir: '/c')
test('defaults') { c = conf; assert_equal 30, c.checker_timeout; assert_equal 120, c.initializer_timeout; assert_equal 2048, c.checker_memory_mb; assert c.checker_sandbox?; assert_equal({}, c.sandbox_network) }
test('limits override') { c = conf(limits: {checker_timeout: 5, initializer_timeout: 7}); assert_equal 5, c.checker_timeout; assert_equal 7, c.initializer_timeout }
test('checker_sandbox false') { refute conf(checker_sandbox: false).checker_sandbox? }
test('string keys work') { assert_equal '/usr/bin/g++', H.from_hash({'compiler' => {'cpp' => '/usr/bin/g++'}}, builtin_checker_dir: '/c').compiler(:cpp) }
test('missing compiler is empty string') { assert_equal '', conf.compiler(:php) }
test('host options are stripped strings') { assert_equal '-d /etc/java-21-openjdk', conf(isolate_options: {java: ' -d /etc/java-21-openjdk '}).isolate_options_for('java') }
test('digital gets the jar directory as /my_lib') { assert_equal '-d /my_lib=/opt/dig', conf.isolate_options_for('digital') }
test('digital: a /my_lib mount written by hand is not doubled') { assert_equal '-d /my_lib=/x', conf(isolate_options: {digital: '-d /my_lib=/x'}).isolate_options_for('digital') }
test('digital without a jar path adds nothing') { assert_equal '', H.from_hash({}, builtin_checker_dir: '/c').isolate_options_for('digital') }
```

- [ ] **Step 3: Run both, expect failures.**
- [ ] **Step 4: Implement `CafeJudge::Error`, `CafeJudge::HostConfig`, `LegacyHost`.**
- [ ] **Step 5: Point `JudgeBase` at it.** `host_isolate_options(lang)` → `LegacyHost.config.isolate_options_for(lang)`; `host_compiler_options(lang)` → `…compiler_options_for(lang)`; `worker_limit(key, default)` → the two timeout readers. In `builtin_isolate_options` the `digital` line becomes `'-p -d /etc -d /tmp:rw'` (the `/my_lib` mount now comes from the host part). `isolate_options_by_lang('digital')` must return the same string as before for the unchanged SAMPLE config: add that assertion to `test/engine/isolate_options_test.rb`, written against the value computed before the change.
- [ ] **Step 6: `bin/rails test test/engine test/lib`**, then `bin/rails engine:replay AGAINST=tmp/replay/baseline-langs.json` → only exact / benign; append the ledger row.
- [ ] **Step 7: `bin/rails check`, commit** — `"engine: CafeJudge::HostConfig; sandbox options split into language and host parts"`

---

### Task 3: `Envelope` and `EnvelopeBuilder` (slice 0.1, second half)

**Files:**
- Create: `lib/cafe_judge/envelope.rb`, `lib/cafe_judge/envelope_schema.json`, `app/engine/envelope_builder.rb`
- Create tests: `test/lib/cafe_judge/envelope_test.rb`, `test/engine/envelope_builder_test.rb`
- Modify: `docs/superpowers/specs/2026-10-04-judge-worker-pool-design.md` (§6.3 example and one bullet: the three added fields, ruling 3)

**Interfaces:**
- Consumes: `IsolateRunner.kill_point_for`, `IsolateRunner.wall_limit_for`, `JudgeBase#builtin_isolate_options`, `#isolate_need_cg_by_lang`, `#compile_time_limit_by_lang`, `Problem#exec_filename`, `Compiler#get_submission_filename` logic (copied into the builder: `problem.submission_filename`, else `language.default_submission_filename`; a `with_managers` problem with no submission filename raises `GraderError "Manager Error: no submission filename"` as today).
- Produces:
  - `EnvelopeBuilder.new(submission, dataset, testcases: nil, files: false, digest: EnvelopeBuilder::BLOB_SHA256).build → Hash` (string keys, JSON-serialisable). `testcases:` limits the list (the legacy evaluate job passes one); `files: true` adds `dataset.files` and each testcase's `input` / `answer` as `{sha256, bytes}` using `digest.call(blob)`; `BLOB_SHA256` computes the SHA-256 by reading the blob. With `files: false` those keys are absent. No `job` section fields other than `kind: "grade"`, `shadow: false`, `requires` and `cost` (the job id, attempt and lease belong to phase 1).
  - `requires`: `["lang:<name>"]`, plus `"cg"` when the language needs it, `"postgres"` for the `postgres` language, `"net"` when `dataset.network_access`.
  - `CafeJudge::Envelope.new(hash)`; `CafeJudge::Envelope.validate!(hash, files: false)` raises `CafeJudge::Envelope::Invalid` (message lists the schema errors); uses `envelope_schema.json` through the `json-schema` gem when it is loadable, and a required-keys check otherwise (the agent has no such gem in phase 0).
  - Readers: `#submission` (`id`, `language`, `source_bytes` → the exact stored bytes, decoded from base64 when `encoding` says so, `source_filename`), `#language` (`name`, `pretty_name`, `exec_filename`, `need_cg`, `isolate_options`, `compile_timeout_s`, `compile_wall_s`), `#dataset` (`id`, `problem_id`, `problem_name`, `time_limit`, `cpu_kill_s`, `wall_limit_s`, `memory_limit`, `network_access`, `evaluation_type`, `score_type`, `compilation_type`, `with_managers?`, `main_filename`, `initializer_filename`, `testcases`), each testcase (`id`, `num`, `code_name`, `group`, `weight`, `dir_name`), `#requires`, `#to_h`.
  - `dir_name` = `code_name` unless it is nil or empty, else `num.to_s` (as `Testcase#get_name_for_dir`).

- [ ] **Step 1: `envelope_builder_test.rb`** — against the fixtures `submissions(:add1_by_admin)` and its problem's live dataset:

```ruby
test 'the default form has the spec fields and no file sections' do
  e = EnvelopeBuilder.new(@sub, @ds).build
  assert_equal 1, e['protocol']
  assert_equal @sub.id, e.dig('submission', 'id')
  assert_equal @sub.source, CafeJudge::Envelope.new(e).submission.source_bytes
  assert_equal @ds.testcases.count, e.dig('dataset', 'testcases').size
  refute e['dataset'].key?('files')
  assert_nothing_raised { CafeJudge::Envelope.validate!(e) }
  assert_nothing_raised { JSON.generate(e) }
end
test 'timing fields follow the rule of rev 2342' do
  @ds.update_columns(time_limit: 0.5)
  d = EnvelopeBuilder.new(@sub, @ds).build['dataset']
  assert_in_delta 0.7, d['cpu_kill_s'], 1e-9
  assert_in_delta 2.0, d['wall_limit_s'], 1e-9
end
test 'compile limits: 10 s CPU and 21 s wall, Go 30 and 61' do … end
test 'language options are language-level only: no host mount, no /my_lib' do
  with_worker_conf(isolate_options: {java: '-d /etc/java-21-openjdk'}) do
    assert_equal '-p -d /etc/alternatives', builder_for_language('java').build.dig('language', 'isolate_options')
  end
  refute_includes builder_for_language('digital').build.dig('language', 'isolate_options'), '/my_lib'
end
test 'requires: language, cg, postgres, net' do … net only when network_access … end
test 'a source that is not valid UTF-8 travels as base64 and comes back byte-identical' do
  @sub.update_columns(source: "int main(){}\xFF\xFE".b)
  e = EnvelopeBuilder.new(@sub.reload, @ds).build
  assert_equal 'base64', e.dig('submission', 'source', 'encoding')
  assert_nothing_raised { JSON.generate(e) }
  assert_equal @sub.source.b, CafeJudge::Envelope.new(JSON.parse(JSON.generate(e))).submission.source_bytes.b
end
test 'archive and text languages build an envelope' do … end
test 'testcases: limits the list' do … end
test 'files: true names every file by SHA-256 and size' do
  e = EnvelopeBuilder.new(@sub, @ds, files: true, digest: ->(blob) { "h#{blob.id}" }).build
  tc = e.dig('dataset', 'testcases').first
  assert_match(/\Ah\d+\z/, tc.dig('input', 'sha256'))
  assert_kind_of Integer, tc.dig('input', 'bytes')
  assert_nothing_raised { CafeJudge::Envelope.validate!(e, files: true) }
end
test 'a with_managers problem without a submission filename raises the grader error of today' do … end
```

- [ ] **Step 2: `envelope_test.rb`** — on a hand-written hash: every reader; `dir_name` for `code_name` `"a b"`, `""`, `nil`; `validate!` rejects a missing `dataset.time_limit` and an unknown `evaluation_type`; `with_managers?`.
- [ ] **Step 3: Run, expect failures.**
- [ ] **Step 4: Write `envelope_schema.json`** (draft-07): the structure of spec §6.3 plus the three fields of ruling 3; `job.id`, `job.attempt`, `job.lease`, `server` optional (phase 1 makes them required on the wire); `dataset.files` and testcase `input` / `answer` required only in the `files` variant (a second schema object under `definitions`, selected by `validate!(…, files: true)`).
- [ ] **Step 5: Implement `Envelope` and `EnvelopeBuilder`.**
- [ ] **Step 6: Spec §6.3**: add the three fields to the JSON example and one bullet naming them and why.
- [ ] **Step 7: `bin/rails check`, commit** — `"engine: envelope reader, schema and builder"` (no replay needed: nothing on the grading path uses it yet; say so in the ledger row).

---

### Task 4: Sandbox runner, workspace and result types in the library (slice 0.2, groundwork)

**Files:**
- Create: `lib/cafe_judge/box_paths.rb`, `workspace.rb`, `isolate.rb`, `bounded_run.rb`, `results.rb`, `result_sink.rb`
- Create tests: `test/lib/cafe_judge/isolate_test.rb`, `test/lib/cafe_judge/bounded_run_test.rb`
- Modify: `app/engine/isolate_runner.rb`, `app/engine/judge_base.rb`, `app/engine/engine_response.rb`

**Interfaces:**
- Produces:
  - `CafeJudge::BoxPaths`: `BIN = Pathname('/mybin')`, `SOURCE`, `SOURCE_MANAGER`, `INPUT`, `OUTPUT`, `DATA`, `INPUT_FILE = INPUT + 'input.txt'`, `STDOUT_FILE = OUTPUT + 'stdout.txt'`.
  - `CafeJudge::TestcasePaths = Struct(:input_dir, :input_file, :answer_file, :case_dir, :output_dir, :output_file, :meta_file, :stderr_file, keyword_init: true)`.
  - `CafeJudge::Workspace = Struct(:source_dir, :manager_dir, :compile_dir, :compile_result_dir, :run_bin_dir, :data_dir, :checker_file, :problem_dir, :init_dir, :init_file, :init_config_file, :init_work_dir, :testcases, keyword_init: true)`; `testcases` is `Hash{testcase_id => TestcasePaths}`.
  - `CafeJudge::Isolate.new(path:, box_id:, log: nil)`; `#setup(cg = false)`, `#run(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024, isolate_args: [], meta: 'meta.json', cg: false) → [out, err, status, meta_hash]`, `#cleanup(cg = false)`, `#command_for(prog, **same) → String`; `Isolate::EXTRA_TIME = 0.2`, `.wall_limit_for(t)`, `.kill_point_for(t, extra = EXTRA_TIME)`, `.parse_meta(file)`. `cpu_kill: nil` means `kill_point_for(time_limit)`, `wall_limit: nil` means `wall_limit_for(time_limit)`. The command string is character-for-character what `IsolateRunner#run_isolate` builds today.
  - `CafeJudge::BoundedRun.call(argv, timeout:) → [out, err, status, timed_out]` (body moved from `JudgeBase#run_bounded`).
  - `CafeJudge::CompileResult = Struct(:ok, :message, :elapsed_ms, keyword_init: true)`; `CafeJudge::TestcaseResult = Struct(:testcase_id, :isolate_status, :fields, :cpu_ms, :wall_ms, keyword_init: true)` where `fields` is exactly the Hash today's `Evaluator#evaluate` passes to `Evaluation#update` (keys among `time, memory, isolate_message, result, score, result_text`); `CafeJudge::CheckerResult` = today's `EngineResponse::CheckerResult` moved (uses `BigDecimal('1')`, not `1.to_d` from ActiveSupport — `bigdecimal/util` gives `to_d` on Integer and String, which is allowed).
  - `CafeJudge::ResultSink` (module; `compiled(result)`, `testcase(result)`, `done(summary)`, `failed(error)` each raise `NotImplementedError`); `CafeJudge::RecordingSink` includes it and appends `[name, arg]` to `#calls`.
  - `log` everywhere in the library is `nil` or a callable `->(message, severity = Logger::INFO)`.

- [ ] **Step 1: `isolate_test.rb`** — `command_for` on fixed arguments equals the literal string the old code produces (write the expected string by running the old `run_isolate` logic by hand for: defaults; `time_limit: 0.5`; `cg: true, mem_limit: 256`; `cpu_kill: 1.2, wall_limit: 3.0`; one input and one output mount; `meta: nil`). `parse_meta` on a sample meta file gives `exitcode` Integer, `status` / `message` stripped strings, `time` BigDecimal. `kill_point_for(1) == 1.2`, `wall_limit_for(0.5) == 2.0`.
- [ ] **Step 2: `bounded_run_test.rb`** — move the cases of `test/engine/run_bounded_test.rb` that test the mechanism (quick command, timeout kills the group, a forked child holding the pipe); keep that file's cases that test the worker.yml limits where they are.
- [ ] **Step 3: Run, expect failures; implement.**
- [ ] **Step 4: Delegate from the app.** `IsolateRunner#setup_isolate / run_isolate / cleanup_isolate / parse_meta` call a `CafeJudge::Isolate` held in `@isolate` (built with `LegacyHost.config.isolate_path`, `@box_id`, `method(:judge_log)`), `run_isolate(extra_time:)` maps to `cpu_kill:`; `IsolateRunner::EXTRA_TIME`, `.wall_limit_for`, `.kill_point_for` forward to the library. `JudgeBase#run_bounded` forwards to `BoundedRun.call`. `EngineResponse::CheckerResult = CafeJudge::CheckerResult`. `JudgeBase`'s in-box path instance variables are set from `BoxPaths`.
- [ ] **Step 5:** `bin/rails test test/engine test/lib` unchanged and green; `engine:replay AGAINST=…baseline-langs.json` → exact / benign; ledger row.
- [ ] **Step 6: `bin/rails check`, commit** — `"engine: isolate runner, bounded run, workspace and result types in lib/cafe_judge"`

---

### Task 5: Compile through the library (slice 0.2)

**Files:**
- Create: `lib/cafe_judge/compiler.rb`, `lib/cafe_judge/compiler/{blank,c,cpp,digital,go,haskell,java,pascal,php,postgres,python,ruby,rust}.rb` (moved with `hg mv` from `app/engine/compiler/`), `app/engine/active_record_sink.rb`
- Create tests: `test/lib/cafe_judge/compiler_test.rb`, `test/engine/active_record_sink_test.rb`
- Modify: `app/engine/compiler.rb`, `app/engine/judge_base.rb` (add `library_workspace`), `app/engine/grader.rb` (only if a call site needs it), `app/engine/lang_check.rb`, tests `test/engine/compiler_configured_test.rb`, `test/engine/lang_check_test.rb`, `test/engine/engine_smoke_test.rb`

**Interfaces:**
- Consumes: Task 2–4 types.
- Produces:
  - `CafeJudge::Compiler.for(language_name) → Class`; raises `CafeJudge::Error.new("Unsupported language (<name>)")` for an unknown name. `archive` and `text` → `Compiler::Blank`.
  - `CafeJudge::Compiler::COMPILER_PATH_KEYS` (moved).
  - `CafeJudge::Compiler#initialize(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil)` (`isolate:` lets a test or LangCheck pass its own `CafeJudge::Isolate`).
  - `#ensure_configured!` — today's `ensure_compiler_configured` texts, raising `CafeJudge::Error` with `message_for_user`.
  - `#compile → CafeJudge::CompileResult` — validate, `ensure_configured!`, box setup, write the source (`envelope.submission.source_bytes`, binary write) to `workspace.source_dir + source_filename`, `pre_compile`, the sandbox run, `check_compile_result`, `post_compile` on success (a raise inside it becomes `CafeJudge::Error "Error during post_compile … msg = …"`), box cleanup in `ensure`. `message` is the compiler's stdout on success and stderr on failure, not truncated (the sink truncates to 15,000 as today).
  - `#compile_in_sandbox(need_cg) → [out, err, status, meta]` (public; LangCheck calls it).
  - Subclass hooks keep their names: `build_compile_command(isolate_source, isolate_bin)`, `pre_compile`, `post_compile`, `check_compile_result(out, err, status, meta)`. Inside them: `Rails.configuration.worker[:compiler][:x]` → `@host.compiler(:x)`; `@sub.source` → `@envelope.submission.source_bytes`; `@sub.problem.with_managers?` → `@envelope.dataset.with_managers?`; `@working_dataset.main_filename` → `@envelope.dataset.main_filename`; `@sub.problem.exec_filename(@sub.language)` → `@envelope.language.exec_filename`; `host_compiler_options('pas')` → `@host.compiler_options_for('pas')`; directory instance variables → `@workspace` fields and `BoxPaths`. The sandbox options of a compile are `%w[-p -E PATH]` + `envelope.language.isolate_options` + `host.isolate_options_for(name)` (blank parts dropped), time limit `envelope.language.compile_timeout_s`.
  - `JudgeBase#library_workspace(testcase = nil) → CafeJudge::Workspace` — built from the instance variables the `prepare_*` methods set today, so every path is the one in use now (`manager_dir` is the dataset's `source_manager`, the value `@manager_path` has after `prepare_worker_dataset`). With a testcase, `testcases` holds that one.
  - `ActiveRecordSink.new(submission)`; `#compiled(result)` — today's two `@sub.update(...)` calls of `Compiler#compile` (success: `status: :compilation_success, compiler_message:` truncated to 15,000; failure: also `points: 0, grader_comment: 'Compilation error', graded_at: Time.zone.now`); `#failed(error)` — raises `GraderError.new(error.message, submission_id: @sub.id, message_for_user: error.message_for_user, end_job: error.end_job, update_submission: error.update_submission)`.
  - App `Compiler#compile(submission, dataset, chain_id: nil) → EngineResponse::Result` keeps its signature and return values. Order inside: `validate` (dataset present), build the envelope (`EnvelopeBuilder.new(sub, dataset, testcases: []).build`), `prepare_submission_directory`, `prepare_worker_dataset(dataset, :all)`, library compile (a `CafeJudge::Error` goes to `sink.failed`), `superseded?` check, `upload_compiled_files` on success, `sink.compiled`. `Compiler.get_compiler(sub)` returns `Compiler` after `CafeJudge::Compiler.for(sub.language.name)` (an unknown language raises `GraderError "Unsupported language (…)"` with `submission_id`, as today).
  - `LangCheck` builds an envelope by hand (`CafeJudge::Envelope.new(...)` from its `PROGRAMS` table) and a temporary `Workspace`, and calls `CafeJudge::Compiler#compile_in_sandbox` / `check_compile_result` / `post_compile`; its run half still uses the app `Evaluator` until Task 7. `LangCheck::Sub`, `Lang` and the compile part of `Standalone` go away.

- [ ] **Step 1: `compiler_test.rb`** (no real sandbox: a fake isolate object records `run` calls and returns canned results)

```ruby
test 'cpp: the compile command and sandbox options' do
  c = compiler_for('cpp', host: host(compilers: {cpp: '/usr/bin/g++'}))
  c.compile
  call = @isolate.runs.first
  assert_match %r{\A/usr/bin/g\+\+ -o /mybin/a\.out -iquote /source -iquote /source_manager -DEVAL -std=gnu\+\+17 -O2 -pipe -s -static /source/main\.cpp}, call.prog
  assert_equal %w[-p -E PATH], call.isolate_args.first(3)
  assert_equal 10, call.time_limit
end
test 'java: host mount follows the language options' do
  c = compiler_for('java', source: 'public class A {}', host: host(compilers: {javac: '/usr/bin/javac'}, isolate_options: {java: '-d /etc/java-21-openjdk'}))
  c.compile
  assert_equal ['-p', '-E', 'PATH', '-p -d /etc/alternatives', '-d /etc/java-21-openjdk'], @isolate.runs.first.isolate_args
end
test 'pascal: the host compiler option is on the command line' do … end
test 'go compiles with 30 s' do … end
test 'the source file on disk is byte-identical, also for non-UTF-8 bytes' do … end
test 'exit code 0 is ok with stdout as message; non-zero is not ok with stderr' do … end
test 'no compiler path: an error that names the worker.yml key, with a message for the student' do
  err = assert_raises(CafeJudge::Error) { compiler_for('php', host: host(compilers: {})).compile }
  assert_match(/No compiler for php on this judge host: worker.yml has no `compiler: php:` path/, err.message)
  assert_match(/The grader is not set up for/, err.message_for_user)
  assert_empty @isolate.runs
end
test 'java without a public class raises' do … end
test 'the box is cleaned up when the sandbox run raises' do … end
test 'unknown language' do assert_raises(CafeJudge::Error) { CafeJudge::Compiler.for('brainfuck') } end
test 'every language of COMPILER_PATH_KEYS has a class' do … end
```
- [ ] **Step 2: `active_record_sink_test.rb`** — `compiled(ok)` and `compiled(not ok)` set exactly the columns listed above (a 20,000-character message is stored as 15,000); `failed` raises a `GraderError` carrying the four attributes.
- [ ] **Step 3: Run, expect failures.**
- [ ] **Step 4: Move the language classes** with `hg mv`, then edit as the substitution list above says. Do not change a command string.
- [ ] **Step 5: Implement the base class, `library_workspace`, `ActiveRecordSink`, the app adapter, LangCheck's compile half.**
- [ ] **Step 6: Update the three existing tests** so they install their fakes on the new seams; every existing assertion stays.
- [ ] **Step 7: Real sandbox.** `bin/rails engine:langcheck BOX=99` gives the same pass / fail list as before the task (record both lists in the ledger); `bin/rails engine:smoke SUB=<a C++ submission whose files are local> BOX=99` unchanged grade; `engine:replay AGAINST=…baseline-langs.json` → exact / benign; ledger row.
- [ ] **Step 8: `bin/rails check`, commit** — `"engine: compile through lib/cafe_judge"`

---

### Task 6: Host tools on the library (slice 0.2, the tools)

**Files:**
- Move (`hg mv`) and edit: `app/engine/sandbox_detect.rb` → `lib/cafe_judge/sandbox_detect.rb`, `app/engine/worker_config_patch.rb` → `lib/cafe_judge/worker_config_patch.rb`; their tests → `test/lib/cafe_judge/`
- Modify: `lib/tasks/engine.rake`, `app/engine/lang_check.rb` (references)

**Interfaces:**
- Produces: `CafeJudge::SandboxDetect.new(compilers:, visible: VISIBLE, …)` — same keyword arguments as today but `compilers:` has no default (the rake task passes `LegacyHost.config`'s); `#problems(effective:, host:, compiler:)` with no defaults. `CafeJudge::WorkerConfigPatch.apply(text, language, value, section: 'isolate_options')` unchanged. `SandboxDetect` gets the language-level options it compares against from a constructor argument `builtin: ->(language_name) { String }` (the rake task passes `JudgeBase`'s method until Task 11 gives `LanguageProfile`).

- [ ] **Step 1:** Move the files and tests; replace the `Rails.configuration.worker` defaults by required arguments; fix every caller (`engine:detect`, `engine:langcheck`).
- [ ] **Step 2:** `bin/rails test test/lib test/engine`; `bin/rails engine:detect` prints the same text as before the task on this machine (diff the two outputs; record "identical" in the ledger).
- [ ] **Step 3: `bin/rails check`, commit** — `"engine: detect and config-patch tools in lib/cafe_judge"`

---

### Task 7: Run and check through the library (slice 0.3, first part)

**Files:**
- Create: `lib/cafe_judge/evaluator.rb`, `lib/cafe_judge/checker.rb`; move `app/engine/sandbox_network.rb` → `lib/cafe_judge/sandbox_network.rb`, `app/engine/lang_check.rb` → `lib/cafe_judge/lang_check.rb` (tests move with them)
- Create tests: `test/lib/cafe_judge/evaluator_test.rb`, `test/lib/cafe_judge/checker_test.rb`
- Modify: `app/engine/evaluator.rb`, `app/engine/checker.rb`, `app/engine/active_record_sink.rb`, `app/engine/grader.rb` (`SandboxNetwork` call sites), `lib/tasks/engine.rake`, tests `test/engine/evaluator_checker_flow_test.rb`, `test/engine/checker_command_test.rb`, `test/engine/testcase_output_lifecycle_test.rb`, `test/engine/isolate_time_limits_test.rb`, `test/engine/sandbox_network_test.rb`

**Interfaces:**
- Produces:
  - `CafeJudge::SandboxNetwork` — the module as it is, with every `conf = Rails.configuration.worker` default removed: its public methods take `host` (a `HostConfig`; they read `host.sandbox_network`, `host.isolate_path`, `host.isolate_options_for`). `gate_proven?(box_id:, host:)`. The 60-second reuse and the "never reuse a failure" rule are unchanged. App call sites pass `LegacyHost.config`.
  - `CafeJudge::Checker.new(envelope:, host:, workspace:, log: nil)`; `#check(testcase) → CafeJudge::CheckerResult` — today's `Checker#process` without the directory preparation: required-file check, `check_command`, `BoundedRun.call` with `host.checker_timeout`, `process_result`. `#check_command(evaluation_type, input_file, output_file, ans_file) → Array<String>` and the `process_result*` methods keep their bodies; the two built-in programs come from `host.builtin_checker_dir`; a missing checker file raises `CafeJudge::Error "Checker file does not exists"`.
  - `CafeJudge::Evaluator.new(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil, network_gate: CafeJudge::SandboxNetwork)`; `#run_testcase(testcase) → CafeJudge::TestcaseResult`; `#run_isolate_args(network: false) → Array` (today's method; language from the envelope, host options appended after the language's, `--share-net` added once).
    - A network dataset whose gate is not proven raises `CafeJudge::Error` with today's two texts and `failure_class: :net_gate_missing`, before the box is set up.
    - Time and memory limits go to isolate as given: `time_limit: dataset.time_limit, cpu_kill: dataset.cpu_kill_s, wall_limit: dataset.wall_limit_s, mem_limit: dataset.memory_limit`.
    - `fields` per isolate status is exactly today's `attrs` (SG and RE: `time, memory, isolate_message, result: :crash`; TO: those with `result: :time_limit` and `result_text` = the wall-clock note or nil, the wall time when the wall clock killed; XX: `isolate_message, result: :grader_error` only; other status: `result: :unknown_error`; clean exit: `time, memory, result, score, result_text` from the checker, `result_text` cut to 250 characters with the same ellipsis rule as `String#truncate(250)`). `score` is the checker's raw score; clamping stays in the sink.
    - `isolate_status` is the meta status (`nil` for a clean exit); `cpu_ms`, `wall_ms` from meta.
    - The stale-output removal, the post-run `chmod 0666` of the output and writing isolate's stderr to `stderr_file` are in the library.
  - `ActiveRecordSink#testcase(result)` — today's `find_by || create_or_find_by!` then `update(fields)` with `score` passed through today's `normalize_score_for_storage` (moved here with its two helpers; the dataset comes from the sink's constructor: `ActiveRecordSink.new(submission, dataset: nil)`).
  - App `Evaluator#execute(sub, testcase, chain_id: nil) → EngineResponse::Result` keeps its signature. Inside: envelope with `testcases: [testcase]`, the `prepare_*` calls of today (including `prepare_executable`, which stays in the adapter: it is the legacy download of the binary), library `run_testcase`, `superseded?`, `sink.testcase`. `Evaluator#run_isolate_args(language_name, network: false)` stays as a forwarder for one release if anything outside still calls it; otherwise delete it.
  - App `Checker` keeps only what tests or other code still call; `Checker.get_checker` returns `Checker`.
  - `CafeJudge::LangCheck.new(host:, box_id: 99, …)` — both halves on the library.

- [ ] **Step 1: `checker_test.rb`** — the cases of `test/engine/checker_command_test.rb` on the library class (each evaluation type's argv; a checker file name with a space and parentheses), plus: `default` with real `diff` on two temp files (correct, wrong); a custom checker script that sleeps past a 1-second `checker_timeout` → `result: :grader_error`, comment `(cafe-checker) checker timed out after 1 s`; custom checker exit 1 → comment starts `ERROR IN CHECKER!!!`; `custom_cafe` malformed output; `custom_testlib_raw` score `-3.5`.
- [ ] **Step 2: `evaluator_test.rb`** (fake isolate that writes the output file and returns a canned meta)

```ruby
test 'clean exit, correct output' do
  r = evaluator(stdout: "3\n", answer: "3\n").run_testcase(@tc)
  assert_nil r.isolate_status
  assert_equal :correct, r.fields[:result]
  assert_equal %i[memory result result_text score time], r.fields.keys.sort
end
test 'the limits go to isolate as the envelope gives them' do
  evaluator(time_limit: 0.5, cpu_kill_s: 0.7, wall_limit_s: 2.0, memory_limit: 64).run_testcase(@tc)
  run = @isolate.runs.first
  assert_equal [0.5, 0.7, 2.0, 64], [run.time_limit, run.cpu_kill, run.wall_limit, run.mem_limit]
end
test 'XX is a testcase result, with only the message and grader_error' do
  r = evaluator(meta: {'status' => 'XX', 'message' => 'box broke'}).run_testcase(@tc)
  assert_equal 'XX', r.isolate_status
  assert_equal({isolate_message: 'box broke', result: :grader_error}, r.fields)
end
test 'TO by wall clock stores the wall time and the note' do … end
test 'TO by CPU has no note' do … end
test 'SG and RE are crashes' do … end
test 'a network dataset adds --share-net once, at run only' do … end
test 'postgres already has --share-net: not added twice' do … end
test 'a network dataset with an unproven gate raises before the box is set up' do
  ev = evaluator(network_access: true, network_gate: gate(proven: false))
  err = assert_raises(CafeJudge::Error) { ev.run_testcase(@tc) }
  assert_equal :net_gate_missing, err.failure_class
  assert_match(/does not allow network access for submissions/, err.message)
  assert_equal 'The grader is not set up for problems that need network access. Please tell the staff.', err.message_for_user
  assert_equal 0, @isolate.setups
end
test 'a stale output file from an earlier run is removed before the run' do … end
test 'the checker comment is cut to 250 characters' do … end
```
- [ ] **Step 3: Run, expect failures; implement** the two library classes, the sink method, the adapters, the `SandboxNetwork` and `LangCheck` moves.
- [ ] **Step 4: Update the existing engine tests** to the new seams, keeping every assertion. `evaluator_checker_flow_test.rb` must still run the real `diff` on the real directory layout through the app `Evaluator`.
- [ ] **Step 5: Real sandbox.** `engine:langcheck BOX=99` same list as Task 5; `bin/rails engine:netgate CHECK=1` same answer as before the task on this machine; `engine:replay AGAINST=tmp/replay/baseline-langs.json` and `AGAINST=tmp/replay/baseline-checkers.json` → exact / benign; ledger rows.
- [ ] **Step 6: The network run path on the real sandbox** (the replay skips network datasets on purpose). Manual check, needs the gate rule of the gate plan's Task 7 installed on this machine (a sudo step dae types; if the rule is not installed, record "not run here" in the ledger and list it under "to check on the judge hosts"): flag one local dataset as a network dataset, list one address, `engine:smoke` it, confirm the run lines of the judge log carry `--share-net` and the compile line does not, revert the flag.
- [ ] **Step 7: `bin/rails check`, commit** — `"engine: run and check through lib/cafe_judge; network gate and langcheck on HostConfig"`

---

### Task 8: Checker census (slice 0.3, measurement)

No code. Its results decide two values Task 9 uses.

- [ ] **Step 1: On the local prod copy**, list every dataset with an uploaded checker (`evaluation_type` in `custom_cafe`, `custom_testlib`, `custom_testlib_raw`, `cms_comparator`) and every dataset with an initializer. For each checker and initializer file that is present locally, record: the first two bytes (`#!` or ELF), the interpreter line when it is a script, static or dynamic for an ELF (`file`), and size. Table in the ledger: counts per kind, and the list of interpreters with counts. No file names of people; problem ids are fine.
- [ ] **Step 2: The other servers.** `doc/decisions.md` (2026-08 census) shows the read-only query used then. Running it on the fleet is a read-only ssh step: do it if the ssh agent is loaded, otherwise write the exact commands into the ledger under "for dae to run" and continue with the local numbers.
- [ ] **Step 3: Decide from the table** which interpreters a checker box must see. Those under isolate's default mounts (`/usr`, `/bin`, `/lib`) need nothing. For each one outside (an rvm Ruby is the likely case), the mount goes in `worker.yml` under `isolate_options: checker:` and `isolate_options: initializer:`; Task 9 teaches `engine:detect` to propose it.
- [ ] **Step 4: Commit the ledger** — `"plan ledger: checker census"`

---

### Task 9: Uploaded checkers inside isolate (slice 0.3, the sandboxed checker)

**Files:**
- Modify: `lib/cafe_judge/checker.rb`, `lib/cafe_judge/evaluator.rb`, `lib/cafe_judge/sandbox_detect.rb`, `lib/cafe_judge/lang_check.rb`, `lib/tasks/engine.rake`, `config/worker.yml.SAMPLE`, `CHANGELOG.md`
- Tests: `test/lib/cafe_judge/checker_test.rb`, `test/lib/cafe_judge/sandbox_detect_test.rb`, `test/lib/cafe_judge/lang_check_test.rb`

**Interfaces:**
- Produces:
  - `CafeJudge::Checker::UPLOADED_TYPES = %w[custom_cafe custom_testlib custom_testlib_raw cms_comparator]`.
  - `CafeJudge::Checker.new(…, isolate: nil)`; `#check(testcase)` runs an uploaded type inside the box when `host.checker_sandbox?` and an `isolate` was given, otherwise as Task 7.
  - In the box: the directory that holds the testcase's `input/` and answer file is mounted read-only at `/cj/tc`, the output directory read-only at `/cj/out`, the checker's directory read-only at `/cj/checker`, a new empty directory `<case_dir>/check` read-write at `/cj/result`. The argv is today's with host paths replaced by in-box paths. Options: `-p -E PATH`, the host's `isolate_options_for('checker')`, `-o /cj/result/out.txt -r /cj/result/err.txt`, `-f 50000`, no network; `time_limit` and `wall_limit` = `host.checker_timeout`, `cpu_kill` = the same, `mem_limit` = `host.checker_memory_mb`, `cg: false`. The whole isolate call is wrapped in `BoundedRun` with `checker_timeout + 10`.
  - Mapping of the outcome: meta status `TO`, or the outer bound → `grader_error`, comment `(cafe-checker) checker timed out after N s` (today's text); `XX` → `grader_error`, comment `(cafe-checker) sandbox failed: <message>`; otherwise `process_result` with the exit code from meta and the two captured files (the "ERROR IN CHECKER!!!" comment ends `-- status -- exit <code>`).
  - The evaluator calls the checker after its own run's box is cleaned; the checker sets the box up and cleans it in `ensure`.
  - `SandboxDetect` proposes `isolate_options: checker:` and `initializer:` mounts for the Ruby and Python interpreters of `compilers` when they are outside the default-visible directories (reuse `visible?` / `mount_for`).
  - `LangCheck` gains two pseudo-languages `checker:ruby` and `checker:python` (a three-line script checker run in the checker box), reported like a language, `not_configured` when the host has no such interpreter.
  - `worker.yml.SAMPLE`: commented lines for `checker_sandbox: false` ("one release only: falls back to running uploaded checkers outside the sandbox") and `limits: checker_memory_mb`.

- [ ] **Step 1: Tests** (fake isolate that executes the argv on the host with `/cj/...` paths mapped back, so the real script runs)

```ruby
test 'an uploaded checker runs in the box with read-only inputs' do
  result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n").check(@tc)
  assert_equal :correct, result.result
  run = @isolate.runs.first
  assert_equal %w[/cj/checker/checker /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt], run.prog.shellsplit
  assert_equal %w[/cj/result], run.output.keys.map(&:to_s)
  refute_includes run.isolate_args.join(' '), '--share-net'
  assert_equal [30, 30, 2048], [run.wall_limit, run.time_limit, run.mem_limit]
end
test 'cms_comparator keeps its argument order in the box' do … /cj/tc/input/input.txt /cj/tc/answer.txt /cj/out/stdout.txt … end
test 'custom_cafe passes language, testcase number and 10' do … end
test 'a checker file name with a space is one argument' do … end
test 'TO in the box is the timeout comment of today' do … end
test 'XX in the box is a grader_error on this testcase, not a raise' do … end
test 'exit 3 gives ERROR IN CHECKER with the exit code' do … end
test 'built-in types never use the box' do
  sandboxed_checker('default').check(@tc); assert_empty @isolate.runs
end
test 'checker_sandbox: false runs outside as before' do … assert_empty @isolate.runs … end
test 'the host mount for the checker box is appended' do … isolate_options: {checker: '-d /opt/ruby'} … end
```
- [ ] **Step 2: Run, expect failures; implement.**
- [ ] **Step 3: Real sandbox, the full test of handoff §4.**
  1. `bin/rails engine:langcheck BOX=99` → the two checker rows pass (or are `not_configured` with the reason).
  2. `bin/rails engine:replay AGAINST=tmp/replay/baseline-checkers.json BOX=99` → only exact / benign for every dataset of an uploaded type. The ledger gets one row per evaluation type: datasets, submissions, exact, benign, mismatch.
  3. Any mismatch: find the cause with `engine:smoke` on that submission (checker needs an interpreter, writes outside `/tmp`, reads its own directory…), fix the sandbox options or record the dataset as needing `isolate_options: checker:`, and rerun. A dataset that cannot pass is a stop: report it.
  4. Set `checker_sandbox: false` in the clone's `worker.yml`, rerun one dataset → exact, and the judge log shows the checker command without isolate. Remove the line.
- [ ] **Step 4: `CHANGELOG.md`** `### Security`: uploaded checkers run inside the sandbox; `### Changed`: the `checker_sandbox: false` fallback and `engine:detect` / `engine:langcheck` additions.
- [ ] **Step 5: `bin/rails check`, commit** — `"engine: uploaded checkers run inside isolate, with a one-release fallback switch"`

---

### Task 10: Dataset initializers inside isolate (slice 0.3, last part)

**Files:**
- Create: `lib/cafe_judge/initializer_run.rb`, `test/lib/cafe_judge/initializer_run_test.rb`
- Modify: `app/engine/judge_base.rb` (`run_initializer`), `lib/cafe_judge/sandbox_network.rb`, `lib/tasks/engine.rake` (the netgate notice), `CHANGELOG.md`

**Interfaces:**
- Produces:
  - `CafeJudge::SandboxNetwork.box_can_connect?(box_id:, host:, address:, port:) → Boolean` — a sandboxed `bash` with `--share-net` opens `/dev/tcp/<address>/<port>` (the technique the gate's probe uses), 5-second wall limit.
  - `CafeJudge::InitializerRun.new(envelope:, host:, workspace:, box_id:, log: nil, isolate: nil, network: CafeJudge::SandboxNetwork)`; `#run → nil`; raises `CafeJudge::Error`:
    - timeout → `"dataset initializer timed out after N s"` (today's text), `failure_class: :initializer_failed`;
    - for a dataset of evaluation type `postgres`, when `network.box_can_connect?` to `127.0.0.1:5432` is false → `"This judge host's sandbox cannot reach PostgreSQL (127.0.0.1:5432): set `sandbox_network: postgres: true` in worker.yml and reinstall the firewall rule (bin/rails engine:netgate)"`, `message_for_user: "The grader is not set up for database problems. Please tell the staff."`, `failure_class: :initializer_failed`. Checked before the initializer runs.
  - In the box: `workspace.problem_dir` read-only at `/cj/problem`, `workspace.init_dir` read-only at `/cj/init`, `workspace.init_work_dir` read-write at `/cj/work`. Arguments as today (the JSON of testcase files, the config file, the work directory) with host paths replaced by in-box paths. Options: `-p -E PATH --share-net`, the host's `isolate_options_for('initializer')`; wall limit and CPU limit `host.initializer_timeout`; memory `host.checker_memory_mb`; outer `BoundedRun` with timeout + 10.
  - With `checker_sandbox: false` the initializer runs outside as today (the one switch covers both).
  - The exit status of the initializer is still not judged (today's behaviour: only a timeout fails it). Do not change that here; it is recorded in the ledger as an open point for phase 2.
  - `JudgeBase#run_initializer(dataset)` builds the envelope and workspace and calls `InitializerRun`; a `CafeJudge::Error` becomes the `GraderError` of today (raised inside the `WorkerDataset` transaction, so the row rolls back as now).

- [ ] **Step 1: Tests** — in-box argv and mounts; `--share-net` present; timeout text; the PostgreSQL pre-check raises with the two texts when `box_can_connect?` is false and is skipped for a non-postgres dataset; `checker_sandbox: false` → no isolate call; the JSON argument names `/cj/problem/<testcase id>/input/input.txt`.
- [ ] **Step 2: Run, expect failures; implement.**
- [ ] **Step 3: Real sandbox.** Needs PostgreSQL on the machine. If this machine has it: replay the PostgreSQL datasets of `baseline-checkers.json` after deleting their `worker_datasets` rows for worker 99 and their judge directories (so the initializer runs again) → exact / benign; then, with the gate rule installed and no `postgres: true`, one PostgreSQL submission gives the grading error above, and with `postgres: true` and the rule reinstalled it grades. If this machine has no PostgreSQL or no gate rule, record "not run here" in the ledger with the exact commands, under "to check on a judge host before the first deploy".
- [ ] **Step 4:** `engine:netgate`'s printed notice names the new error text for PostgreSQL datasets. `CHANGELOG.md` `### Security`: initializers run inside the sandbox.
- [ ] **Step 5: `bin/rails check`, commit** — `"engine: dataset initializers run inside isolate"`

---

### Task 11: `LanguageProfile` (slice 0.4)

**Files:**
- Create: `lib/cafe_judge/language_profile.rb`, `test/lib/cafe_judge/language_profile_test.rb`
- Modify: `app/engine/judge_base.rb`, `app/engine/envelope_builder.rb`, `app/models/problem.rb` (`exec_filename`), `lib/cafe_judge/compiler.rb`, `lib/cafe_judge/evaluator.rb`, `lib/cafe_judge/lang_check.rb`, `lib/tasks/engine.rake`, `test/engine/isolate_options_test.rb`

**Interfaces:**
- Produces: `CafeJudge::LanguageProfile.for(name) → LanguageProfile` (an unknown name gets the default profile); readers `name`, `exec_filename`, `need_cg`, `isolate_options`, `compile_time_limit`, `input_redirect`, `compiler_keys`, `compiler_class_name`; `LanguageProfile.names`. One frozen table holds every value that today sits in `Problem#exec_filename`, `JudgeBase#isolate_need_cg_by_lang`, `#builtin_isolate_options`, `#compile_time_limit_by_lang`, `#input_redirect_by_lang`, `Compiler::COMPILER_PATH_KEYS` and `Compiler.for`'s `case`. Those methods become one-line forwarders (their callers and tests stay); the comments that explain each value (OpenBLAS threads, GHC timer thread, Go open files and compile time) move to the table with their values.

- [ ] **Step 1: Test** — a table test written from the old methods before they change: for each of `cpp c python ruby java digital haskell php pas rust go postgres archive text` and one unknown name, the seven values equal what the old methods return (compute the expected values with the old code and write them as literals).
- [ ] **Step 2: Implement; make the old methods forward.**
- [ ] **Step 3:** `engine:replay AGAINST=…baseline-langs.json` → exact / benign; `engine:langcheck`, `engine:detect` unchanged output; ledger row.
- [ ] **Step 4: `bin/rails check`, commit** — `"engine: LanguageProfile holds the per-language constants"`

---

### Task 12: Close the phase

**Files:** the ledger, `doc/judge-worker-handoff-2026-10-04.md` (§1 status, §7 next thread), `CLAUDE.md` (Background Processing: two sentences on `lib/cafe_judge` and the adapters), `doc/backlog.md` (issue #42 entry: point at `LanguageProfile`)

- [ ] **Step 1:** Full `bin/rails check`; both replays once more on the final revision; `engine:langcheck`; `engine:smoke` on one submission per available language. Final rows in the ledger.
- [ ] **Step 2:** Ledger section "Not proven on this machine": every item recorded as "not run here" (languages without a compiler, datasets without local files, the gate checks, PostgreSQL), each with the command to run on a judge host. Section "Open points for later phases": the initializer's exit status; the whole-job driver; built-in checkers outside the box.
- [ ] **Step 3:** Handoff §1: phase 0 built, revs, not deployed; §7: the phase-1 planning message. Commit — `"judge pool phase 0: ledger closed, handoff updated"`
- [ ] **Step 4:** Give dae the review commands (`hg log -r <first>:<last> --template …`, `hg diff -r <base> -r . --stat`) and the list of what a deploy needs: `engine:detect WRITE=1` on each judge host (the checker and initializer mounts), `engine:langcheck`, `engine:smoke`, one custom-checker submission per host, and the freeze rule.
