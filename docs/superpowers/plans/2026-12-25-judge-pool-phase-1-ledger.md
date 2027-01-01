# Judge pool, phase 1: ledger

Plan: `2026-12-25-judge-pool-phase-1.md`. Aggregate counts only: no
submission ids, logins or individual grades here. Replay files
(`tmp/replay/*.json`) are never committed.

## Starting state (2026-12-25)

- Phase 0 is released as 4.11.0 and runs on every host of the deploy
  matrix. Its ledger is `2026-12-03-judge-pool-phase-0-ledger.md`.
- The production re-judge of 2026-12-25 is not in the phase-0 ledger yet.
  From the session notes of that day: uploaded checkers were re-judged on
  7 servers, 336 submissions, with no sandbox fault; Digital and PostgreSQL
  were re-judged on one judge host, 2 submissions each, identical. The
  logs are in each host's `tmp/replay/`. dae to confirm and move this
  paragraph into the phase-0 ledger.
- Replay baselines: `tmp/replay/baseline-langs.json` (596 records) and
  `baseline-checkers.json` (354 records) in the main repository, taken in
  phase 0. The gate is unchanged: no mismatch, no structural change, no new
  error, timing within max(5, 4 % of records).

## Phase-0 open points

| Open point | Status after planning | Task |
|---|---|---|
| Isolate options travel as one string | settled: a list on the wire | 2 |
| `input_redirect` not in the envelope | settled: `language.input_redirect` | 2 |
| Failure classes of spec §6.6 | settled: `CafeJudge::Failure`, routed by the server | 2, 9 |
| Initializer exit status not judged | decided (a fault on the pool path only); code in phase 2; census below | 9, 14 |
| Mapping of `HostConfig` to `agent.yml` | decided (key table in `doc/Judge-Worker-Pool.md`); code in phase 2.1 | 14 |
| The library trusts the envelope | half: the server validates before storing; the library's own check stays open | 5 |
| No whole-job driver | open, phase 2 | — |
| Built-in comparisons run outside the box | open, phase 2 | — |
| `checker_sandbox: false` must not exist in the agent | open, phase 2 | — |
| Directory layout assumed, not passed | open, phase 2 | — |
| Output directory per box or per grading | open, phase 2 | — |
| Per-language process limits | done in rev 2415 (phase 0) | — |

## Replay after each engine-touching task

Dial at 0. `timing` as defined in the phase-0 ledger.

| task | rev | file | exact | benign | timing | mismatch | structural | errored |
|---|---|---|---|---|---|---|---|---|
| 2 | 2430 | langs | 580 | 0 | 5 | 0 | 0 | 0 |
| 4, 5 | 2435 | langs | 579 | 0 | 6 | 0 | 0 | 0 |
| 8 | 2440 | langs | 581 | 0 | 4 | 0 | 0 | 0 |
| 9 | 2443 | langs | 580 | 0 | 5 | 0 | 0 | 0 |
| 13 | 2451 | langs | 581 | 0 | 4 | 0 | 0 | 0 |
| 13 (fixes) | 2453 | langs | 579 | 0 | 5 | 1 | 0 | 0 |
| 13 (fixes) | 2453 | checkers | 325 | 0 | 2 | 12 | 0 | 0 |
| before the phase | 2427 | checkers | 325 | 0 | 2 | 12 | 0 | 0 |
| final gate | 2462 | langs | 581 | 0 | 4 | 0 | 0 | 0 |
| final gate | 2462 | checkers | 325 | 0 | 2 | 12 | 0 | 0 |
| final gate, migrated database | 2462 | langs | 578 | 0 | 7 | 0 | 0 | 0 |

The langs file has 585 submissions (24 timing differences allowed), the
checkers file 339 (15 allowed). Eleven submissions of the langs file and ten
of the checkers file fail the same way on both sides and are not counted.
Every run but the last row ran against the production copy
before it was migrated, which is the path a legacy grader takes on a server
that has the new code and the old schema.

- **The 12 checkers mismatches are not from this phase.** They are the same
  12 submissions at rev 2427, before the first commit of the plan, and all
  are of evaluation type `postgres`. The baseline of 2026-12-03 recorded them
  while the local PostgreSQL server rejected the datasets' credentials (the
  phase-0 ledger says so); today each of the 12 gives the result stored in
  production. `baseline-checkers.json` should be made again before it is used
  as a gate in phase 2.
  **Done 2027-01-01 (dae's decision: replace only these records, keep the
  sample).** The 13 `postgres` records of the working baseline were graded
  again on this machine at rev 2465 (the local dev server must be running:
  without it every one of them errors with a connection timeout). The 12
  that differed were replaced, each only after its new result was checked
  equal to the grade stored from production; the 13th was already exact. The
  old file is kept beside it as `baseline-checkers.before-2027-01-01.json`;
  `baseline-checkers-full.json` is untouched and still holds the old records.
  The whole checkers replay against the repaired file, same day: 339
  compared, exact 336, timing 3 (15 allowed), mismatch 0, structural 0.
