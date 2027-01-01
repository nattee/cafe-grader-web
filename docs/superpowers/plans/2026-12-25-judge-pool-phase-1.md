# Judge Worker Pool, Phase 1 (judge API and the `grade` job on the server) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give every server the judge API v1 and the `grade` job kind, complete and tested, with the dial at 0 so that nothing a student or a legacy judge host sees changes.

**Architecture:** The `jobs` table stays the queue. A `grade` job is one submission against one dataset; its envelope is built once at enqueue and stored on the job row. Six endpoints under `/judge/v1/` (heartbeat, claim, files, progress, complete, release) are thin controllers over service objects in `app/services/judge_pool/`, each of which does its work in one transaction with the job row locked. The server owns every write: evaluation rows through the existing `ActiveRecordSink`, the score through arithmetic shared with the legacy `Scorer`. A one-minute sweep returns or converts jobs whose lease or ceiling has passed. No agent exists yet: the API is driven by tests (rswag for the wire contract, minitest for every transition of spec §7.8).

**Tech Stack:** Ruby 3.4.13, Rails 8.1 (`load_defaults 8.0`), MySQL 8 (`JSON` columns, `JSON_CONTAINS`, `FOR UPDATE SKIP LOCKED`), Solid Queue recurring tasks, Active Storage, rswag, minitest, HAML + Turbo for the Graders page.

**Spec:** `docs/superpowers/specs/2026-10-04-judge-worker-pool-design.md` (revision 3, approved 2026-12-03): §2 terms, §6 protocol, §7 server side (§7.8 is the transition table T1–T20), §10 security, §11 testing, §12 slices 1.1–1.7. Also `doc/judge-worker-handoff-2026-10-04.md` §1 and the phase-0 ledger's "Open points for later phases".

**Ledger:** `docs/superpowers/plans/2026-12-25-judge-pool-phase-1-ledger.md` (tracked; aggregate counts only). Each task that has a measurement or a replay appends it there in the task's own commit.

## Global Constraints

