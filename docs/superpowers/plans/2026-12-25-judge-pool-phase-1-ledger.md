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

## Measurements

Filled by the task named.

| What | Task | Result |
|---|---|---|
| `judge:backfill_digests` on the production copy: blobs, bytes, seconds, blobs with no file | 3 | |
| Migration `add_judge_pool_columns` on the production copy: seconds for jobs, submissions, datasets | 4 | |
| `EXPLAIN` of the claim's candidate query with 1,000 waiting `grade` rows: index, rows examined | 7 | |
| Timeline inserts added to one legacy submission of 14 testcases; per second at 77 submissions a minute | 8 | |

## Initializer census (Task 14)

Read-only, on each judge host, for the last 30 days of `log/judge.log*`:

    grep -h 'init finished' log/judge.log* | wc -l
    grep -h 'init finished' log/judge.log* | grep -c 'exit status not judged'

| server | initializer runs | of them, non-zero exit not judged |
|---|---|---|

## What the phase proved

Filled by Task 14.

## Not proven on this machine

Filled by Task 14. Known at planning time:

- No agent exists, so nothing here was run against a real worker. "Server
  restarts mid-job" and "cold cache" of spec §11 wait for phase 2.9.
- The files endpoint sends a whole file from memory, as the legacy worker
  controller does. Whether it must stream is a stress measurement
  (phase 2.9); the largest file a snapshot names today is a compiled
  checker of 2.4 MB, and testcase files average 663 KB.
- The claim rate limit counts per web process (plan ruling 9).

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
- The phase-0 points marked open in the table above.