- **The one langs mismatch at rev 2453** (a Java submission, one testcase
  wrong answer → crash) did not repeat: the same submission is exact in the
  five runs before it and in the final gate. A full test run and a browser
  test ran on the machine during that replay.
- `engine:langcheck` at rev 2430 and at rev 2462: 15 pass, 0 fail (not
  covered on this machine: digital, postgres, archive, text).

## Measurements

Filled by the task named.

| What | Task | Result |
|---|---|---|
| `judge:backfill_digests` on the production copy: blobs, bytes, seconds, blobs with no file | 3 | not run. The task reads every dataset and testcase file; phase 1 does not need it (a digest is computed when a job description first names the file). Measure on the first server that turns the dial up. |
| Migration `add_judge_pool_columns` on the production copy: seconds for jobs, submissions, datasets | 4 | 0.36 s for all 17 statements (jobs 2,872 rows, submissions about 1.59 million, datasets 685): every added column is an instant change; the three `jobs` indexes are built on a table the daily cleanup keeps small. The ten migrations of the phase take under 1 s together. |
| `EXPLAIN` of the claim's candidate query with 1,000 waiting `grade` rows: index, rows examined | 7 | measured on the migrated copy with no `grade` row only: `index_jobs_on_status_priority_id`, type `ref`, no sort. With 1,000 waiting rows: not measured (it needs rows written into the copy); it belongs to the stress run of phase 2.9. |
| Timeline inserts added to one legacy submission of 14 testcases; per second at 77 submissions a minute | 8 | 32 inserts (two per legacy job: 1 compile, 14 evaluate, 1 score), about 41 a second at 77 submissions a minute. A failed insert is logged and skipped. |
| `EXPLAIN` of the legacy job pick on the migrated copy | final review | `index_jobs_on_status_priority_id`, type `ref`, no sort, both with the forced index (as shipped, rev 2457) and without it. |
| Statements of `add_judge_job` with both dials at 0 | final review | a first submit 10 (as before the deadlock fix); a rejudge with one old job and one evaluation 13 (11 before; two plain reads added). |
| Two submits at the same instant | final review | before rev 2456 the two-thread test deadlocked in 4 runs of 4 (`ActiveRecord::Deadlocked`); after it, 5 runs of 5 pass. |

## Initializer census (Task 14)

Read-only, on each judge host, for the last 30 days of `log/judge.log*`:

    grep -h 'init finished' log/judge.log* | wc -l
    grep -h 'init finished' log/judge.log* | grep -c 'exit status not judged'

| server | initializer runs | of them, non-zero exit not judged |
|---|---|---|
| 9 judge hosts together (2027-01-01) | 54 (4 to 13 per host) | 0 |

Run on 2027-01-01 over ssh, read-only, on nine of the ten judge hosts (the
tenth, which tracks `master` under another account, was not reached). Only the
current `judge.log` of each host was read: it starts at the deploy of
2026-12-24/25, the first code that writes the words counted here, so the
older and much larger rotated files could not add anything. **The sample is
one holiday week.** No initializer exited non-zero in it; count again over a
teaching week before phase 2 makes that exit a fault.

## What the phase proved

- The server side of the pool exists and is exercised end to end over HTTP
  by a simulated worker: claim in two steps, heartbeat renewal, progress
  events stored once per `(job, claim, seq)`, complete, release, the failure
  classes with their fault domains, the sweep, quarantine and release, the
  dial and its reconcile step, shadow grading with its comparison. The eleven
  scenarios of spec §11 that need no worker program pass
  (`test/integration/judge_pool_scenarios_test.rb`), and the API description
  `swagger/judge/v1.yaml` is checked against the code's own lists
  (`spec/requests/judge/v1/contract_spec.rb`).
- With both dials at 0 the legacy path grades as before: the replay table
  above, on a database without the new tables and, in its last row, on the
  migrated copy, where each legacy job also writes its two timeline rows.