- **Inert at dial 0.** `judge.pool_share` and `judge.shadow_share` are seeded as 0. With both at 0 no `grade` job is ever created, and `bin/rails engine:replay AGAINST=tmp/replay/baseline-langs.json BOX=99` reports no mismatch, no structural change and no new error (timing within max(5, 4 % of records), the phase-0 gate). Run it after every task that touches `lib/cafe_judge/`, `app/engine/` or `Submission#add_judge_job` (Tasks 2, 4, 5, 8, 9, 13) and add the row to the ledger.
- **A legacy judge host may run this code before its web host has migrated.** Every line on the legacy grading path (`Job.take_oldest_waiting_job`, `Job#report`, `Job#chain_id`, `Job.chain_id_expression`, `Job.reclaim_orphaned!`, `Submission#add_judge_job`, the submission's final-status hook) must work on a database without the new tables and columns. The one guard is `Job.pool_schema?` (Task 4). Writing a timeline event from the legacy path never raises.
- **`lib/cafe_judge/` stays plain Ruby** (`test/lib/cafe_judge/plain_ruby_test.rb`).
- **Names from spec §2 only:** server, worker, agent, runner, job, kind, generation, envelope, snapshot, claim, attempt, lease, ceiling, capability, dial, shadow, quarantine, legacy path. "Shadow" in `Llm::SubmissionRepairAssist` is a different thing (a copy of a submission); leave it alone.
- **One transaction, job row locked** for every change of a `grade` job's state (spec §6.2 rule 1): `Job.transaction { job = Job.lock.find(id); … }`. No service changes a pool job outside such a block.
- **`JudgeRouting` and every `JudgePool::` service read the dial from the database, never from `GraderConfiguration.get`** (that cache is per process and only web requests refresh it).
- **Numbers from the spec, verbatim:** lease 120 s; heartbeat every 5 s; a worker is live when its last heartbeat is under 60 s old; ceiling stages: fetch 60 s + 1 s per MB, initializer 120 s, compile `compile_wall_s` + 10 s, wait 600 s, per testcase `wall_limit_s` + 5 s (+ 30 s when the dataset has its own checker), + 60 s per stage; three tries counted by `jobs.spent_attempts`, while `jobs.attempts` counts claims and only goes up (corrected during the build); exclusion lifted after 60 s; candidates `LIMIT 2 × max`; `poll_ms` 200; claim rate limit 20 per second; compiler message ≤ 15,000 characters; `result_text` ≤ 250; note ≤ 1 KB; agent log tail ≤ 8 KB; file retention 24 hours; sweep every minute; health line red when the sweep's last run is over 5 minutes old; a job no worker can take is listed after 5 minutes; dataset fault after three job faults of one class from three different jobs within 10 minutes; shadow rows kept 90 days.
- **New tables use `utf8mb4_0900_ai_ci`** (`test/schema_collation_test.rb`).
- **All commits on `master`**, explicit file names, behind `[ "$(hg log -r . --template '{activebookmark}')" = master ]`. Every commit message starts `judge pool phase 1:`. No push, no deploy.
- **Build in a throwaway clone** (`hg clone -u master`), `config/*.yml` copied from the main repo, `storage` symlinked, `tmp/replay/` baselines copied in. The hg helpers are in `.superpowers/sdd/hg-tools/`.
- **No personal data in the repo.** Tests use fixtures; the ledger holds counts only. `test/no_user_pii_in_repo_test.rb` passes before every commit.
- **`CHANGELOG.md`** `[Unreleased]` gets its bullet in the same commit for Tasks 1, 3, 5, 10, 12, 13, 14 (operator-facing). `bin/rails check` is green at the end of every task.
- **Graders page conventions** (CLAUDE.md): `.mi` icons, `button_to … form: {data: {turbo: true}}`, toast responses, links inside a turbo frame carry `data: {turbo: 'false'}`, cards spaced with `.mb-4`.

## Rulings made while planning (Claude's choices, for dae to check)

1. **Token digest is SHA-256, not BCrypt** (spec §7.7 says BCrypt). The token is 32 random bytes, so a slow hash protects nothing, and it would cost a BCrypt check on every progress request (several per second per worker); the bundle has no `bcrypt` gem. The token is `cjw_<worker id>_<43 url-safe characters>`, so the row is found by id and the digest compared in constant time.
2. **`blob_digests` and the 24-hour file retention come before routing** (Task 3; the spec lists them in slice 1.3 after 1.2). The stored envelope names files by SHA-256, so the digest table must exist before the first envelope is stored.
3. **A source is always inline in protocol 1.** Spec §6.3 switches to `source.sha256` above 256 KB, but a source is a text column, not a blob, and the model caps it at 1,000,000 bytes. The schema keeps `source.sha256` for a later version; the server never emits it.
4. **A submission whose envelope cannot be built goes to the legacy path**, whatever the dial says: a testcase with no attached input or answer file, an unusable file name, a manager problem with no submission filename. The legacy path already reports each of these to the student. This must be revisited before phase 4 retires the legacy path (ledger).
5. **At complete, "the set of testcases changed" (T7) is checked before "results are missing" (T6a).** In the spec's order a testcase deleted mid-job leaves a result the server cannot store, so complete would answer 422 three times and end in a grading error instead of starting a new generation.
6. **The server computes `max_runtime` and `peak_memory` from the evaluation rows**, as the legacy scorer does; the two numbers in the complete body are kept on the timeline only.
7. **The ceiling uses the default checker and initializer timeouts** (30 s, 120 s). The server cannot see a worker's `agent.yml`. Phase 2 makes `cafe-judge check` refuse larger values (ledger).
8. **`judge_job_events.event_type`** is the column for the wire field `type` (`type` is ActiveRecord's inheritance column). Events the server writes itself (`claimed`, `completed`, `failed`, `released`, `swept`, `converted`) have a NULL `seq`; the unique index `(job_id, attempt, seq)` then applies to the agent's events only, and the timeline orders by `id`.
9. **The claim rate limit is per web process** (Rails `rate_limit` with a memory store): production has no shared cache store, and the limit only has to stop an agent in a tight loop.
10. **`shadow_gradings.diff_verdict` has a fifth value, `timing`**, because `Replay::ReplayDiff` has had it since phase 0 (a change where one side is a time-limit verdict).
11. **A `fetch_failed` that reaches complete** (the agent normally backs off instead) returns the job unspent, like a worker fault, with no pause.
12. **The last run of a recurring task is stored in a small table, `judge_task_runs`**, written when the task finishes. Solid Queue's own record says a run was scheduled, not that a worker ran it, which is exactly the 4.7.3 finding.
13. **Slice 1.8 (languages as data, issue #42) is not in this plan.** It is optional in the spec and changes nothing on the wire.

## Phase-0 open points: what this plan settles

| Open point (phase-0 ledger) | Here | How |
|---|---|---|
| Isolate options travel as one string | **Settled**, Task 2 | on the wire `language.isolate_options` is an array of strings, one option per element; the schema refuses a string |
| `input_redirect` is not in the envelope | **Settled**, Task 2 | `language.input_redirect` (boolean, required); the library reads the envelope's value |
| Failure classes of spec §6.6 | **Settled**, Tasks 2 and 9 | `CafeJudge::Failure` holds the classes, phases and each class's fault domain; the server routes a failure report by it |
| Initializer exit status is not judged | **Decided, code in phase 2** | on the pool path a non-zero exit is `initializer_failed` (dataset fault); the legacy path keeps today's behaviour until it is retired. The server side is Task 9. The library change lands with the whole-job driver. Task 14 measures how many initializer runs exit non-zero today |
| Mapping of `HostConfig` to `agent.yml` | **Decided, code in phase 2.1** | the key table is written into `doc/Judge-Worker-Pool.md` (Task 14); `HostConfig` gets its second reader with the agent's config loader |
| The library trusts the envelope | **Half**: the server validates every envelope against the schema before storing it (Task 5). The library's own check of names and limits, and using the option list without re-splitting, **stay open for phase 2** | |
| No whole-job driver; built-in comparisons outside the box; no `checker_sandbox: false` in the agent; directory layout object; output directory per grading | **Stay open for phase 2** | not server work |

## Review Focus

1. The oldest waiting jobs all belong to a quarantined dataset or need a capability this worker lacks, and claimable jobs wait behind them. Expected: the claim returns the claimable ones. (Task 7)
2. A testcase is deleted from the live dataset while a pool job runs. Expected: a new generation, not three 422s and a grading error. (Task 9)
3. A judge host runs this code against a database that has not been migrated. Expected: legacy grading is unchanged. (Tasks 4, 8)
4. The dial routes a submission to the pool but its dataset has a testcase with no attached file, or a file name the judge cannot use. Expected: graded on the legacy path; the submit request does not fail. (Task 5)
5. The same file content is attached to two datasets and one copy is purged. Expected: the files endpoint still serves the hash from the other. (Task 3)

---

## File structure

```
db/migrate/2026122510xxxx_*.rb            one migration per task that needs one (Tasks 1, 3, 4, 5, 8, 10, 13)
app/models/judge_worker.rb                 JudgeWorker: token, policy, pause flags (audited)
app/models/blob_digest.rb                  BlobDigest: SHA-256 per blob
app/models/judge_job_event.rb              JudgeJobEvent: the timeline
app/models/judge_task_run.rb               JudgeTaskRun: last run of a recurring task
app/models/shadow_grading.rb               ShadowGrading
app/models/judge_routing.rb                JudgeRouting: the dial, reconcile, convert to legacy
app/models/score_math.rb                   ScoreMath: points and grading text from plain rows
app/jobs/judge_file_purge_job.rb           purge a detached blob after 24 h
app/services/judge_pool.rb                 module JudgePool: constants, Invalid, NotPoolable
app/services/judge_pool/envelope_store.rb  build + validate the envelope stored on a job
app/services/judge_pool/lease.rb           the lease check, extend
app/services/judge_pool/ceiling.rb         the three stage formulas
app/services/judge_pool/claim.rb           two-step claim
app/services/judge_pool/progress.rb        events of a leased job
app/services/judge_pool/attempt.rb         clear / requeue / fail: shared by faults, sweep, release
app/services/judge_pool/complete.rb        done, compilation_error, infrastructure_error
app/services/judge_pool/faults.rb          failure report → transition, by fault domain
app/services/judge_pool/snapshot_scorer.rb score from the snapshot
app/services/judge_pool/sweep.rb           lease expired, ceiling passed
app/services/judge_pool/health.rb          the health line
app/services/judge_pool/live_writer.rb, shadow_writer.rb   where a job's results go
app/controllers/judge/v1/{base,heartbeats,claims,files,jobs}_controller.rb
app/controllers/judge_workers_controller.rb   admin: new, policy, pause, rotate, revoke
app/views/graders/_judge_*.html.haml       health line, workers, quarantine, shadow cards; job.html.haml (timeline)
lib/cafe_judge/failure.rb                  CafeJudge::Failure
lib/tasks/judge.rake                       judge:backfill_digests
spec/requests/judge/v1/*_spec.rb           rswag → swagger/judge/v1.yaml
test/services/judge_pool/*_test.rb, test/models/*, test/controllers/judge_workers_controller_test.rb
test/support/judge_agent_sim.rb            a fake agent for tests (Task 7 on)
doc/Judge-Worker-Pool.md                   operator reference (Task 14)
```

---

### Task 1: `judge_workers`, tokens, audit actions (slice 1.1)

**Files:**
- Create: migration `create_judge_workers`, `app/models/judge_worker.rb`, `app/controllers/judge_workers_controller.rb`, `app/views/graders/_judge_workers.html.haml`, `app/views/judge_workers/token.turbo_stream.haml`, `test/models/judge_worker_test.rb`, `test/controllers/judge_workers_controller_test.rb`
- Modify: `config/routes.rb`, `app/views/graders/index.html.haml` (render the partial at the top of the right column), `app/controllers/graders_controller.rb` (`@judge_workers`), `app/helpers/audit_logs_helper.rb`, `CHANGELOG.md`

**Interfaces:**
- Produces:
  - Table `judge_workers` with the columns of spec §7.1; `name` unique; `capabilities` and `last_failure` JSON; `paused` boolean default false; `allowed_kinds` string, NULL = all.
  - `JudgeWorker.issue!(name:, created_by:) → [JudgeWorker, String token]`; `#rotate_token! → String` (old digest to `previous_token_digest`, `previous_valid_until = now + 10 minutes`); `#revoke!` (sets `revoked_at`, clears both digests).
  - `JudgeWorker.authenticate(token) → JudgeWorker | nil`: parses `cjw_<id>_<secret>`, loads the row, nil when revoked, compares `Digest::SHA256.hexdigest(token)` with `token_digest`, then with `previous_token_digest` while `previous_valid_until` is in the future, using `ActiveSupport::SecurityUtils.secure_compare`.
  - `#live?(now = Time.current)` — `last_heartbeat` under 60 s old. `#paused_any?` — `paused || auto_paused_at.present?`.
  - `#policy(lost: []) → Hash` with exactly the keys of spec §7.6 (`paused`, `pause_reason`, `max_concurrency`, `max_runners_per_job`, `allowed_kinds` as an array, default `["grade"]`, `lease_seconds: 120`, `poll_ms: 200`, `lost`).
  - `include Auditable; audited only: %i[name paused max_concurrency max_runners_per_job allowed_kinds revoked_at]`.
  - Routes (admin only): `resources :judge_workers, only: %i[create update]` with members `post :rotate`, `post :revoke`, `post :pause`, `post :resume`. Audit actions `create_worker`, `rotate_token`, `revoke_token`, each one `AuditLog.record!` row made inside `AuditLog.paused`, each with a badge in `audit_action_badge`.

- [ ] **Step 1: Model tests**

```ruby
test 'a token authenticates its worker and no other string does' do
  w, token = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
  assert_match(/\Acjw_#{w.id}_[\w-]{43}\z/, token)
  assert_equal w, JudgeWorker.authenticate(token)
  assert_nil JudgeWorker.authenticate(token.chop + 'x')
  assert_nil JudgeWorker.authenticate("cjw_#{w.id + 1}_#{token.split('_', 3).last}")
  assert_nil JudgeWorker.authenticate(nil)
  refute_includes w.reload.attributes.values.map(&:to_s), token   # never stored
end
test 'after a rotation both tokens work for 10 minutes, then only the new one' do
  w, old = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
  new = w.rotate_token!
  assert_equal w, JudgeWorker.authenticate(old)
  assert_equal w, JudgeWorker.authenticate(new)
  travel 10.minutes + 1.second do
    assert_nil JudgeWorker.authenticate(old)
    assert_equal w, JudgeWorker.authenticate(new)
  end
end
test 'a revoked worker authenticates with neither token' do
  w, old = JudgeWorker.issue!(name: 'w1', created_by: users(:admin)); new = w.rotate_token!; w.revoke!
  assert_nil JudgeWorker.authenticate(old); assert_nil JudgeWorker.authenticate(new)
end
test 'the default policy' do
  w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin))
  assert_equal({paused: false, pause_reason: nil, max_concurrency: nil, max_runners_per_job: nil,
                allowed_kinds: ['grade'], lease_seconds: 120, poll_ms: 200, lost: [7]}, w.policy(lost: [7]))
end
test 'digests are not in the audit log' do
  w, = JudgeWorker.issue!(name: 'w1', created_by: users(:admin)); w.rotate_token!
  refute AuditLog.where(auditable: w).any? { |a| a.object_changes.to_s.include?('digest') }
end
```

- [ ] **Step 2: Run, expect failures.** `bin/rails test test/models/judge_worker_test.rb`
- [ ] **Step 3: Migration and model.**
- [ ] **Step 4: Controller tests** — a normal user and a group editor are redirected from every action; admin `create` with a name renders the token once (`assert_select 'code', /\Acjw_/`) and writes one `create_worker` audit row; a duplicate name gives a warning toast and no row; `rotate` renders a new token and one `rotate_token` row; `revoke` asks for confirmation (`turbo-confirm` on the form) and writes `revoke_token`; the index shows each worker's name and never a digest.
- [ ] **Step 5: Controller, routes, partial.** The card lists name, created by, revoked or not, and the three buttons; the token is shown by `token.turbo_stream.haml` replacing `#judge-worker-token` with the token in `<code>` and the sentence "Shown once. Put it in the worker's agent.yml now." Rotate and Revoke go in a `more_horiz` dropdown (more than two controls per row).
- [ ] **Step 6: `CHANGELOG.md`** `### Added`: judge workers and their tokens on the Graders page (no worker program yet).
- [ ] **Step 7: `bin/rails check`, commit** — `"judge pool phase 1: judge_workers, tokens with rotation, audit actions"`

---

### Task 2: The envelope contract and the failure classes (phase-0 open points)

**Files:**
- Create: `lib/cafe_judge/failure.rb`, `test/lib/cafe_judge/failure_test.rb`
- Modify: `lib/cafe_judge/envelope_schema.json`, `lib/cafe_judge/envelope.rb`, `lib/cafe_judge/evaluator.rb` (`input_redirect?`), `lib/cafe_judge/lang_check.rb` (its built-in language hashes), `app/engine/envelope_builder.rb`, `test/lib/cafe_judge/envelope_test.rb`, `test/engine/envelope_builder_test.rb`, spec §6.3 (the example and two bullets), ledger

**Interfaces:**
- Produces:
  - Envelope `language.isolate_options`: array of strings (`EnvelopeBuilder` emits `profile.isolate_options.split`). `CafeJudge::Envelope::LanguageInfo#isolate_options` still returns one String (the elements joined by a space), so no caller in the library changes; `#isolate_option_list → Array<String>` is new.
  - Envelope `language.input_redirect`: boolean, required by the schema; `CafeJudge::Evaluator#input_redirect?` returns the envelope's value.
  - `EnvelopeBuilder.new(submission, dataset, testcases: nil, files: false, digest: BLOB_SHA256, priority: 0)`; `job.cost.estimate_s` = testcases × `time_limit` (Float); `job.priority`.
  - Schema: `job.cost` requires `testcases`, `time_limit`, `estimate_s`; `job.lease` is `{token: string, expires_at: string}`; `server` is `{name: string, base_url: string}`; `sha256` strings match `^[0-9a-f]{64}$` in the `envelope_files` form.
  - `CafeJudge::Failure::CLASSES` (the eleven of spec §6.6, as strings), `PHASES` (`fetch init compile run check`), `DOMAINS` and `CafeJudge::Failure.domain(klass) → :job | :dataset | :worker | :capability | :server | nil`:

    | class | domain |
    |---|---|
    | `agent_exception`, `isolate_failed`, `timeout` | `:job` |
    | `initializer_failed`, `file_gone`, `hash_mismatch`, `bad_envelope` | `:dataset` |
    | `missing_compiler`, `disk_full` | `:worker` |
    | `net_gate_missing` | `:capability` |
    | `fetch_failed` | `:server` |

- [ ] **Step 1: Tests**

```ruby
# envelope_builder_test.rb
test 'isolate options are a list, one option per element' do
  @sub.update_columns(language_id: languages(:Language_python).id)   # use the fixture's python row
  l = EnvelopeBuilder.new(@sub.reload, @ds).build['language']
  assert_kind_of Array, l['isolate_options']
  assert_equal CafeJudge::LanguageProfile.for('python').isolate_options.split, l['isolate_options']
  assert_equal CafeJudge::LanguageProfile.for('python').isolate_options, CafeJudge::Envelope.new(EnvelopeBuilder.new(@sub, @ds).build).language.isolate_options
end
test 'input_redirect comes from the profile' do
  assert_equal true, EnvelopeBuilder.new(@sub, @ds).build.dig('language', 'input_redirect')
end
test 'cost carries the estimate and the job its priority' do
  @ds.update_columns(time_limit: 0.5)
  j = EnvelopeBuilder.new(@sub, @ds, priority: -10).build['job']
  assert_in_delta @ds.testcases.count * 0.5, j.dig('cost', 'estimate_s'), 1e-9
  assert_equal(-10, j['priority'])
end
# envelope_test.rb
test 'a string for isolate_options is refused' do
  e = valid_envelope; e['language']['isolate_options'] = '-d /etc'
  assert_raises(CafeJudge::Envelope::Invalid) { CafeJudge::Envelope.validate!(e) }
end
test 'a missing input_redirect is refused' do
  e = valid_envelope; e['language'].delete('input_redirect')
  assert_raises(CafeJudge::Envelope::Invalid) { CafeJudge::Envelope.validate!(e) }
end
# failure_test.rb
test 'every class of the spec has a domain' do
  assert_equal 11, CafeJudge::Failure::CLASSES.size
  assert CafeJudge::Failure::CLASSES.all? { |c| CafeJudge::Failure.domain(c) }
  assert_equal :dataset, CafeJudge::Failure.domain('file_gone')
  assert_equal :capability, CafeJudge::Failure.domain(:net_gate_missing)
  assert_nil CafeJudge::Failure.domain('nope')
end
```
Both validators (the gem and the built-in walker) must refuse the same things: run the two refusal tests under each, as the existing envelope tests do.

- [ ] **Step 2: Run, expect failures.** `bin/rails test test/lib/cafe_judge test/engine/envelope_builder_test.rb`
- [ ] **Step 3: Implement.** The language name of the language fixture is whatever `test/fixtures/languages.yml` calls its python row; use it.
- [ ] **Step 4: The pin tests still pass unchanged** — `bin/rails test test/engine/isolate_command_pin_test.rb test/engine/evaluate_pin_test.rb test/engine/compile_pin_test.rb`. They pin the isolate command lines; a change there means the join or the redirect differs from before.
- [ ] **Step 5: `bin/rails engine:langcheck`** passes the same rows as before the task, then the replay of the Global Constraints; ledger row.
- [ ] **Step 6: Spec §6.3** — the example shows `"isolate_options": []` and `"input_redirect": true`; one bullet says options are a list; the `source.sha256` bullet says protocol 1 always sends the source inline (ruling 3).
- [ ] **Step 7: `bin/rails check`, commit** — `"judge pool phase 1: envelope carries the option list and input_redirect; CafeJudge::Failure"`

---

### Task 3: `blob_digests`, the backfill, 24-hour file retention (slice 1.3, moved first)

**Files:**
- Create: migration `create_blob_digests`, `app/models/blob_digest.rb`, `app/jobs/judge_file_purge_job.rb`, `config/initializers/judge_file_retention.rb`, `lib/tasks/judge.rake`, `test/models/blob_digest_test.rb`, `test/jobs/judge_file_purge_job_test.rb`, `test/models/judge_file_retention_test.rb`
- Modify: `app/models/dataset.rb`, `app/models/testcase.rb` (`dependent: false` on the six attachments), `app/controllers/datasets_controller.rb:80`, `app/controllers/api/v1/datasets_controller.rb:87`, `app/engine/problem_importer.rb` (the four `f.purge` lines on managers, initializers, data files), `CHANGELOG.md`, ledger

**Interfaces:**
- Produces:
  - Table `blob_digests`: `blob_id` (unique), `sha256` (char 64, indexed), `byte_size`.
  - `BlobDigest.sha256_for(blob) → String` — the stored value, or computed by reading the blob once and stored (`create_or_find_by!`).
  - `BlobDigest.blob_for(sha256) → ActiveStorage::Blob | nil` — any blob with that digest whose row still exists; nil for a string that is not 64 hex characters.
  - `bin/rails judge:backfill_digests` — every blob attached as `checker`, `managers`, `initializers`, `data_files` of a `Dataset` or `inp_file`, `ans_file` of a `Testcase` that has no digest; prints the count, the bytes read and the seconds; a blob whose file is missing from storage is counted and skipped. Safe to run twice.
  - `JudgeFilePurgeJob.perform_later(blob_id)` — purges the blob if it still exists and has no attachment; otherwise does nothing. Queue: the default background queue the other jobs use.
  - `JudgePool::FileRetention::HOLD = 24.hours`; `JudgePool::FileRetention::SNAPSHOT_ATTACHMENTS = { 'Dataset' => %w[checker managers initializers data_files], 'Testcase' => %w[inp_file ans_file] }`.
  - The hook (in the initializer, `ActiveSupport.on_load(:active_storage_attachment)`): `after_destroy_commit` on an attachment whose `record_type` and `name` are in `SNAPSHOT_ATTACHMENTS` enqueues `JudgeFilePurgeJob.set(wait: HOLD).perform_later(blob_id)`. With `dependent: false` on the six attachments Active Storage itself no longer purges the blob.
  - The three call sites that used `att.purge` (which deletes the attachment without callbacks and purges at once) call `att.destroy` instead.

- [ ] **Step 1: Tests**

```ruby
# blob_digest_test.rb
test 'sha256_for computes once and stores' do
  ds = datasets(:ds_add); ds.checker.attach(io: StringIO.new('abc'), filename: 'chk')
  assert_difference -> { BlobDigest.count }, 1 do
    2.times { assert_equal Digest::SHA256.hexdigest('abc'), BlobDigest.sha256_for(ds.checker.blob) }
  end
end
test 'blob_for survives the purge of one of two blobs with the same content' do
  a = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('same'), filename: 'a')
  b = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('same'), filename: 'b')
  sha = BlobDigest.sha256_for(a); BlobDigest.sha256_for(b)
  a.purge
  assert_equal b, BlobDigest.blob_for(sha)
  b.purge
  assert_nil BlobDigest.blob_for(sha)
end
test('blob_for refuses a string that is not a hash') { assert_nil BlobDigest.blob_for('../etc/passwd') }
# judge_file_retention_test.rb
test 'replacing a checker keeps the old file for 24 hours' do
  ds = datasets(:ds_add); ds.checker.attach(io: StringIO.new('old'), filename: 'chk'); old = ds.checker.blob
  assert_enqueued_with(job: JudgeFilePurgeJob, args: [old.id]) do
    ds.checker.attach(io: StringIO.new('new'), filename: 'chk')
  end
  assert ActiveStorage::Blob.exists?(old.id)
  assert_equal 'old', old.download
  assert_in_delta 24.hours.from_now.to_f, enqueued_jobs.last[:at], 5
end
test 'deleting a testcase keeps its files for 24 hours' do
  tc = testcases(:add_tc1)   # any fixture testcase
  tc.inp_file.attach(io: StringIO.new('1 2'), filename: 'in.txt'); blob = tc.inp_file.blob
  assert_enqueued_with(job: JudgeFilePurgeJob, args: [blob.id]) { tc.destroy }
  assert ActiveStorage::Blob.exists?(blob.id)
end
test 'a submission\'s compiled files are still purged at once' do   # not a snapshot attachment
  assert_no_enqueued_jobs(only: JudgeFilePurgeJob) { submissions(:add1_by_admin).compiled_files.attach(io: StringIO.new('x'), filename: 'a.out'); submissions(:add1_by_admin).compiled_files.purge }
end
# judge_file_purge_job_test.rb
test 'purges a detached blob, leaves one that was attached again, ignores a missing id' do
  blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('x'), filename: 'x')
  ds = datasets(:ds_add); ds.data_files.attach(blob)
  JudgeFilePurgeJob.perform_now(blob.id); assert ActiveStorage::Blob.exists?(blob.id)
  ds.data_files.first.destroy
  JudgeFilePurgeJob.perform_now(blob.id); refute ActiveStorage::Blob.exists?(blob.id)
  assert_nothing_raised { JudgeFilePurgeJob.perform_now(blob.id) }
end
```
Use the fixture names that exist (`test/fixtures/datasets.yml`, `testcases.yml`).

- [ ] **Step 2: Run, expect failures.**
- [ ] **Step 3: Implement** the table, model, job, hook, `dependent: false`, the three call sites, the rake task.
- [ ] **Step 4: The controller tests of file delete and dataset update still pass** (`test/controllers/datasets_controller_test.rb`, `spec/requests/api/v1/datasets_spec.rb`); add to each one assertion that the old blob still exists after the request.
- [ ] **Step 5: Measure on the production copy** (local `grader` database, main repo `storage`): `bin/rails judge:backfill_digests`. Record in the ledger: blobs, bytes, seconds, blobs with no file. Do not commit the data.
- [ ] **Step 6: `CHANGELOG.md`** `### Changed`: a replaced or deleted dataset or testcase file is removed from storage 24 hours later, not at once; a host with no Solid Queue worker never removes them. `### Added`: `judge:backfill_digests`.
- [ ] **Step 7: `bin/rails check`, commit** — `"judge pool phase 1: blob_digests with a backfill task; dataset and testcase files are purged 24 h after they are detached"`

---

### Task 4: The `grade` kind, the pool columns, legacy exclusion (slice 1.2, first half)

**Files:**
- Create: migration `add_judge_pool_columns` (jobs, submissions, datasets), `test/models/job_pool_test.rb`
- Modify: `app/models/job.rb`, `app/models/submission.rb` (`add_judge_job`), `app/models/dataset.rb` (`audited only:` gains the two quarantine columns), `app/controllers/graders_controller.rb` (Retry, Retry All), `test/models/job_test.rb`, `test/engine/grader_chain_test.rb`, ledger

**Interfaces:**
- Produces:
  - `jobs`: `judge_worker_id` (bigint, null), `lease_token` (string), `lease_expires_at`, `deadline_at` (datetime), `attempts` (integer, default 0, not null), `spent_attempts` (integer, default 0, not null; added in Task 9 by migration `add_spent_attempts_to_jobs`; see the corrections below), `shadow` (boolean, default false, not null), `envelope` (json), `requires` (json), `dataset_id` (bigint), `excluded_worker_ids` (json), `resnapshot_of_id` (bigint). Indexes: `(status, job_type, priority DESC, id)`, `(status, lease_expires_at)`, `(status, deadline_at)`. The three existing indexes stay.
  - `submissions.current_job_id` (bigint, null). `datasets.judge_quarantined_at` (datetime), `judge_quarantine_reason` (string).
  - `Job.job_types` gains `grade: 4`; `Job::LEGACY_TYPES = %w[compile evaluate score].freeze`.
  - `Job.pool_schema? → Boolean` — `column_names.include?('shadow')`, memoised per process.
  - `Job.take_oldest_waiting_job(grader_process, job_type = nil)` — `job_type` is intersected with `LEGACY_TYPES` (nil or blank = all three). `Job.has_waiting_job(job_type = LEGACY_TYPES)`. `Job.reclaim_orphaned!` takes rows of `LEGACY_TYPES` only.
  - `Job#chain_id` — its own id for a compile row and for a non-shadow `grade` row; `parent_job_id` otherwise (nil for a shadow row). `Job.chain_id_expression` the same in SQL; without `pool_schema?` it is the expression of today.
  - `Job.add_grade_job(submission, dataset, priority, envelope:, shadow: false, resnapshot_of: nil) → Job` — `job_type: :grade`, `arg: submission.id`, `param: {dataset_id:}.to_json`, `dataset_id`, `envelope`, `requires` copied from `envelope['job']['requires']`, `excluded_worker_ids: []`, `attempts: 0`.
  - `Submission#add_judge_job(dataset = problem.live_dataset, priority = 0, route: nil) → Job` — runs in one transaction: supersede, delete evaluations, reset the submission, create the job, set `current_job_id` to its id (skipped without `pool_schema?`). In this task it always creates the legacy compile job; Task 5 adds the pool branch. `route:` is `nil` (ask the dial) or `:legacy`.
  - `Job.split_retryable(jobs)` — a `grade` row is retryable when its submission exists, is not settled, and `submissions.current_job_id == job.id`; legacy rows as today.
  - Retry and Retry All set, for `grade` rows, `spent_attempts: 0`, `excluded_worker_ids: []`, `lease_token: nil` with the status (T18). (Corrected during the build: this said `attempts: 0`. `attempts` counts claims, only a claim changes it, and it numbers the timeline events; `spent_attempts` counts against `MAX_ATTEMPTS`. See the spec's decision log, 2026-12-25, entry 14.)

- [ ] **Step 1: Tests** (`job_pool_test.rb`; `grade_job(...)` is a local helper that calls `Job.add_grade_job` with a minimal envelope hash)

```ruby
test 'a legacy box never takes a grade job, whatever its filter' do
  Job.delete_all; g = grade_job(submissions(:add1_by_admin))
  assert_nil Job.take_oldest_waiting_job(grader_processes(:one))
  assert_nil Job.take_oldest_waiting_job(grader_processes(:one), Job.job_types.keys)
  refute Job.has_waiting_job
  assert g.reload.wait?
end
test 'reclaim leaves a grade job in process alone' do
  g = grade_job(submissions(:add1_by_admin)); g.update_columns(status: Job.statuses[:process], updated_at: 2.hours.ago)
  Job.reclaim_orphaned!(older_than: 30.minutes)
  assert g.reload.process?
end
test 'a non-shadow grade row starts a chain; a shadow row does not' do
  sub = submissions(:add1_by_admin)
  compile = sub.add_judge_job(datasets(:ds_add))
  shadow = grade_job(sub, shadow: true)
  assert_nil shadow.chain_id
  assert Job.chain_current?(sub.id, compile.chain_id), 'a later shadow row must not overtake the live chain'
  live = grade_job(sub)
  assert_equal live.id, live.chain_id
  refute Job.chain_current?(sub.id, compile.chain_id)
end
test 'add_judge_job records the current generation' do
  sub = submissions(:add1_by_admin); job = sub.add_judge_job(datasets(:ds_add))
  assert_equal job.id, sub.reload.current_job_id
  assert job.jt_compile?
end
test 'retry: a grade row is retryable only while it is the current generation, and is reset' do
  sub = submissions(:add1_by_admin); old = grade_job(sub); old.update_columns(status: Job.statuses[:error], attempts: 3, spent_attempts: 3, excluded_worker_ids: [5].to_json)
  sub.update_columns(current_job_id: old.id, status: Submission.statuses[:grader_error])
  assert_equal [[old], []], Job.split_retryable([old])
  sub.update_columns(current_job_id: old.id + 1)
  assert_equal [[], [old]], Job.split_retryable([old])
end
test 'on a database without the pool columns the legacy code is unchanged' do
  Job.stub(:pool_schema?, false) do
    sub = submissions(:add1_by_admin)
    assert_nothing_raised { sub.add_judge_job(datasets(:ds_add)) }
    refute_match(/shadow/, Job.chain_id_expression.to_sql)
  end
end
```
Plus two controller tests: Retry of an error `grade` row sets `spent_attempts` 0 (and leaves `attempts`) and empties `excluded_worker_ids`; Retry All does the same and leaves a non-current `grade` row an error. (corrected during the build: `attempts` counts claims and only a claim changes it; `spent_attempts` counts the tries used).

- [ ] **Step 2: Run, expect failures.**
- [ ] **Step 3: Migration** (one file; `add_column` only, so MySQL 8 does each instantly) **and code.**
- [ ] **Step 4: `test/models/job_test.rb`, `test/engine/grader_chain_test.rb`, `test/engine/grader_watchdog_test.rb`, `test/controllers/graders_controller_test.rb` pass unchanged** apart from additions.
- [ ] **Step 5: Time the migration on the production copy** (jobs, submissions with about a million rows, datasets); record seconds per table in the ledger. Then the replay; ledger row.
- [ ] **Step 6: `bin/rails check`, commit** — `"judge pool phase 1: grade job kind and pool columns; the legacy claim, reclaim and chain check leave grade jobs alone"`

---

### Task 5: The dial, routing, the stored envelope, reconcile (slice 1.2, second half)

**Files:**
- Create: migration `seed_judge_pool_configuration`, `app/models/judge_routing.rb`, `app/services/judge_pool.rb`, `app/services/judge_pool/envelope_store.rb`, `test/models/judge_routing_test.rb`, `test/services/judge_pool/envelope_store_test.rb`
- Modify: `db/seeds.rb` (the four keys, as the other keys are listed there), `app/models/submission.rb`, `app/models/grader_configuration.rb` (after-commit hook, `value_warnings`), `CHANGELOG.md`, ledger

**Interfaces:**
- Consumes: `EnvelopeBuilder` (Task 2), `BlobDigest.sha256_for` (Task 3), `Job.add_grade_job`, `Submission#add_judge_job(…, route:)` (Task 4).
- Produces:
  - Configuration keys, seeded idempotently by the migration (pattern: `20261121150100_seed_llm_assist_spending_limit_configuration.rb`): `judge.pool_share` (integer, `0`), `judge.pool_languages` (string, empty), `judge.pool_problems` (string, empty), `judge.shadow_share` (integer, `0`). Each description says in one sentence what it does and that it must not change during a contest or on an exam day.
  - `JudgeRouting::KEYS` (the four). `JudgeRouting.settings → Data(pool_share:, languages:, problem_ids:, shadow_share:)` read from the table on every call; a missing key or a value outside 0–100 counts as 0; lists are split on commas and blanks.
  - `JudgeRouting.pool?(submission, dataset) → Boolean` — `submission.id % 100 < pool_share`, and the language is in `languages` when that list is not empty, and the problem id in `problem_ids` when that list is not empty. False without `Job.pool_schema?`.
  - `JudgePool::NotPoolable < StandardError`. `JudgePool::EnvelopeStore.build(submission, dataset, priority:) → Hash` — `EnvelopeBuilder.new(…, files: true, digest: BlobDigest.method(:sha256_for), priority:).build`, then `CafeJudge::Envelope.validate!(hash, files: true)`; a `GraderError` or `CafeJudge::Envelope::Invalid` becomes `NotPoolable` with the same message.
  - `Submission#add_judge_job` — when `route` is nil and `JudgeRouting.pool?`, it builds the envelope and calls `Job.add_grade_job`; on `NotPoolable` it logs one warning line and creates the legacy compile job (ruling 4). `route: :legacy` never asks the dial.
  - `JudgeRouting.convert_to_legacy!(job, result: 'converted to legacy') → Boolean` — in a transaction, locks the row with `FOR UPDATE SKIP LOCKED`; returns false unless it is still `wait`, non-shadow and of kind `grade`; sets it `error` with `result`, then `submission.add_judge_job(job's dataset, job.priority, route: :legacy)` (T15, T15a; Task 10 reuses it for T13 with the lock it already holds — give it a `locked:` keyword for that).
  - `JudgeRouting.reconcile! → Integer` — every waiting, non-shadow `grade` job whose submission `pool?` no longer selects is converted; returns the count. `GraderConfiguration` calls it `after_commit` when `key` is one of `KEYS`.
  - `GraderConfiguration#value_warnings` for `judge.pool_share` and `judge.shadow_share`: a value that is not a whole number from 0 to 100 ("counts as 0").

- [ ] **Step 1: Tests**

```ruby
# judge_routing_test.rb  (set(key, v) updates the GraderConfiguration row)
test 'the share selects by submission id, reproducibly' do
  set 'judge.pool_share', '10'
  sub = submissions(:add1_by_admin)
  sub.stub(:id, 109) { assert JudgeRouting.pool?(sub, sub.problem.live_dataset) }
  sub.stub(:id, 110) { refute JudgeRouting.pool?(sub, sub.problem.live_dataset) }
end
test 'language and problem lists narrow the share; an empty list narrows nothing' do
  set 'judge.pool_share', '100'; sub = submissions(:add1_by_admin); ds = sub.problem.live_dataset
  assert JudgeRouting.pool?(sub, ds)
  set 'judge.pool_languages', 'nosuchlang'; refute JudgeRouting.pool?(sub, ds)
  set 'judge.pool_languages', "#{sub.language.name}, other"; assert JudgeRouting.pool?(sub, ds)
  set 'judge.pool_problems', '999999'; refute JudgeRouting.pool?(sub, ds)
end
test 'a bad share counts as 0' do
  %w[abc -5 101].each { |v| set 'judge.pool_share', v; refute JudgeRouting.pool?(submissions(:add1_by_admin), datasets(:ds_add)) }
end
test 'at share 100 add_judge_job stores a grade job with a valid envelope (T1)' do
  set 'judge.pool_share', '100'; sub, ds = poolable_submission      # helper: attaches inp/ans files to every testcase
  sub.evaluations.create!(testcase: ds.testcases.first, result: :correct)
  job = sub.add_judge_job(ds, -10)
  assert job.jt_grade?; refute job.shadow; assert_equal 0, job.attempts
  assert_equal job.id, sub.reload.current_job_id
  assert_equal 'submitted', sub.status; assert_empty sub.evaluations
  assert_nothing_raised { CafeJudge::Envelope.validate!(job.envelope, files: true) }
  assert_equal job.envelope.dig('job', 'requires'), job.requires
  assert_equal ds.id, job.dataset_id
  assert_equal(-10, job.envelope.dig('job', 'priority'))
end
test 'a dataset the envelope cannot describe is graded on the legacy path' do
  set 'judge.pool_share', '100'; sub = submissions(:add1_by_admin)    # its testcases have no attached files
  job = nil
  assert_nothing_raised { job = sub.add_judge_job }
  assert job.jt_compile?
end
test 'a rejudge supersedes a waiting grade job (T16)' do
  set 'judge.pool_share', '100'; sub, ds = poolable_submission
  old = sub.add_judge_job(ds); new = sub.add_judge_job(ds)
  assert old.reload.error?; assert_equal Job::SUPERSEDED_RESULT, old.result
  assert_equal new.id, sub.reload.current_job_id
end
test 'setting the share to 0 converts waiting jobs and leaves a leased one (T15)' do
  set 'judge.pool_share', '100'
  s1, ds = poolable_submission; waiting = s1.add_judge_job(ds)
  s2, = poolable_submission(other: true); leased = s2.add_judge_job(ds); leased.update_columns(status: Job.statuses[:process])
  set 'judge.pool_share', '0'                 # the after_commit hook runs reconcile!
  assert waiting.reload.error?; assert_equal 'converted to legacy', waiting.result
  legacy = Job.find(s1.reload.current_job_id); assert legacy.jt_compile?; assert legacy.wait?
  assert leased.reload.process?
end
test 'a shadow job is never converted' do
  set 'judge.pool_share', '0'; sub, ds = poolable_submission
  shadow = Job.add_grade_job(sub, ds, 0, envelope: JudgePool::EnvelopeStore.build(sub, ds, priority: 0), shadow: true)
  assert_equal 0, JudgeRouting.reconcile!; assert shadow.reload.wait?
end
```
`envelope_store_test.rb`: the stored envelope's every `sha256` equals `Digest::SHA256.hexdigest` of the file's content, and a `blob_digests` row exists for each; a testcase without an answer file raises `NotPoolable`; a dataset with no testcases builds (an empty list).

- [ ] **Step 2: Run, expect failures.**
- [ ] **Step 3: Implement.** Put `poolable_submission` in `test/support/judge_pool_helpers.rb` and include it in `ActiveSupport::TestCase`; later tasks use it.
- [ ] **Step 4: With the fixtures' default (share 0) the whole suite passes unchanged**, then the replay; ledger row.
- [ ] **Step 5: `CHANGELOG.md`** `### Added`: the four `judge.*` settings, all 0 or empty, with the sentence "leave them at 0 until a judge worker is installed".
- [ ] **Step 6: `bin/rails check`, commit** — `"judge pool phase 1: the dial; add_judge_job stores a grade job with its envelope; a dial change converts waiting jobs"`

---

### Task 6: Judge API base, heartbeat with policy, files by hash (slice 1.3)

**Files:**
- Create: `app/controllers/judge/v1/base_controller.rb`, `heartbeats_controller.rb`, `files_controller.rb`, `spec/requests/judge/v1/heartbeat_spec.rb`, `spec/requests/judge/v1/files_spec.rb`, `spec/support/judge_api_helpers.rb`, `swagger/judge/v1.yaml` (generated)
- Modify: `config/routes.rb`, `spec/swagger_helper.rb` (second document), `lib/tasks/check.rake` (`swagger:verify` checks both files), `config/initializers/rswag_ui.rb`

**Interfaces:**
- Consumes: `JudgeWorker.authenticate`, `#policy` (Task 1), `BlobDigest.blob_for` (Task 3).
- Produces:
  - `Judge::V1::BaseController < ActionController::API`. Before actions, in this order: `authenticate_worker!` (`Authorization: Bearer <token>`; 401 `{error: "unknown or revoked token"}`; sets `@judge_worker` and `Current.actor_note = "judge worker <name>"`), then `check_protocol!` (`X-Judge-Protocol` must be `1`; otherwise 426 `{error:, supported: {min: 1, max: 1}}`). It stores `X-Judge-Agent` in `@agent_version`. `JudgePool::PROTOCOL = 1`.
  - `POST /judge/v1/heartbeat` body `{capabilities: [String], runners_total: Integer, runners_busy: Integer, disk_free_mb: Integer, auto_paused: {reason: String} | null, jobs: [{job_id: Integer, lease: String}]}`. Effect: the worker row gets `last_heartbeat`, `protocol_version`, `agent_version`, the four reported values, and `auto_paused_at` / `auto_pause_reason` (set on the first beat that reports a pause, cleared on the first that does not) with `update_columns` (no audit row, no `updated_at` churn). Reply 200: `@judge_worker.policy(lost: [])`. In this task `jobs` is accepted and ignored and `lost` is always empty; Task 7 adds the lease renewal and fills `lost`.
  - `GET /judge/v1/files/:sha256` — 200 with the bytes, `Content-Type: application/octet-stream`, `Content-Length`; 410 `{error: "gone"}` when `BlobDigest.blob_for` is nil or the file is missing from storage (`ActiveStorage::FileNotFoundError`); 404 when the parameter is not 64 hex characters. Any authenticated worker may fetch any hash (spec §10).
  - `spec/swagger_helper.rb`: a second entry `"judge/v1.yaml"` (title "Cafe Grader Judge API", security scheme `bearer` without `bearerFormat`, the two header parameters `X-Judge-Protocol` and `X-Judge-Agent` as shared components). Every spec under `spec/requests/judge/` carries `openapi_spec: "judge/v1.yaml"`.
  - `spec/support/judge_api_helpers.rb`: `judge_worker_with_token(name = 'w1') → [JudgeWorker, token]`, `judge_headers(token)`.
  - `swagger:verify` regenerates once and compares both files.

- [ ] **Step 1: rswag specs.** For each endpoint one `response` block per status with its schema and one behaviour check:
  - heartbeat 200: the reply has exactly the eight policy keys; the row's `last_heartbeat` is now, `capabilities` is what was sent; no `AuditLog` row was written.
  - heartbeat 200 with `auto_paused: {reason: "disk_full"}`: `auto_paused_at` set; a later beat with `null` clears it; the manual `paused` flag is untouched by both.
  - heartbeat 200 for a manually paused worker: `paused: true` and the reason in the reply.
  - 401: no header; an unknown token; a revoked worker. No row is created for an unknown token.
  - 426: `X-Judge-Protocol: 2`; the header missing. The body names `min` 1 and `max` 1.
  - files 200: the body is byte-identical to the attached file (a binary string with a NUL and a non-UTF-8 byte); `Content-Length` matches.
  - files 410: a well-formed hash nobody holds; a hash whose blob was purged.
  - files 404: `abc`.
  - files 401 without a token.
- [ ] **Step 2: Run, expect failures.** `bundle exec rspec spec/requests/judge`
- [ ] **Step 3: Implement** routes (`namespace :judge { namespace :v1 { … } }`), the three controllers.
- [ ] **Step 4: `bundle exec rails rswag:specs:swaggerize`**; both YAML files exist; `swagger/v1/swagger.yaml` is unchanged (`hg diff swagger/v1` empty).
- [ ] **Step 5: `bin/rails check`, commit** — `"judge pool phase 1: judge API v1 — token and version checks, heartbeat with policy, files by hash"`

---

### Task 7: Lease, ceiling, the two-step claim (slice 1.3)

**Files:**
- Create: `app/services/judge_pool/lease.rb`, `ceiling.rb`, `claim.rb`, `app/controllers/judge/v1/claims_controller.rb`, `test/services/judge_pool/{lease,ceiling,claim}_test.rb`, `test/support/judge_agent_sim.rb`, `spec/requests/judge/v1/claim_spec.rb`
- Modify: `app/controllers/judge/v1/heartbeats_controller.rb` (pairs and `lost`), `spec/requests/judge/v1/heartbeat_spec.rb`, `config/routes.rb`, ledger

**Interfaces:**
- Consumes: jobs columns (Task 4), stored envelopes (Task 5), `JudgeWorker#policy`.
- Produces:
  - `JudgePool::LEASE_SECONDS = 120`, `MAX_ATTEMPTS = 3`, `EXCLUSION_SECONDS = 60`.
  - `JudgePool::Ceiling.claim_s(envelope) → Float` = 60 + megabytes of every file the snapshot names (checker, managers, initializers, data files, every input and answer; bytes ÷ 1,048,576) + 120 when `dataset.initializer_filename` is set + `language.compile_wall_s` + 10 + 60. `Ceiling::WAIT_S = 600`. `Ceiling.run_s(envelope) → Float` = Σ over testcases of (`dataset.wall_limit_s` + 5 + (30 when `dataset.files.checker` is present)) + 60.
  - `JudgePool::Lease.check(job, worker:, token:) → nil | Symbol` — on a locked row; nil when it holds, else the first failing reason of: `:not_processing`, `:other_worker`, `:stale_token` (compared in constant time), `:ceiling_passed` (`deadline_at` in the past), `:not_current` (non-shadow and `submissions.current_job_id != job.id`). `Lease.extend!(job)` sets `lease_expires_at = now + 120 s`.
  - `JudgePool::Claim.new(worker, max:, capabilities:).call → Array<Job>` — the two steps of spec §6.2. `max` is first cut to 0 when `worker.paused_any?` or `allowed_kinds` lacks `grade`, and to `max_concurrency −` (this worker's jobs in `process`) when `max_concurrency` is set, and to at most 16. Candidates: one non-locking `SELECT id` ordered `priority DESC, id`, `LIMIT 2 × max`, with every filter in SQL: `requires` ⊆ capabilities (`JSON_CONTAINS`), dataset not quarantined, and this worker not in `excluded_worker_ids` unless `updated_at` is over 60 s old. Then each candidate by primary key with `FOR UPDATE SKIP LOCKED` and `status = wait`, one transaction per job: T3 (`attempts + 1`, a new `lease_token` = `SecureRandom.hex(16)`, `lease_expires_at`, `deadline_at = now + Ceiling.claim_s`, `judge_worker_id`, `status: process`). A `claimed` timeline event is added in Task 8.
  - `Job#envelope_for_claim(base_url:, server_name:) → Hash` — the stored envelope with `job.id`, `job.attempt`, `job.lease = {token, expires_at (ISO 8601 UTC)}` and `server = {name, base_url}` merged in.
  - `POST /judge/v1/claim` body `{max: Integer, capabilities: [String], lanes: {compile_idle: Integer, run_idle: Integer}}` (lanes are accepted and not used by the server). Reply 200 `{jobs: [envelope…], retry_after_ms}` — `retry_after_ms` is 0 when jobs are returned, else 200. `rate_limit to: 20, within: 1.second, by: -> { @judge_worker.id }, store: <a memory store held in a constant>` answering 429. `base_url` is `request.base_url + request.script_name`; `server_name` is `request.host`.
  - Heartbeat: for each reported pair, in its own transaction with the row locked, `Lease.check`; passing pairs get `Lease.extend!`, the others' job ids go into `lost`. An unknown job id is `lost`.
  - `JudgeAgentSim` (tests only): `JudgeAgentSim.new(test, worker, token)` with `#heartbeat(jobs: [])`, `#claim(max: 1, capabilities: nil)`, and, from Tasks 8 and 9, `#progress`, `#complete`, `#release`; each posts through the integration session and returns the parsed body; `#last_status`.

- [ ] **Step 1: Unit tests**

```ruby
# ceiling_test.rb — envelope: 14 testcases, wall_limit_s 3.0, compile_wall_s 21, files 2 MiB in all, no checker, no initializer
test('claim stage') { assert_in_delta 60 + 2 + 21 + 10 + 60, JudgePool::Ceiling.claim_s(env), 0.01 }
test('claim stage with an initializer') { assert_in_delta 60 + 2 + 120 + 21 + 10 + 60, JudgePool::Ceiling.claim_s(env(initializer: 'init.rb')), 0.01 }
test('run stage') { assert_in_delta 14 * (3.0 + 5) + 60, JudgePool::Ceiling.run_s(env), 0.01 }
test('run stage with its own checker') { assert_in_delta 14 * (3.0 + 5 + 30) + 60, JudgePool::Ceiling.run_s(env(checker: true)), 0.01 }
test('a 0.1 s limit: the run stage is above what isolate allows') { assert_operator JudgePool::Ceiling.run_s(env(wall: 1.2, n: 1)), :>, 1.2 + 5 }
# claim_test.rb  (w = a worker with capabilities ['lang:cpp'] unless said; job(...) enqueues a grade job)
test 'T3: a claim leases the job' do
  j = job; got = claim(w, max: 1)
  assert_equal [j.id], got.map(&:id); j.reload
  assert j.process?; assert_equal 1, j.attempts; assert_equal w.id, j.judge_worker_id
  assert_match(/\A\h{32}\z/, j.lease_token)
  assert_in_delta 120, j.lease_expires_at - Time.current, 2
  assert_in_delta JudgePool::Ceiling.claim_s(j.envelope), j.deadline_at - Time.current, 2
end
test 'unclaimable jobs at the head of the queue do not hide claimable ones' do
  5.times { job(requires: ['lang:java']) }            # this worker has no java
  3.times { job(dataset: quarantined_dataset) }
  mine = job
  assert_equal [mine.id], claim(w, max: 1).map(&:id)
end
test 'priority first, then age' do
  a = job; b = job(priority: 5)
  assert_equal [b.id, a.id], claim(w, max: 2).map(&:id)
end
test 'requires must be a subset of the capabilities' do
  job(requires: %w[lang:cpp net]); assert_empty claim(w, max: 1)
  assert_equal 1, claim(w, max: 1, capabilities: %w[lang:cpp net cg]).size
end
test 'an excluded worker waits 60 s; another worker does not' do
  j = job; j.update_columns(excluded_worker_ids: [w.id].to_json)
  assert_empty claim(w, max: 1)
  assert_equal [j.id], claim(other_worker, max: 1).map(&:id)
  j.update_columns(status: Job.statuses[:wait], updated_at: 61.seconds.ago)
  assert_equal [j.id], claim(w, max: 1).map(&:id)
end
test 'a paused worker, manual or automatic, gets nothing' do
  job; w.update_columns(paused: true); assert_empty claim(w, max: 1)
  w.update_columns(paused: false, auto_paused_at: Time.current); assert_empty claim(w, max: 1)
end
test 'max_concurrency counts the jobs this worker already holds' do
  3.times { job }; w.update_columns(max_concurrency: 2)
  assert_equal 2, claim(w, max: 5).size; assert_empty claim(w, max: 5)
end
test 'two claims at once never return the same job' do
  10.times { job }
  ids = 2.times.map { |i| Thread.new { ActiveRecord::Base.connection_pool.with_connection { claim(i.zero? ? w : other_worker, max: 10).map(&:id) } } }.flat_map(&:value)
  assert_equal ids.uniq.size, ids.size; assert_equal 10, ids.size
end
test 'legacy jobs and jobs in other states are never claimed' do
  submissions(:add1_by_admin).add_judge_job(datasets(:ds_add), 0, route: :legacy); assert_empty claim(w, max: 5)
end
# lease_test.rb — one test per reason, in the order of the list above, and one that a shadow job passes without being the current generation
```
The threaded test needs `self.use_transactional_tests = false` in its own test class with explicit cleanup.

- [ ] **Step 2: rswag `claim_spec.rb`** — 200 with a job: `CafeJudge::Envelope.validate!(job, files: true)` passes on the returned object, `job.attempt` is 1, `job.lease.token` equals the row's, `server.base_url` is the test host; 200 empty with `retry_after_ms` 200; 401; 426; 429 on the 21st claim within a second. Heartbeat spec gains: a current pair is renewed (the row's `lease_expires_at` moves) and not in `lost`; a pair with an old token, a pair of another worker's job and an unknown id are all in `lost` and nothing is renewed.
- [ ] **Step 3: Run, expect failures; implement.**
- [ ] **Step 4: `EXPLAIN` of the candidate query on the production copy** with 1,000 waiting `grade` rows inserted in a transaction that is rolled back: record in the ledger the index used and the rows examined. It must use `(status, job_type, priority, id)` and take no lock (a plain `SELECT`).
- [ ] **Step 5: swaggerize, `bin/rails check`, commit** — `"judge pool phase 1: lease check, per-stage ceiling, two-step claim; the heartbeat renews by job and lease pair"`

---

### Task 8: The timeline and progress events (slice 1.4, first part)

**Files:**
- Create: migration `create_judge_job_events`, `app/models/judge_job_event.rb`, `app/services/judge_pool/progress.rb`, `app/services/judge_pool/live_writer.rb`, `app/controllers/judge/v1/jobs_controller.rb`, `test/models/judge_job_event_test.rb`, `test/services/judge_pool/progress_test.rb`, `spec/requests/judge/v1/progress_spec.rb`
- Modify: `app/models/job.rb` (`take_oldest_waiting_job`, `report`, `clean_old_job`), `app/services/judge_pool/claim.rb` (the `claimed` event), `app/controllers/graders_controller.rb` (Clear All), `config/routes.rb`, ledger

**Interfaces:**
- Consumes: `Lease.check` / `extend!`, `Ceiling` (Task 7); `ActiveRecordSink#compiled`, `#testcase`; `CafeJudge::CompileResult`, `CafeJudge::TestcaseResult`.
- Produces:
  - Table `judge_job_events`: `job_id`, `attempt` (integer, default 0), `judge_worker_id` (null), `seq` (integer, null), `event_type` (string), `at` (datetime), `payload` (json); unique index `(job_id, attempt, seq)`; index `(job_id, id)`.
  - `JudgeJobEvent.append(job, type:, payload: {}, worker: nil, seq: nil, at: Time.current) → JudgeJobEvent | nil` — never raises: any error is logged and nil returned; does nothing when the table does not exist (`JudgeJobEvent.table_present?`, checked once per process). A duplicate `(job, attempt, seq)` returns nil.
  - Legacy timeline: `Job.take_oldest_waiting_job` appends `claimed` with `{grader_process_id:, box_id:, worker_id:}` after its transaction; `Job#report` appends `completed` with `{status:, result:}`.
  - `Job.clean_old_job` and *Clear All* delete the events of the jobs they delete (one `DELETE … WHERE job_id IN (…)` per batch of ids, before the jobs).
  - `JudgePool::Invalid < StandardError` (→ 422, `{error:, details: [...]}`).
  - `JudgePool::LiveWriter.new(job)` with `#compiled(ok:, compiler_message:)` and `#testcase(testcase_id:, fields:)`, both through `ActiveRecordSink.new(submission, dataset: job's dataset)`; `#testcase` returns without writing when the testcase row no longer exists. `JudgePool.writer_for(job)` returns it (Task 13 adds the shadow writer).
  - `JudgePool::Progress.new(job_id, worker:, token:, events:).call → :ok | :lost` — one transaction, row locked. `Lease.check` failing → `:lost`, nothing written, one `Rails.logger.warn` line with the reason. Otherwise, per event in the order given: skip it when `(attempt, seq)` exists; store it; apply it:

    | `type` | Required payload | Effect |
    |---|---|---|
    | `claimed` | — | none |
    | `compiled` | `ok` (boolean), `compiler_message` (string) | `writer.compiled`; `deadline_at = now + Ceiling::WAIT_S` |
    | `run_started` | — | `deadline_at = now + Ceiling.run_s(envelope)` |
    | `testcase` | `testcase_id` (in the snapshot), `result` (an `Evaluation.results` key other than `waiting`) | `writer.testcase` with `result`, `time` ← `time_ms`, `memory` ← `memory_kb`, `score`, `result_text` cut to 250, `isolate_message` cut to 255 |
    | `note` | `text` | text cut to 1,024 bytes |

    then `Lease.extend!`. Raises `Invalid`, writing nothing, for: `events` not an array of 1 to 500 objects; an event with no positive integer `seq`; an unknown `type`; a missing required field; a `testcase_id` outside the snapshot.
  - `POST /judge/v1/jobs/:id/progress` body `{lease: String, events: [{seq:, type:, at:, …payload}]}` → 200 `{ok: true}`; 409 `{error: "lost"}`; 422; 404 for an id that is not a `grade` job.

- [ ] **Step 1: Tests** (`progress_test.rb`; `sim` is a `JudgeAgentSim`, `leased` claims one poolable job and returns `[job, token]`)

```ruby
test 'T4: events are stored once and extend the lease' do
  job, token = leased; job.update_columns(lease_expires_at: 10.seconds.from_now)
  2.times { assert_equal :ok, progress(job, token, [{seq: 1, type: 'note', text: 'cache miss'}]) }
  assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'note').count
  assert_in_delta 120, job.reload.lease_expires_at - Time.current, 2
end
test 'compiled sets today\'s fields and restarts the deadline for the wait' do
  job, token = leased
  progress(job, token, [{seq: 1, type: 'compiled', ok: true, compiler_message: 'w' * 20_000, elapsed_ms: 900}])
  sub = Submission.find(job.arg)
  assert_equal 'compilation_success', sub.status; assert_equal 15_000, sub.compiler_message.length
  assert_in_delta 600, job.reload.deadline_at - Time.current, 2
end
test 'a failed compile is a compilation error with 0 points' do
  job, token = leased; progress(job, token, [{seq: 1, type: 'compiled', ok: false, compiler_message: 'error: x'}])
  sub = Submission.find(job.arg); assert_equal 'compilation_error', sub.status; assert_equal 0, sub.points
end
test 'testcase events arriving twice and out of order leave one row each' do
  job, token = leased; ids = job.envelope.dig('dataset', 'testcases').map { |t| t['id'] }
  evs = ids.each_with_index.map { |id, i| {seq: i + 1, type: 'testcase', testcase_id: id, result: 'correct', time_ms: 12, memory_kb: 900, score: 1} }
  progress(job, token, evs.reverse); progress(job, token, evs)
  assert_equal ids.sort, Evaluation.where(submission_id: job.arg).pluck(:testcase_id).sort
  assert_equal ids.size, JudgeJobEvent.where(job_id: job.id, event_type: 'testcase').count
end
test 'run_started restarts the deadline for the run' do
  job, token = leased; progress(job, token, [{seq: 1, type: 'run_started'}])
  assert_in_delta JudgePool::Ceiling.run_s(job.envelope), job.reload.deadline_at - Time.current, 2
end
test 'a testcase outside the snapshot rejects the whole request' do
  job, token = leased; good = job.envelope.dig('dataset', 'testcases', 0, 'id')
  assert_raises(JudgePool::Invalid) { progress(job, token, [{seq: 1, type: 'testcase', testcase_id: good, result: 'correct'}, {seq: 2, type: 'testcase', testcase_id: 0, result: 'correct'}]) }
  assert_empty Evaluation.where(submission_id: job.arg); assert_empty JudgeJobEvent.where(job_id: job.id, attempt: 1).where.not(seq: nil)
end
test 'T5: a stale lease writes nothing' do
  job, token = leased
  assert_equal :lost, progress(job, 'x' * 32, [{seq: 1, type: 'note', text: 'late'}])
  assert_equal :lost, JudgePool::Progress.new(job.id, worker: other_worker, token: token, events: [{seq: 1, type: 'note', text: 'x'}]).call
  assert_empty JudgeJobEvent.where(job_id: job.id, event_type: 'note')
end
test 'a testcase deleted from the database is on the timeline and writes no evaluation' do
  job, token = leased; id = job.envelope.dig('dataset', 'testcases', 0, 'id'); Testcase.find(id).destroy
  assert_equal :ok, progress(job, token, [{seq: 1, type: 'testcase', testcase_id: id, result: 'correct'}])
  assert_empty Evaluation.where(submission_id: job.arg, testcase_id: id)
end
test 'a new attempt starts again at seq 1' do
  job, token = leased; progress(job, token, [{seq: 1, type: 'note', text: 'a'}])
  job.update_columns(status: Job.statuses[:wait], updated_at: 2.minutes.ago); _, token2 = leased(job)
  assert_equal :ok, progress(job, token2, [{seq: 1, type: 'note', text: 'b'}])
  assert_equal 2, JudgeJobEvent.where(job_id: job.id, event_type: 'note').count
end
# judge_job_event_test.rb
test 'the legacy claim and report are on the timeline' do
  Job.delete_all; sub = submissions(:add1_by_admin); j = sub.add_judge_job(datasets(:ds_add), 0, route: :legacy)
  got = Job.take_oldest_waiting_job(grader_processes(:one)); got.report(EngineResponse::Result.success)
  assert_equal %w[claimed completed], JudgeJobEvent.where(job_id: j.id).order(:id).pluck(:event_type)
end
test 'append never raises and a missing table writes nothing' do
  JudgeJobEvent.stub(:table_present?, false) { assert_nil JudgeJobEvent.append(jobs(:job_waiting), type: 'claimed') }
  JudgeJobEvent.stub(:create!, ->(*) { raise ActiveRecord::StatementInvalid, 'boom' }) { assert_nil JudgeJobEvent.append(jobs(:job_waiting), type: 'claimed') }
end
test 'clean_old_job and Clear All take the events with the jobs' do
  j = jobs(:job_error); JudgeJobEvent.append(j, type: 'completed'); j.update_columns(updated_at: 31.days.ago)
  Job.clean_old_job; assert_empty JudgeJobEvent.where(job_id: j.id)
end
```

- [ ] **Step 2: rswag `progress_spec.rb`** — 200, 409, 422 (with `details`), 404, 401, each with its schema; the request schema lists the five event types and their payload fields.
- [ ] **Step 3: Run, expect failures; implement.** A claim now appends `claimed` (server-written, `seq` NULL, payload `{attempt:}`).
- [ ] **Step 4: Count the cost on the legacy path.** In `test/engine/grader_chain_test.rb` style, one legacy submission with N testcases: the timeline adds 2 inserts per job, so 2 × (N + 2). Record the number for N = 14 in the ledger with the peak rate of spec §3 (77 submissions a minute). Then the replay; ledger row.
- [ ] **Step 5: swaggerize, `bin/rails check`, commit** — `"judge pool phase 1: judge_job_events; progress events under the lease rules; the legacy claim and report are on the timeline"`

---

### Task 9: Complete, scoring from the snapshot, release, the failure report (slice 1.4, second part)

**Files:**
- Create: `app/models/score_math.rb`, `app/services/judge_pool/snapshot_scorer.rb`, `attempt.rb`, `complete.rb`, `faults.rb`, `test/models/score_math_test.rb`, `test/engine/scorer_pin_test.rb`, `test/services/judge_pool/{snapshot_scorer,complete,faults}_test.rb`, `spec/requests/judge/v1/complete_spec.rb`, `spec/requests/judge/v1/release_spec.rb`
- Modify: `app/engine/scorer.rb` (uses `ScoreMath`), `app/controllers/judge/v1/jobs_controller.rb`, `config/routes.rb`, ledger

**Interfaces:**
- Consumes: `Lease.check`, `JudgeJobEvent.append`, `JudgePool.writer_for`, `CafeJudge::Failure.domain`, `JudgeRouting`, `Submission#add_judge_job`.
- Produces:
  - `ScoreMath.points(score_type, rows) → BigDecimal` and `ScoreMath.grading_text(rows) → String`; `rows` are `{testcase_id:, group:, code_name:, weight:, score:, result:}` (result an `Evaluation.results` key). The three strategies and the text are the code of `Scorer` moved, sorted as `Scorer#sorted_evaluation` sorts (group, code name, testcase id). Raises `ScoreMath::ZeroWeight` where `Scorer` raises "All testcase weights are zero"; `Scorer` rescues it into the same `GraderError` and message as today.
  - `JudgePool::SnapshotScorer.new(envelope, results).call → {points:, grading_text:, max_time:, max_mem:}` — `results` are `{testcase_id:, result:, score:, time:, memory:}`; group, code name, weight and score type come from the envelope. A snapshot with no testcases gives `{points: 0, grading_text: 'No testcase', max_time: nil, max_mem: nil}`. Points are clamped as `Scorer#normalize_point_for_storage` does (make that method public or move it to `ScoreMath`).
  - `JudgePool::Attempt` (all on a locked row, inside the caller's transaction):
    - `.clear!(job)` — non-shadow: delete the submission's evaluations, submission `status: submitted`, `points`, `grader_comment`, `graded_at`, `compiler_message` nil. Shadow: Task 13.
    - `.requeue!(job, spend:, exclude: nil)` — `clear!`; `status: wait`, `judge_worker_id` kept for the timeline, `spent_attempts + 1` when `spend` is true and unchanged when it is false, the worker id appended to `excluded_worker_ids` when `exclude` is given. When `spend` is true and `spent_attempts` reaches 3: `.fail!` instead. (Corrected during the build: this said `attempts − 1` when `spend` is false and `attempts >= 3`, which would repeat an event key; `attempts` now only goes up. Decision log 2026-12-25, entry 14.)
    - `.fail!(job, result:, message_for_user: nil)` — `status: error`, `result` cut to 255; non-shadow: `submission.set_grading_error(message_for_user || JudgePool::GRADING_ERROR_FOR_USER)`.
    - `JudgePool::GRADING_ERROR_FOR_USER = 'Internal grading error after 3 retries, please rejudge.'` (the legacy path's sentence).
  - `JudgePool::Faults.apply!(job, worker, failure) → Symbol` (the transition applied), by `CafeJudge::Failure.domain(failure['class'])`:

    | domain | transition | effect |
    |---|---|---|
    | `:job` | T9 | `Attempt.requeue!(job, spend: true, exclude: worker.id)`; at the third attempt the student sees `failure['message_for_user']` when given |
    | `:worker` | T10 | `requeue!(spend: false)`; `worker.last_failure = failure` |
    | `:capability` | T10a | `requeue!(spend: false)`; `worker.last_failure = failure` |
    | `:server` | — (ruling 11) | `requeue!(spend: false)` |
    | `:dataset`, class not `file_gone`, or `file_gone` with `resnapshot_of_id` set | T11 | dataset quarantined (`judge_quarantined_at`, reason `"<class>: <message>"` cut to 255, with `Current.actor_note` naming the worker); `requeue!(spend: false)` |
    | `:dataset`, a first `file_gone` | T11 | job `error`, `result: 'file gone; snapshot renewed'`; a new generation with a fresh envelope and `resnapshot_of: job` (through a keyword of `add_judge_job`, `resnapshot_of:`, passed on to `Job.add_grade_job`); no quarantine |

    It appends a `failed` event with the whole report (strings cut: `message` 2,000 characters, `message_for_user` 250, `agent_log_tail` 8,192 bytes, `exception` 1,000).
  - `JudgePool::Complete.new(job_id, worker:, token:, body:).call → Data(status: Integer, body: Hash)` — one transaction, row locked:
    1. Job already `success`, `lease_token == token`, same worker, and `body['outcome']` equals the outcome stored in its `completed` event → 200 `{ok: true}`, nothing written.
    2. `Lease.check` fails → 409 `{error: 'lost'}`.
    3. `outcome: 'done'`:
       - live testcase ids of the job's dataset ≠ snapshot ids → T7: job `error`, `result: 'dataset changed during grading'`; `submission.add_judge_job(dataset, priority)`; 200 `{ok: true, regraded: true}`. (Shadow: row `superseded`, no new job.)
       - else snapshot ids with no result → T6a: 422 `{error: 'results missing', missing: [ids]}`; nothing changes.
       - else score: `SnapshotScorer`; on `ScoreMath::ZeroWeight` → T6b: job `error` with the message, `set_grading_error(message)`, 200. Otherwise T6: `submission.set_grading_complete(points, text, max_time, max_mem)`, job `success`.
    4. `outcome: 'compilation_error'` → T8: 422 unless the submission is `compilation_error`; job `success`.
    5. `outcome: 'infrastructure_error'` → 422 unless `failure.class` is in `CafeJudge::Failure::CLASSES` and `failure.phase` in `PHASES`; `Faults.apply!`; 200 `{ok: true, transition: …}`.
    6. Any other outcome → 422.
    Every 200 that changes the job appends a `completed` event `{outcome:, max_runtime_ms:, peak_memory_kb:}`; the lease token is kept on the row.
  - `JudgePool::Release.new(job_id, worker:, token:).call → Integer status` — T17: lease check (409), `Attempt.requeue!(job, spend: false)`, a `released` event, 200.
  - Routes: `POST /judge/v1/jobs/:id/complete`, `/release`.

- [ ] **Step 1: Pin the legacy scorer before touching it** (`scorer_pin_test.rb`, written and passing on the unchanged `Scorer`): for each score type (`sum`, `group_min`, `raw_sum`) a submission with evaluations built in the test — mixed groups with a nil group, unequal weights inside one group, a nil score, results `correct`, `wrong`, `partial`, `time_limit`, `grader_error` — assert the exact `points`, `grader_comment` (with its `[…]` grouping), `max_runtime`, `peak_memory`; all weights zero gives a grading error with the message of today; evaluations missing gives "Evaluations are missing, please rejudge."
- [ ] **Step 2: `score_math_test.rb` and `snapshot_scorer_test.rb`.** `ScoreMath` on plain rows gives the numbers of Step 1. `SnapshotScorer`: the snapshot's weights win over the live testcases' (change a live weight after enqueue: the points do not move); no testcases → 0 and 'No testcase'; a score above the column's maximum is clamped.
- [ ] **Step 3: `complete_test.rb`** — one test per row, named by its transition:

```ruby
test 'T6: done scores from the snapshot and a repeated complete is a no-op' do
  job, token = leased_and_run(result: 'correct')            # helper: compiled ok + a testcase event for every snapshot testcase
  r = complete(job, token, outcome: 'done', max_runtime_ms: 812, peak_memory_kb: 10_240)
  assert_equal 200, r.status; sub = Submission.find(job.arg)
  assert_equal 'done', sub.status; assert_equal 100, sub.points; assert job.reload.success?
  graded_at = sub.graded_at
  travel 5.seconds do
    assert_equal 200, complete(job, token, outcome: 'done').status
    assert_equal graded_at, sub.reload.graded_at
  end
  assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'completed').count
end
test 'T6: a snapshot with no testcases is done, 0 points, No testcase'
test 'T6a: results missing is a 422 that lists the ids and changes nothing'
test 'T6b: all weights zero ends the job with the scorer\'s message, answered 200'
test 'T7: a testcase added to the live dataset starts a new generation' do
  job, token = leased_and_run(result: 'correct'); ds = Dataset.find(job.dataset_id)
  ds.testcases.create!(num: 99, weight: 10, group: 1)
  r = complete(job, token, outcome: 'done'); assert_equal 200, r.status; assert r.body[:regraded]
  assert job.reload.error?; assert_equal 'dataset changed during grading', job.result
  sub = Submission.find(job.arg); refute_equal job.id, sub.current_job_id; assert_equal 'submitted', sub.status
end
test 'T7 before T6a: a testcase deleted mid-job starts a new generation, not a 422' do
  job, token = leased; tcs = job.envelope.dig('dataset', 'testcases').map { |t| t['id'] }
  Testcase.find(tcs.first).destroy
  progress(job, token, tcs.each_with_index.map { |id, i| {seq: i + 1, type: 'testcase', testcase_id: id, result: 'correct', score: 1} })
  assert complete(job, token, outcome: 'done').body[:regraded]
end
test 'T8: compilation_error completes after a failed compile, and is refused without one'
test 'T5: a complete with a stale lease is 409 and writes nothing'
test 'T16: after a rejudge the old job\'s complete is 409 and none of its rows survive' do
  job, token = leased_and_run(result: 'wrong'); sub = Submission.find(job.arg)
  sub.add_judge_job(Dataset.find(job.dataset_id))
  assert_equal 409, complete(job, token, outcome: 'done').status
  assert_empty sub.reload.evaluations; assert_equal 'submitted', sub.status
end
test 'T17: release returns the job unspent and clean' do
  job, token = leased_and_run(result: 'correct', upto: 1)
  assert_equal 200, release(job, token); job.reload
  assert job.wait?; assert_equal [1, 0], [job.attempts, job.spent_attempts]; assert_empty Evaluation.where(submission_id: job.arg) # corrected during the build: a release leaves attempts (claims) at 1 and spent_attempts at 0
  assert_equal 'submitted', Submission.find(job.arg).status
end
```
  `faults_test.rb`:
```ruby
test 'T9: a job fault excludes the worker and spends the attempt; the third ends in a grading error' do
  job, token = leased
  complete(job, token, outcome: 'infrastructure_error', failure: {class: 'agent_exception', phase: 'run', message: 'boom', message_for_user: 'Tell the staff.'})
  job.reload; assert job.wait?; assert_equal [1, 1], [job.attempts, job.spent_attempts]; assert_includes job.excluded_worker_ids, worker.id # corrected during the build: claims and tries used are two counters
  2.times { job.update_columns(updated_at: 2.minutes.ago); _, t = leased(job); complete(job, t, outcome: 'infrastructure_error', failure: {class: 'isolate_failed', phase: 'run', message: 'XX', message_for_user: 'Tell the staff.'}) }
  assert job.reload.error?; sub = Submission.find(job.arg)
  assert_equal 'grader_error', sub.status; assert_equal 'Tell the staff.', sub.grader_comment
end
test 'T9 without a message for the user shows the legacy sentence'
test 'T10: a worker fault returns the job unspent, excludes nobody, and is the worker\'s last failure' do
  job, token = leased; complete(job, token, outcome: 'infrastructure_error', failure: {class: 'disk_full', phase: 'fetch', message: 'ENOSPC'})
  job.reload; assert job.wait?; assert_equal [1, 0], [job.attempts, job.spent_attempts]; assert_empty job.excluded_worker_ids # corrected during the build
  assert_equal 'disk_full', worker.reload.last_failure['class']; refute worker.paused
end
test 'T10a: net_gate_missing returns the job unspent and pauses nothing'
test 'T11: initializer_failed quarantines the dataset; its jobs wait unspent and unclaimed' do
  job, token = leased; other = enqueue_poolable(same_dataset: true)
  complete(job, token, outcome: 'infrastructure_error', failure: {class: 'initializer_failed', phase: 'init', message: 'exit 1'})
  ds = Dataset.find(job.dataset_id); assert ds.judge_quarantined_at; assert_match(/\Ainitializer_failed: exit 1/, ds.judge_quarantine_reason)
  assert_equal 0, job.reload.spent_attempts; assert_empty sim.claim(max: 5)[:jobs]; assert other.reload.wait?
  assert AuditLog.where(auditable: ds).last.actor_note.include?(worker.name)
end
test 'T11: a first file_gone renews the snapshot; a second quarantines' do
  job, token = leased
  complete(job, token, outcome: 'infrastructure_error', failure: {class: 'file_gone', phase: 'fetch', message: '410'})
  assert job.reload.error?; newer = Job.find(Submission.find(job.arg).current_job_id)
  assert_equal job.id, newer.resnapshot_of_id; assert_nil Dataset.find(job.dataset_id).judge_quarantined_at
  _, t2 = leased(newer); complete(newer, t2, outcome: 'infrastructure_error', failure: {class: 'file_gone', phase: 'fetch', message: '410'})
  assert Dataset.find(job.dataset_id).judge_quarantined_at; assert newer.reload.wait?
end
test 'an unknown class or phase is 422 and changes nothing'
test 'the failure report is on the timeline, with its long strings cut'
```
  Write out every test named above without a body in the same style; each asserts the effects listed for its transition in spec §7.8.

- [ ] **Step 4: Run, expect failures; implement** `ScoreMath`, point `Scorer` at it, then the services and the controller actions.
- [ ] **Step 5: `scorer_pin_test.rb` passes unchanged**, then the replay (the scorer is on the replay path); ledger row.
- [ ] **Step 6: rswag `complete_spec.rb`, `release_spec.rb`** — request schemas for the three outcomes (the failure report with its `class` and `phase` enums taken from `CafeJudge::Failure`), responses 200, 409, 422 (`missing` on the T6a form), 404, 401.
- [ ] **Step 7: swaggerize, `bin/rails check`, commit** — `"judge pool phase 1: complete, release and the failure report; the score is computed on the server from the snapshot"`

---

### Task 10: The lease sweep and the record of recurring runs (slice 1.4, third part)

**Files:**
- Create: migration `create_judge_task_runs`, `app/models/judge_task_run.rb`, `app/services/judge_pool/sweep.rb`, `test/models/judge_task_run_test.rb`, `test/services/judge_pool/sweep_test.rb`
- Modify: `config/recurring.yml`, `CHANGELOG.md`

**Interfaces:**
- Consumes: `JudgePool::Attempt`, `JudgeRouting.pool?`, `JudgeRouting.convert_to_legacy!(job, locked: true)`.
- Produces:
  - Table `judge_task_runs`: `name` (unique), `last_run_at`, `last_result` (json).
  - `JudgeTaskRun.record(name) { … } → the block's value` — runs the block, then upserts the row with the time and the block's value when it is a Hash; if the block raises, nothing is recorded and the error propagates. `JudgeTaskRun.last_run(name) → Time | nil` (nil also when the table is missing).
  - `JudgePool::Sweep.run!(now: Time.current) → {requeued:, failed:, converted:, ceiling:}` — for each `grade` job in `process` with `lease_expires_at < now` or `deadline_at < now` (two indexed queries for ids, then each id in its own transaction with the row locked and the condition checked again):
    - ceiling passed (checked first) → T14: `Attempt.requeue!(job, spend: true, exclude: job.judge_worker_id)`, a `swept` event `{reason: 'ceiling', class: 'timeout'}`; at the third attempt the job fails with `result: 'timeout: ceiling passed'`.
    - lease expired, shadow or still routed to the pool → T12: `Attempt.requeue!(job, spend: true)`, a `swept` event `{reason: 'lease'}`.
    - lease expired, non-shadow, no longer routed → T13: `convert_to_legacy!`, a `converted` event.
    A job's own `lost` notice needs nothing here: its lease token no longer passes `Lease.check`, so the worker's next heartbeat lists it.
  - `config/recurring.yml`, production: `judge_lease_sweep: command: "JudgeTaskRun.record('judge_lease_sweep') { JudgePool::Sweep.run! }"`, `schedule: every minute`; and `grader_job_reclaim`'s command wrapped the same way (`'grader_job_reclaim'`), its schedule unchanged.

- [ ] **Step 1: Tests**

```ruby
test 'T12: an expired lease returns the job as the same generation with the same envelope' do
  job, _ = leased_and_run(result: 'correct', upto: 1); env = job.envelope
  job.update_columns(lease_expires_at: 1.second.ago)
  assert_equal({requeued: 1, failed: 0, converted: 0, ceiling: 0}, JudgePool::Sweep.run!)
  job.reload; assert job.wait?; assert_equal [1, 1], [job.attempts, job.spent_attempts]; assert_equal env, job.envelope # corrected during the build: two counters
  assert_equal job.id, Submission.find(job.arg).current_job_id; assert_empty Evaluation.where(submission_id: job.arg)
end
test 'T12: the third expiry is a grading error' do
  job, _ = leased; job.update_columns(spent_attempts: 2, lease_expires_at: 1.second.ago) # corrected during the build: the limit counts spent_attempts, so two are used and this expiry is the third
  JudgePool::Sweep.run!; assert job.reload.error?; assert_equal 'grader_error', Submission.find(job.arg).status
end
test 'T12 then T5: the first worker\'s late progress is 409 after a second worker claimed' do
  job, token = leased; job.update_columns(lease_expires_at: 1.second.ago); JudgePool::Sweep.run!
  _, token2 = leased(job, worker: other_worker)
  assert_equal :lost, progress(job, token, [{seq: 9, type: 'note', text: 'late'}])
  assert_equal :ok, JudgePool::Progress.new(job.id, worker: other_worker, token: token2, events: [{seq: 1, type: 'note', text: 'mine'}]).call
end
test 'T13: an expired lease after the dial went to 0 becomes a legacy generation' do
  job, _ = leased; set 'judge.pool_share', '0'; assert job.reload.process?          # reconcile left the leased job
  job.update_columns(lease_expires_at: 1.second.ago)
  assert_equal 1, JudgePool::Sweep.run![:converted]
  assert job.reload.error?; assert_equal 'converted to legacy', job.result
  assert Job.find(Submission.find(job.arg).current_job_id).jt_compile?
end
test 'T14: a renewed lease does not save a job past its ceiling' do
  job, token = leased; job.update_columns(deadline_at: 1.second.ago, lease_expires_at: 100.seconds.from_now)
  assert_equal 1, JudgePool::Sweep.run![:ceiling]; job.reload
  assert job.wait?; assert_includes job.excluded_worker_ids, worker.id
  assert_includes sim.heartbeat(jobs: [{job_id: job.id, lease: token}])[:lost], job.id
end
test 'a job renewed between the scan and the lock is left alone'      # stub: the row's lease is extended before the second read
test 'legacy jobs in process are not touched'
# judge_task_run_test.rb
test 'record stores the time and the result; a raising block records nothing' do
  assert_equal({requeued: 0}, JudgeTaskRun.record('t') { {requeued: 0} })
  assert_in_delta Time.current, JudgeTaskRun.last_run('t'), 2
  travel 1.minute do
    assert_raises(RuntimeError) { JudgeTaskRun.record('t') { raise 'x' } }
    assert_in_delta 1.minute.ago, JudgeTaskRun.last_run('t'), 2
  end
end
```
  One more test loads `config/recurring.yml` and asserts both production commands parse as Ruby (`RubyVM::InstructionSequence.compile`) and name `JudgeTaskRun.record`.

- [ ] **Step 2: Run, expect failures; implement.**
- [ ] **Step 3: `CHANGELOG.md`** `### Added`: the one-minute `judge_lease_sweep` recurring task (needs a Solid Queue worker on the web host; a host without one must keep the dial at 0).
- [ ] **Step 4: `bin/rails check`, commit** — `"judge pool phase 1: one-minute lease sweep with a per-stage ceiling; recurring runs are recorded"`

---

### Task 11: Fault escalation, quarantine release, Send to legacy (slice 1.5a, server logic)

**Files:**
- Create: `app/services/judge_pool/quarantine.rb`, `test/services/judge_pool/quarantine_test.rb`
- Modify: `app/services/judge_pool/faults.rb`, `app/services/judge_pool/sweep.rb` (escalation after a T14), `app/models/judge_routing.rb`

**Interfaces:**
- Produces:
  - `JudgePool::Quarantine.set!(dataset, reason:, note:)` — the two columns, inside a block that sets `Current.actor_note = note` when no user is present, so the `Dataset` audit row names who did it. `Faults` (Task 9) is changed to call it.
  - `JudgePool::Quarantine.release!(dataset)` — clears both columns (T19; audited through `Dataset`'s `audited` list, the admin as the actor). Its waiting jobs need no change: the claim filter reads the column.
  - `JudgePool::Quarantine.escalate!(job, failure_class)` — called after every job-domain fault (T9, T14): if `failed` or `swept` events of that class exist for at least three different jobs of the same dataset within the last 10 minutes (this one included), quarantine the dataset with reason `"3 jobs failed with <class> within 10 minutes"`. Returns true when it quarantined.
  - `JudgePool::Quarantine.list → Array<{dataset:, since:, reason:, waiting:, reports:}>` — for the page: each quarantined dataset, the count of its waiting `grade` jobs, and its last three failure reports.
  - `JudgeRouting.send_to_legacy!(jobs) → Integer` — T15a: `convert_to_legacy!` for each; one `AuditLog.record!(auditable: Current.user, action: 'send_to_legacy', object_changes: {'converted_count' => [nil, n], 'requires' => [nil, list]})` when n > 0.
  - `JudgeRouting.unclaimable(now: Time.current) → Array<{requires: [String], count: Integer, job_ids: [Integer]}>` — waiting non-shadow `grade` jobs older than 5 minutes whose `requires` is not a subset of the capabilities of any worker that is live, not revoked and not paused; grouped by `requires`.

- [ ] **Step 1: Tests**

```ruby
test 'three job faults of one class from three jobs of one dataset quarantine it' do
  3.times do |i|
    job, token = leased(enqueue_poolable(same_dataset: true, n: i))
    complete(job, token, outcome: 'infrastructure_error', failure: {class: 'isolate_failed', phase: 'run', message: 'XX'})
    assert_equal i == 2, Dataset.find(job.dataset_id).judge_quarantined_at.present?
  end
end
test 'three faults of one job, or of three classes, or spread over 11 minutes, do not'
test 'T19: release makes the dataset\'s waiting jobs claimable again and is audited' do
  ds = quarantined_dataset; j = enqueue_poolable(dataset: ds); assert_empty sim.claim(max: 1)[:jobs]
  Current.set(user: users(:admin)) { JudgePool::Quarantine.release!(ds) }
  assert_equal [j.id], sim.claim(max: 1)[:jobs].map { |e| e.dig(:job, :id) }
  assert_equal users(:admin).id, AuditLog.where(auditable: ds).last.user_id
end
test 'a job no live worker can take is listed after 5 minutes, by what it requires' do
  j = enqueue_poolable(requires: %w[lang:cpp net]); sim.heartbeat                      # the worker has no net
  assert_empty JudgeRouting.unclaimable
  travel 5.minutes + 1.second do
    sim.heartbeat
    assert_equal [{requires: %w[lang:cpp net], count: 1, job_ids: [j.id]}], JudgeRouting.unclaimable
  end
end
test 'a worker whose heartbeat is a minute old does not count as able'
test 'T15a: Send to legacy converts with the pool route off and writes one audit row' do
  set 'judge.pool_share', '100'; j = enqueue_poolable
  Current.set(user: users(:admin)) { assert_equal 1, JudgeRouting.send_to_legacy!([j]) }
  assert j.reload.error?; assert Job.find(Submission.find(j.arg).current_job_id).jt_compile?
  assert_equal 'send_to_legacy', AuditLog.last.action
end
```

- [ ] **Step 2: Run, expect failures; implement.**
- [ ] **Step 3: `bin/rails check`, commit** — `"judge pool phase 1: dataset quarantine by escalation, release, and Send to legacy"`

---

### Task 12: The Graders page (slice 1.5, with the quarantine list of 1.5a)

**Files:**
- Create: `app/services/judge_pool/health.rb`, `app/views/graders/_judge_health.html.haml`, `_judge_quarantine.html.haml`, `job.html.haml`, `test/services/judge_pool/health_test.rb`, `test/system/judge_workers_test.rb`
- Modify: `app/views/graders/_judge_workers.html.haml`, `app/views/graders/index.html.haml`, `app/controllers/graders_controller.rb`, `app/controllers/judge_workers_controller.rb`, `config/routes.rb`, `app/helpers/audit_logs_helper.rb` (`send_to_legacy` badge), `test/controllers/graders_controller_test.rb`, `test/controllers/judge_workers_controller_test.rb`, `CHANGELOG.md`

**Interfaces:**
- Consumes: `JudgeWorker`, `JudgeTaskRun.last_run`, `JudgeRouting.unclaimable`, `.send_to_legacy!`, `JudgePool::Quarantine.list`, `.release!`, `JudgeJobEvent`.
- Produces:
  - `JudgePool::Health.lines(now: Time.current) → Array<Data(level: :ok | :red, key: Symbol, text: String, detail:)>`; red lines, each only when its condition holds:

    | key | condition | text |
    |---|---|---|
    | `:sweep` | `grade` jobs exist in `wait` or `process`, or a worker is not revoked; and the last `judge_lease_sweep` run is nil or over 5 minutes old | "The lease sweep last ran <time ago / never>. Is a Solid Queue worker running on this host?" |
    | `:reclaim` | the last `grader_job_reclaim` run is over 30 minutes old (nil is not red in development) | "The legacy job reclaim last ran <time ago>." |
    | `:no_worker` | `grade` jobs wait and no worker has sent a heartbeat for a minute | "<n> grade jobs are waiting and no judge worker is connected." |
    | `:unclaimable` | `JudgeRouting.unclaimable` is not empty | one line per group: "<n> jobs need <requires> and no connected worker has it." with the *Send to legacy* button |
    | `:net_gate` | a live worker's `last_failure` class is `net_gate_missing` and its capabilities lack `net` | "<worker> lost its network gate." |
    | `:quarantine` | a dataset is quarantined | "<n> datasets are held out of the pool." |

    With no red line it returns one `:ok` line, "Judge pool: nothing needs attention", and the page shows it only when a worker exists.
  - Workers card (extends Task 1's partial): per row name, agent and protocol versions, capabilities as small badges, runners busy / total, disk free (red under `GraderProcess::LOW_DISK_MB`), last heartbeat ("12 s ago", grey when not live), the ids of its jobs in `process` linking to their timelines, last failure (class and time, the report in a collapsible block), "Paused by <who>: <reason>" for the manual flag and "Paused itself: <reason>" for the automatic one, side by side when both hold. Controls in the `more_horiz` menu: Pause (asks for a reason) / Resume (clears the manual flag only), Edit limits (max concurrency, max runners per job, allowed kinds; a small form in a modal), Rotate token, Revoke.
  - `GradersController#job` — `GET /grader_processes/jobs/:id`: the job's row (kind, state, the claim count `attempts` and the tries used `spent_attempts` out of 3 (corrected during the build: the plan had one counter), generation current or not, dataset, worker), then its events in `id` order, one row each: time, claim count (the event's `attempt`), worker, type, and the payload rendered per type (a `testcase` row shows result, CPU and wall milliseconds, memory; a `failed` row shows class, phase, message, exception and the log tail in `content_tag(:pre, …)`). Works for legacy jobs (two rows). `GET /grader_processes/jobs/:id/envelope` — the stored envelope as a JSON download named `job-<id>-envelope.json`, 404 for a job without one. Every job id on the Graders page (the error list, a worker's current jobs) links to the timeline.
  - Actions: `POST /grader_processes/send_to_legacy` (`job_ids[]`; only ids `JudgeRouting.unclaimable` lists now are converted), `POST /grader_processes/release_dataset/:dataset_id`. Both answer with a toast.
  - Queue Status card: a fourth tile, "Grade", `@wait_count['grade']`.

- [ ] **Step 1: `health_test.rb`** — one test per key: the condition false gives no such line, true gives it with the numbers in the text; plus "no worker and no grade job: no lines at all" and "the sweep line is red when the run is 6 minutes old and not when 4".
- [ ] **Step 2: Controller tests** — the index for an admin with: no workers (the workers card with *New worker* is there, the health line and the quarantine and shadow cards are not); one live worker (its capabilities and "s ago" shown); a manually paused and self-paused worker (both sentences); a quarantined dataset (its reason, the count of waiting jobs, *Release*); an unclaimable group (*Send to legacy* form with the job ids). Free text a worker sent (`pause_reason`, `auto_pause_reason`, a failure `message`, `agent_log_tail`, a capability string) is escaped: send `<script>x</script>` in each and `assert_select 'script', text: 'x', count: 0`. `job` shows the events in order and a failure report; a non-admin is redirected from `job`, `envelope`, `send_to_legacy`, `release_dataset`. Links inside any turbo frame on these partials carry `data-turbo="false"`. `pause` stores the reason and writes an audit row through `audited`; `resume` leaves `auto_paused_at` alone; `update` refuses a negative `max_concurrency`.
- [ ] **Step 3: Run, expect failures; implement.**
- [ ] **Step 4: One system test** (`HEADLESS=1 bin/rails test test/system/judge_workers_test.rb`): log in as admin (sync after the click, as CLAUDE.md says), create a worker, see the token once, reload and see it gone, pause it with a reason through the confirm modal, see "Paused by".
- [ ] **Step 5: Screenshots for dae** — with the dev server on a copy of the data and four hand-made workers (live, stale, paused both ways, revoked), a quarantined dataset and one failed job: the Graders page and one job timeline, saved under the scratch directory and shown at the end of the task. The styling is approved from these, not from the code.
- [ ] **Step 6: `CHANGELOG.md`** `### Added`: the health line, the Judge Workers card with its controls, quarantined datasets with *Release*, the job timeline (legacy jobs too) and the envelope download.
- [ ] **Step 7: `bin/rails check`, commit** — `"judge pool phase 1: Graders page — health line, judge workers, quarantine, job timeline"`

---

### Task 13: Shadow grading (slice 1.6)

**Files:**
- Create: migration `create_shadow_gradings`, `app/models/shadow_grading.rb`, `app/services/judge_pool/shadow_writer.rb`, `app/views/graders/_judge_shadow.html.haml`, `test/models/shadow_grading_test.rb`
- Modify: `app/models/submission.rb` (`add_judge_job`, the final-status hook), `app/services/judge_pool.rb` (`writer_for`), `attempt.rb`, `complete.rb`, `app/controllers/graders_controller.rb`, `app/views/graders/index.html.haml`, `config/recurring.yml`, `CHANGELOG.md`, ledger

**Interfaces:**
- Produces:
  - Table `shadow_gradings` (spec §7.1): `submission_id`, `job_id` (unique), `live_job_id`, `judge_worker_id`, `points` (decimal as `submissions.points`), `grader_comment`, `compile_ok` (boolean, null), `evaluations` (json: `{"<testcase id>": {result:, score:, time:, memory:}}`), `status` (`pending | graded | failed | superseded`), `diff_verdict` (`same | benign | timing | mismatch | structural`, null until diffed), `failure` (json), timestamps; index `(submission_id, status)`, `(created_at)`.
  - `JudgeRouting.shadow?(submission) → Boolean` — `submission.id % 100 < shadow_share`.
  - `ShadowGrading.enqueue(submission, dataset, live_job) → ShadowGrading | nil` (T2) — called by `add_judge_job` after it created a **legacy** compile job, outside that transaction's failure path: when `JudgeRouting.shadow?`, it builds its own envelope (`JudgePool::EnvelopeStore.build`, then `job.shadow = true` in the envelope), creates the job with `Job.add_grade_job(…, shadow: true, priority: live priority − 1)` and the row `pending`. `NotPoolable` or any other error is logged and gives nil: a shadow never stops the live grading. It never calls `add_judge_job`.
  - `add_judge_job` also marks the submission's `pending` shadow rows `superseded` right after `Job.supersede!` (T16).
  - `JudgePool::ShadowWriter.new(job)` — `#compiled` stores `compile_ok` (and, when false, `grader_comment: 'Compilation error'`, `points: 0`); `#testcase` merges one entry into `evaluations` (row locked). `JudgePool.writer_for(job)` returns it for a shadow job. Neither touches the submission or `evaluations` rows.
  - `Attempt.clear!` for a shadow job: `evaluations: {}`, `compile_ok: nil`. `Attempt.fail!` for a shadow job: row `failed` with the last failure report; the submission untouched.
  - `Complete` for a shadow job: `done` → T7's check, T6a's check against the row's `evaluations`, then `SnapshotScorer` on them → `points`, `grader_comment`, row `graded`, `ShadowGrading#diff_if_ready!`; a `ZeroWeight` → row `failed`. `compilation_error` → row `graded`.
  - `ShadowGrading#diff_if_ready! → Symbol | nil` — when the row is `graded` and the live submission is in a `GRADING_FINAL_STATUS` and `submissions.current_job_id == live_job_id`: `structural` when one side is a compile error or a grading error and the other is not; else `Replay::ReplayDiff.classify(live comment, live points, shadow comment, shadow points)` combined with `classify_testcases` (live `Evaluation` rows against the shadow's), the more severe of the two, `exact` stored as `same`. When `current_job_id` has moved on: `superseded`.
  - `ShadowGrading.diff_pending_for(submission_id)` — called from a `Submission` `after_commit` when `status` changed to a final one; returns at once without the table (`Job.pool_schema?`) and never raises.
  - `ShadowGrading.cleanup!(older_than: 90.days)`; recurring, production: `shadow_grading_cleanup`, 3am daily.
  - Shadow card on the Graders page (shown when a row exists in the last 7 days): counts per verdict and per status for 7 days, and the `mismatch` and `structural` rows, each linking to the submission and to the shadow job's timeline.

- [ ] **Step 1: Tests**

```ruby
test 'T2: a legacy submission selected by the shadow share also gets a shadow job, and nothing of it is touched' do
  set 'judge.shadow_share', '100'; sub, ds = poolable_submission
  live = sub.add_judge_job(ds); row = ShadowGrading.find_by!(submission_id: sub.id)
  assert live.jt_compile?; assert_equal live.id, row.live_job_id; assert_equal 'pending', row.status
  shadow = Job.find(row.job_id); assert shadow.shadow; assert shadow.envelope.dig('job', 'shadow')
  assert_equal live.id, sub.reload.current_job_id
  assert Job.chain_current?(sub.id, live.chain_id), 'the shadow row must not overtake the live chain'
end
test 'no shadow for a submission the dial sent to the pool, and none at share 0'
test 'a shadow job that cannot be built does not stop the live grading'
test 'shadow results never reach the submission' do
  row, job, token = leased_shadow; sub = Submission.find(row.submission_id); before = sub.attributes
  run_all(job, token, result: 'wrong'); complete(job, token, outcome: 'done')
  assert_equal before.except('updated_at'), sub.reload.attributes.except('updated_at')
  assert_empty sub.evaluations
  assert_equal 'graded', row.reload.status; assert_equal 0, row.points
end
test 'the diff runs when the second of the two finishes, whichever it is' do
  row, job, token = leased_shadow; run_all(job, token, result: 'correct'); complete(job, token, outcome: 'done')
  assert_nil row.reload.diff_verdict                     # live not final yet
  grade_live(row, result: :correct)                      # helper: evaluation rows + set_grading_complete, as the legacy scorer leaves them
  assert_equal 'same', row.reload.diff_verdict
end
test 'T→P is benign, a different score is a mismatch, a compile error on one side is structural'
test 'T12 for a shadow: three failures leave the row failed with the report and the submission untouched'
test 'T16: a rejudge supersedes the shadow job and its row'
test 'on a database without the table a submission still reaches done' do
  Job.stub(:pool_schema?, false) { assert_nothing_raised { submissions(:add1_by_admin).set_grading_complete(100, 'P', 1, 1) } }
end
```
  Write the four bodiless tests in the same style.

- [ ] **Step 2: Run, expect failures; implement.**
- [ ] **Step 3: With `judge.shadow_share` 0 the replay is unchanged**; ledger row.
- [ ] **Step 4: `CHANGELOG.md`** `### Added`: shadow grading (`judge.shadow_share`) and the shadow card.
- [ ] **Step 5: `bin/rails check`, commit** — `"judge pool phase 1: shadow grading — its own enqueue, storage and diff"`

---

### Task 14: The contract, the acceptance scenarios, the operator reference (slice 1.7)

**Files:**
- Create: `doc/Judge-Worker-Pool.md`, `test/integration/judge_pool_scenarios_test.rb`, `spec/requests/judge/v1/contract_spec.rb`
- Modify: `config/initializers/rswag_ui.rb` (second entry, "Judge API v1"), `doc/backlog.md`, `doc/judge-worker-handoff-2026-10-04.md` §1, the spec (status line and decision log), `CHANGELOG.md`, ledger

**Interfaces:**
- Consumes: everything above.
- Produces:
  - `contract_spec.rb`: every path of spec §6.2 exists in `swagger/judge/v1.yaml` with the statuses 200, 401, 426 and its own (409, 410, 422, 429); the envelope the claim returns validates against `lib/cafe_judge/envelope_schema.json`; the failure-class and phase enums in the YAML equal `CafeJudge::Failure::CLASSES` and `PHASES`; the event-type enum equals the five wire types.
  - `judge_pool_scenarios_test.rb`: the acceptance scenarios of spec §11 that need no agent, each driven through HTTP with `JudgeAgentSim`, named as in the spec's table:

    | Scenario | Transitions | Not covered by a unit test above because |
    |---|---|---|
    | A `complete` reply is lost; sent again | T6 | end to end over HTTP |
    | Progress twice and out of order | T4 | — |
    | Lease expires, second worker claims, first worker's late progress | T5, T12 | two sims |
    | Rejudge while a pool job runs; the new generation scores | T16, T1 | the whole second grading |
    | Shadow fails three times | T12, T2 | — |
    | Testcase added while a job runs | T7 | — |
    | Checker replaced while a job waits: the job still fetches the old checker by hash | 24 h retention | files endpoint + retention together |
    | Dial to 0 with jobs waiting and leased | T15, T13 | — |
    | A hung runner kept alive by heartbeats ends at its ceiling | T14 | heartbeat renewal against the ceiling |
    | Initializer fails: dataset quarantined, no worker paused, Release resumes | T11, T19 | — |
    | Lease sweep stops: health line red within 5 minutes | — | — |

    "Server restarts mid-job" and "cold cache" need a real agent: phase 2.9 (ledger).
  - `doc/Judge-Worker-Pool.md` — operator reference, deployment-neutral: what the pool is and that phase 1 ships the server side only; the four settings and the rule for changing them; the Graders page cards and every control; the health line's six lines and what to do for each; the failure classes with their fault domain and what stops (from spec §6.7 and `CafeJudge::Failure`); what quarantine means and how to release; shadow verdicts; the protocol summary with a link to `/api-docs`; deploy order (web host migrates first; a host with no Solid Queue worker keeps the dial at 0; run `judge:backfill_digests` once); rollback (dial to 0); and **the `agent.yml` key table** — for each `HostConfig` reader the `worker.yml` key of today and the `agent.yml` key of spec §9.7 (`compiler:` ↔ `compilers:`, `isolate_path` ↔ `isolate`, `directory.judge_path` ↔ `judge_dir`, `limits.checker_timeout` ↔ `checker_timeout_s`, `limits.initializer_timeout` ↔ `initializer_timeout_s`, `limits.checker_memory_mb` ↔ `checker_memory_mb`, and `isolate_options`, `compiler_options`, `process_limits`, `compile_process_limits`, `sandbox_network`, `postgres` under the same names; `checker_sandbox` has no `agent.yml` key).

- [ ] **Step 1: Write `contract_spec.rb` and the scenarios; run.** Anything red here is a defect in an earlier task: fix it there (its files, its tests) in this task's commit and say so in the ledger.
- [ ] **Step 2: The initializer census** (the phase-0 open point). Read-only, for dae to run on each judge host, command in the ledger: count the lines of the last 30 days of `log/judge.log*` that contain `init finished` and, of those, the ones that contain `exit status not judged`. Record the two counts per server in the ledger when they come back; phase 2 turns a non-zero exit into `initializer_failed` only if the second count is explained.
- [ ] **Step 3: `doc/Judge-Worker-Pool.md`**, the `/api-docs` entry, `doc/backlog.md` (issue #42 entry: slice 1.8 not built, reopen with phase 2 or after; one new entry per item of the ledger's "Open points for later phases" that has no entry yet).
- [ ] **Step 4: Spec and handoff.** Spec: status line "phase 1 built <date>"; decision-log entries for the thirteen rulings above, each marked "Claude's choice" until dae approves; §7.7's BCrypt sentence, §7.1's `type` column, §6.3's source bullet and §7.8's T7 / T6a order corrected to what was built. Handoff §1: one bullet, phase 1 built, where its plan and ledger are, what exists now and what still does not (no agent; the dial stays at 0).
- [ ] **Step 5: Ledger** — fill "What the phase proved", "Not proven on this machine", "Open points for later phases".
- [ ] **Step 6: Final gate** — `bin/rails check`; `HEADLESS=1 bin/rails test test/system/judge_workers_test.rb`; both replays (`baseline-langs.json`, `baseline-checkers.json`) with the dial at 0; `bin/rails engine:langcheck`; `bundle exec rubocop` and `bundle exec brakeman` with no new finding in the files of this phase.
- [ ] **Step 7: Commit** — `"judge pool phase 1: contract spec, acceptance scenarios, operator reference"`. Then give dae the review commands (`hg log -r 'desc("judge pool phase 1")'`, `hg diff -r <first>^ -r .`). No push.