- Final check at rev 2462: 2,583 minitest tests, 0 failures, 5 skips; 239
  RSpec examples, 0 failures; both Swagger files fresh and `swagger/v1`
  byte-identical to before the phase; the browser test of the workers card
  passes; rubocop clean on the phase's Ruby files; the personal-data test
  passes.
- Every task was reviewed alone, and the whole branch once more at the end.
  That last review found a deadlock between two submits arriving at the same
  instant, on the path that runs with the feature off; it is fixed in rev
  2456 and pinned by a two-thread test.

## Decisions (approved by dae, 2027-01-01)

The spec's decision log of 2026-12-25 lists every choice made during the
build, each marked as Claude's choice. dae approved the ones that change the
design on 2027-01-01 (the spec's decision log has the entry of that date):

1. **Two counters.** `jobs.attempts` counts claims and only goes up;
   `jobs.spent_attempts` counts toward the limit of 3. The plan's single
   counter reused an event key after a release.
2. **A hard ceiling and a claims cap.** Progress events move a job's deadline
   only up to a cap fixed when it was claimed; from its 10th claim on, a
   hand-back that would cost nothing costs one try.
3. **Shadow jobs never quarantine a dataset**, and a live grading error is
   not compared with a shadow result (marked `structural` after a day if the
   live side is still in error).
4. **Shadow priority stays one below its live job** (the plan's value) in
   phase 1. It would run ahead of pool rejudges and take a worker slot, so
   the phase-3 plan lowers it below every live job (decided 2027-01-01).
5. **The legacy job pick forces its index** (rev 2457).

## Deployed 2027-01-01

Pushed and deployed by the pipeline to all 11 hosts the same evening (the
`chula_cp` hosts at the merge of that day, the `master` hosts at the commit
before it). Checked read-only on each afterwards: the expected commit, no
local change, no pending migration, the pool columns present, both dials 0,
no worker registered, graders and Solid Queue restarted after the migration,
the lease sweep and the legacy reclaim recorded within the last ten minutes
on every host that runs Solid Queue, and no error line in the judge logs or
the main web host's server log since the restart. No student had submitted
on any host by then, so the first real submission after the deploy was still
to be watched.

## Not proven on this machine


- No agent exists, so nothing here was run against a real worker. "Server
  restarts mid-job" and "cold cache" of spec §11 wait for phase 2.9.
- The files endpoint sends a whole file from memory, as the legacy worker
  controller does. Whether it must stream is a stress measurement
  (phase 2.9); the largest file a snapshot names today is a compiled
  checker of 2.4 MB, and testcase files average 663 KB.
- The claim rate limit counts per web process (plan ruling 9), and so do the
  limits added for heartbeat, progress and complete.
- No query plan was read with waiting `grade` rows in the table, and
  `judge:backfill_digests` was not timed (measurement table).
- The migrations were timed on a copy whose `jobs` table has under 3,000
  rows. A server that keeps more finished jobs builds the three `jobs`
  indexes over more rows; the added columns stay instant.
- The initializer census (section above) covers one holiday week only: 54
  runs on nine judge hosts, none with a non-zero exit. It says nothing yet
  about a teaching week.

## Open points for later phases

Known at planning time; Task 14 adds what the build finds.

- **A submission whose envelope cannot be built goes to the legacy path**
  (plan ruling 4). Before phase 4 retires that path, each case needs its
  own answer on the pool: a testcase with no attached file, an unusable
  file name, a manager problem with no submission filename.
- **The ceiling assumes the default checker and initializer timeouts**
  (plan ruling 7). Phase 2: `cafe-judge check` refuses `checker_timeout_s`
  above 30 and `initializer_timeout_s` above 120, or the heartbeat reports
  them and the ceiling uses them.
- **A source above 256 KB is inline** (plan ruling 3), up to the model's
  1,000,000 bytes. Reopen if claim replies of that size show up in the
  stress run.
- **A host with no Solid Queue worker** never purges detached dataset files
  and never runs the lease sweep; it must keep the dial at 0.
- **Languages as data (slice 1.8, issue #42)** is not built.
- **What the two final reviews left open** is listed in `doc/backlog.md`
  under "Judge pool phase 1": none of it is reachable while both dials are 0.
  The ones to settle before a worker connects: a stray waiting job after two
  rejudges at the same instant, a body limit in the web server in front of
  `/judge`, restarting every process after the migration (a grader that
  started before it does not see `grade` jobs in its chain check), and the
  claims cap on a lease that ran out after the dial moved.
- **The phase-0 ledger has no section for the production re-judge of
  2026-12-25** that the request for this plan refers to; add it there.
- The phase-0 points marked open in the table above.
