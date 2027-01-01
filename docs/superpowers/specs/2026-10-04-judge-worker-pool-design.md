# Judge Worker Pool — Design

**Date:** 2026-10-04 (revision 1), 2026-10-08 (revision 2), 2026-12-02
(revision 3)
**Status:** Revision 3, written after review round 2; **approved by dae
2026-12-03**, the three choices marked in §15 included. Next: phase-0
planning. Approach approved in discussion (dae, 2026-10-03/04).
**Phase 1 built 2026-12-25** (the server side: the `grade` job kind, the
judge API, leases, the sweep, fault handling, quarantine, the Graders page,
shadow grading; no agent). Plan and ledger:
`docs/superpowers/plans/2026-12-25-judge-pool-phase-1.md` and `…-ledger.md`;
operator reference: `doc/Judge-Worker-Pool.md`. Where the build differs from
the text below, the text has been corrected and the decision log (§15,
2026-12-25 entries) says why; dae approved the choices that change the
design on 2027-01-01 (§15, entry of that date). Next: the phase-2 plan (the
agent).
**Revisions:** revision 1 = rev 2229. Revision 2 adds what review round 1
decided (`doc/judge-worker-handoff-2026-10-04.md` §2), the server-side
state-transition table (§7.8), the fault domains (§6.7), the interim trust
decision (§10, §15), and what the hardening fixes in release 4.7.2 (revs
2251–2254) changed in the legacy path (§8.1). Every section revision 2
changed says so in the decision log (§15). Revision 3 (revision 2 = rev
2262) adds what review round 2 found (handoff §2, second table) and what
`master` changed in the engine after revision 2: per-host sandbox and
compiler options (revs 2278–2286), the timing rule (rev 2342) and the
sandbox network gate (revs 2345–2351). Its changes are the 2026-12-02
entries of the decision log.
**Scope:** replaces the per-server judge worker (`Grader.start`, one Rails
process per isolate box, polling the server's own MySQL) with a pool of
database-less workers that serve any server over a versioned HTTP protocol.
**Related:** `doc/backlog.md` "Language-specific options in the database
(issue #42)" (its *Reopen when* condition is this design); migration
`20260908120000_add_status_priority_id_index_to_jobs.rb` (the 2024–25
"more boxes = slower polling" root cause); `app/engine/replay/*` and
`app/engine/engine_smoke.rb` (the equivalence harness this design reuses);
`doc/judge-worker-handoff-2026-10-04.md` (review outcomes of both rounds,
the hardening fixes, the checker-sandbox test plan);
`2026-12-02-sandbox-network-gate-design.md` (the network gate this design
adopts, its §4.5); `doc/Execution-Time-Limits.md` (the timing rule).

## 1. Problem

Every cafe-grader deployment ("server") needs its own judge host, and that
judge host can serve only that server. The worker is not a client of the
server; it *is* the server's code: `Grader.start` is `rails runner` from the
same checkout on the same `database.yml`, it polls the `jobs` table directly,
calls `Submission.find` / `Dataset.find` / `Testcase.find`, writes `Evaluation`
rows and heartbeats into `grader_processes`. Only files cross HTTP
(`WorkerController`, one shared passcode). Consequences:

- Eleven servers need eleven sets of boxes; idle capacity on one cannot help
  a burst on another.
- The worker assumes the server's schema. The fleet runs two branches
  (`master` on compas / cg / toi / template, `chula_cp` elsewhere), so one
  pooled checkout of today's worker cannot serve all of them.
- Every id the worker holds is bare (`jobs.arg` = submission id, cache dir
  `problem_id/dsid_N/testcase_id`, `worker_datasets(worker_id, dataset_id)`),
  so nothing says which server an id belongs to.
- Each box costs a full Rails process (365–631 MB resident on cp-worker), one
  MySQL connection, ~20 queries per testcase, five polls per second when idle,
  and one HTTP download of the compiled binary **per testcase** (3 MB average,
  23 MB max; ~14 testcases per compile), which is ~40 % of all Apache requests
  on cp-grader.

**Goal:** one worker program that serves any number of servers, with no
database access, no schema coupling, no per-testcase binary transfer, fewer
server round trips, and better failure diagnostics than today's error card.

**Non-goals (this spec):** a central broker (approach C, §14), a cross-server
fleet dashboard, moving language settings into the `languages` table
(groundwork only, §9.4), changing how students or problem setters use the
site.

## 2. Terms

One name per thing; these names are used throughout the code, the API and
the admin pages.

| Term | Meaning |
|---|---|
| **server** | one cafe-grader deployment: Rails app + its own MySQL. Owns submissions, datasets, the queue and the grade. |
| **worker** | one judge host. Runs one **agent**. Serves one or more servers. Has a name (e.g. `cp-worker-1`). |
| **agent** | the worker's supervisor process. Talks to servers, owns the runners, the cache and the logs. |
| **runner** | one child process of the agent bound to one isolate **box** for its whole life. Executes one job phase at a time. |
| **box** | one isolate sandbox (`isolate -b N`). Box ids are per host. |
| **lane** | a group of runners reserved for one phase: the **compile lane** and the **run lane**. |
| **job** | one unit of work on the wire. Day one has one **kind**: `grade` = compile + run every testcase of one submission against one dataset. Each job has a server-side id and a **lease**. |
| **generation** | one grading of one submission, named by the id of the job that started it: the `grade` job's id on the pool path, the compile job's id on the legacy path (where the shipped code calls it the *chain id*, `Job#chain_id`). A rejudge starts a new generation; `submissions.current_job_id` holds the current one. Only the current generation may write the submission's grade. |
| **envelope** | the self-contained JSON description of a job: everything the engine reads today, plus file URLs with content hashes. Built once when the job is enqueued and stored on the job row. |
| **snapshot** | the `dataset` part of a stored envelope: testcase ids, weights, groups, limits, score type and file hashes as they were at enqueue. A generation is run and scored against its snapshot, never against the live dataset. |
| **claim** | the request by which an agent takes jobs from a server and receives envelopes with leases. |
| **attempt** | one claim of a job. Each claim increments `jobs.attempts` and issues a new lease token; events are numbered per attempt, so `attempts` only goes up. A job that goes back to the queue keeps its generation and its envelope and gets a new attempt. A second counter, `jobs.spent_attempts`, counts the attempts that count against the limit of three (§7.8); a release, a worker fault and a first `file_gone` spend nothing. |
| **lease** | the time-bounded ownership of a job by one worker for one attempt, identified by a lease token. Renewed by progress and heartbeat; expired leases are swept back to the queue. |
| **ceiling** | the longest one attempt may stay in one stage however often its lease is renewed. It is the sum of the agent's own deadlines for that stage (§9.6) plus 60 s, computed by the server from the envelope, and it restarts at each stage: at the claim (fetch, initializer, compile), at `compiled` (waiting for a run-lane runner, a fixed 10 minutes) and at `run_started` (every testcase's wall-clock limit and check). §6.4 has the formulas. Stops a hung runner that the agent keeps renewing. |
| **capability** | something a worker can do, tested by the agent and reported in every heartbeat and claim (`lang:cpp`, `postgres`, `cg`, `net`, `mem:8192`). `net` and `postgres` are tested again while the agent runs, so they can come and go (§9.6). An envelope lists what it **requires**. |
| **host options** | what one judge host needs that the language itself does not: extra sandbox mounts and compiler flags that depend on how the host's packages are installed (`isolate_options:` and `compiler_options:` in the worker's file, written by the detect command). They never travel in an envelope. |
| **cost** | the server's estimate of a job's sandbox time: testcases × time limit. Drives the compile lane's prefetch and the small-job reserve. |
| **dial** | `GraderConfiguration['judge.pool_share']`, the percentage of new submissions enqueued as `grade` jobs instead of the legacy compile/evaluate/score chain. |
| **shadow** | a `grade` job flagged `shadow: true`, enqueued by its own path beside a legacy generation: graded by the pool, result stored in `shadow_gradings` and diffed, never written to the submission or its evaluations, never shown to students. |
| **verdict** | a grading outcome caused by the submission: compile error, wrong answer, crash, timeout, partial. Never an error. |
| **infrastructure error** | a failure caused by something other than the submission. Each one belongs to one **fault domain** (§6.7), which decides what stops: the job, the dataset, the worker, or the agent's traffic to one server. |
| **quarantine** | a dataset held out of the pool after a dataset fault (§6.7): its waiting jobs stay waiting, unclaimed, until staff fix the dataset and release it. Jobs keep their spent attempts. |
| **legacy path** | today's in-process boxes and their compile / evaluate / score jobs. Kept until phase 4. |

## 3. Measured facts the design rests on

Collected 2026-10-03 by read-only ssh and from the local prod copy of
cp-grader's DB.

| Fact | Value |
|---|---|
| cp-worker 10.0.5.81 | 32 cores, 32 GB, no swap; 8 boxes; every sandbox run in 24 h had CPU/wall ≥ 0.95 (no core contention) |
| cp-grader 10.0.5.50 | 8 cores, 16 GB; Passenger max pool 6; MySQL defaults |
| Worker share of cp-grader's Apache requests | ~40 % (6,095 of 15,611 one day; 9,955 of 23,397 the next), ~93 % of it `get_compiled_submission` |
| Compiled binary | 3 MB average, 23 MB max; ~14 testcases per compile → ~40 MB per submission through Passenger |
| Testcase corpus on cp-grader | 14,266 files, 663 KB average, 9.0 GB total |
| Peak load, last 12 months | 77 submissions/min; 528 per 10 min (2026-04-09 08:20 Bangkok); 5,239/day |
| 16-box experiment | boxes 9–16 on cp-worker 2024-11-03 → 2025-06-13; symptom: poll interval stretched with box count; cause: no index on `jobs.status` until 2026-09-08 (full scan per poll; every `FOR UPDATE SKIP LOCKED` claim locked every row it scanned; 353 of 1,200 concurrent claims came back empty) |
| Worker logs | `log/judge.log` on cp-worker is 121 GB, unrotated |
| Code outside the student sandbox (verified 2026-10-04) | custom checkers (`Checker#process`) and dataset initializers (`JudgeBase#run_initializer`) run on the judge host as the app user, not in isolate. cp-grader has 35 custom-checker datasets and 4 PostgreSQL datasets; 18 admins and 39 enabled group editors can upload a checker |
| Duplicate evaluations (verified 2026-10-04) | the 312 duplicate `(submission, testcase)` pairs all belonged to deleted submissions (4,279 orphan rows, `submission_id` NULL); none came from a rejudge race. Removed by the 4.7.2 migration, which then built the unique index: 30 s end to end on the prod copy's 7.56 M rows, 11 s of it the online index build |
| Scheduled tasks (found 2026-10-08) | from the 2026-09-17 deploy until 4.7.3 no Solid Queue worker served the recurring-task queue, so on all nine web hosts the job reclaim (`grader_job_reclaim`) and the nightly cleanup (`Grader.cleanup_web` → `Job.clean_old_job`) never ran; the prod copy of 2026-10-07 held 249k successful job rows back to 2026-09-16 (`doc/decisions.md` 2026-10-08). A design that relies on a recurring task must make its silence visible (§7.5) |

## 4. Decision

**Approach B, the protocol worker.** The worker is a thin client that never
touches a database. Each server exposes a versioned judge API. The unit of
exchange is the envelope.

Rejected, **approach A** (pooled Rails worker with per-origin
`connected_to`): needs every worker to hold every server's DB credentials and
network reach, loads one set of models against drifting schemas, and wraps
ActiveRecord calls scattered across compiler / evaluator / checker / scorer,
so it pays a rewrite without buying decoupling.

Deferred, **approach C** (central broker): B plus one always-on service. Buys
worker discovery and cross-server priority; costs one more thing to run. B is
designed so C is a drop-in: the envelope, lease and report protocol are
identical, only the claim step changes from polling servers to reading a
broker. Reconsider when the server × worker matrix becomes painful (§14).

Settled sub-decisions (dae, 2026-10-03/04), each with its reason in the
section that implements it: wire unit = one submission (§6.3); scoring moves
server-side (§7.4); lanes replace the per-box job-type filter (§9.3); one
bearer token per worker × server pair (§10); failure reports and the event
timeline are first-class protocol objects (§6.6, §7.5); everything lands on
`master` in releasable slices, no feature bookmark (§12); until checkers
are sandboxed, the exposure of unsandboxed checkers is accepted and no
upload is restricted (§10).

## 5. Architecture

```
 server A (Rails + MySQL)            server B                 server C (no judge API yet)
   jobs table = queue                  jobs table                  jobs table
   judge API v1  ◄──────┐              judge API v1 ◄──┐           legacy boxes only
   Graders page         │                              │
                        │ HTTPS, bearer token          │
                 ┌──────┴──────────────────────────────┴──────┐
                 │ agent  (cp-worker-1)                        │
                 │  claim loop per server · heartbeat · policy │
                 │  local scheduler · cache (by sha256)        │
                 │  runners: compile lane [1 2] run lane [3..8]│
                 └─────────────────────────────────────────────┘
```

- The server keeps the `jobs` table as its queue and adds the claim endpoint
  beside today's `take_oldest_waiting_job`, with its own two-step claim
  (§6.2). No new component.
- The agent polls each server it is configured for, in its own thread, only
  while it has an idle runner, and asks for up to *k* jobs at once.
- Files travel server → worker once per content hash. Results travel
  worker → server as small JSON. The compiled binary never leaves the worker.
- The server owns every DB write: evaluation rows, submission status, the
  score, the timeline.

## 6. Protocol: judge API v1

All endpoints live under `/judge/v1/` on each server, JSON in and out,
`Authorization: Bearer <token>`. Documented as an rswag spec so
`swagger/judge/v1.yaml` is the contract both sides test against (§11).

### 6.1 Versioning

Every request carries `X-Judge-Protocol: 1` and `X-Judge-Agent: <version>`.
A server answers `426 Upgrade Required` with its supported range when the
protocol is outside it; the agent logs once and stops polling that server
until the next config reload. Within a major version, fields are only added,
never removed or re-typed. A worker serves any server whose range includes
its version, so the fleet never needs lock-step deploys.

### 6.2 Endpoints

| Method, path | Purpose | Notes |
|---|---|---|
| `POST /judge/v1/heartbeat` | register / keep alive; report capabilities, runner counts, disk, version, automatic pause (§6.7), and the jobs it holds as `{job_id, lease}` pairs; receive **policy** (§7.6) | every 5 s; renews only the pairs whose lease token is the job's current one; the reply lists the other pairs as `lost`; the reply is the server's per-worker policy, so a pause on the page reaches the agent within one beat |
| `POST /judge/v1/claim` | take up to `max` jobs this worker can run | body: `{max, capabilities, lanes:{compile_idle, run_idle}}`; reply: `{jobs:[envelope…], retry_after_ms}`; **two-step claim**, below |
| `GET /judge/v1/files/:sha256` | fetch a file by content hash | `Content-Length` and the hash are verified by the agent; a mismatch is an infrastructure error; a hash the server no longer holds is `410 Gone` (§6.7) |
| `POST /judge/v1/jobs/:id/progress` | one or more events for a leased job; extends the lease | body: `{lease, events:[…]}`; idempotent per event: `seq` is unique per `(job, attempt)` |
| `POST /judge/v1/jobs/:id/complete` | final result or failure; releases the lease | idempotent: a repeat with the same lease is a 200 no-op; `done` is refused (422, listing the missing testcase ids) unless every snapshot testcase has a result |
| `POST /judge/v1/jobs/:id/release` | give the job back unprocessed (drain, policy change) | job returns to `wait`; a release spends nothing (`spent_attempts` is unchanged, §7.8 T17) |

**Rules every job request obeys** (progress, complete, release; review
round 1 point 3):

1. **One transaction, job row locked.** The server locks the job row
   (`SELECT … FOR UPDATE` by primary key), checks the lease, writes the
   events or the result, and moves the job's state, all in one transaction.
   A request either lands whole or not at all.
2. **The lease check** passes only when the job is in `process`, the worker
   is the one that claimed it, the lease token is the job's current one
   (so it belongs to the current attempt), the ceiling has not passed, and,
   for a non-shadow job, the job is the submission's current generation
   (`submissions.current_job_id = job.id`).
3. **A failed lease check is `409 lost`**, nothing is written, and the event
   is logged. The agent stops the runner working on that job (kills its
   process group), drops the job and its local results, and does not retry.
   A heartbeat's `lost` list has the same effect. One exception keeps
   `complete` idempotent: a `complete` carrying the lease token of the
   attempt that already completed the job, with the same outcome, is
   `200` and changes nothing (the finished job keeps that token).
4. **`seq` is unique per `(job, attempt)`**, enforced by a unique index on
   `judge_job_events`; a repeated `seq` is skipped, so a retried request
   never writes twice. A new attempt starts again at `seq` 1.
5. **Evaluation writes are upserts on `(submission_id, testcase_id)`**, the
   unique index shipped in 4.7.2 (rev 2253), and only for testcase ids in
   the job's snapshot (another id is 422).

**Two-step claim** (review round 1 point s2). Today's
`take_oldest_waiting_job` locks the oldest waiting row inside one locking
read. A claim that also filters by capabilities, quarantine and excluded
workers would scan rows those conditions skip, and InnoDB keeps the lock on
every row a locking read scans — the 2024 slow-polling bug again (§3). So:

1. *Candidates, no locks:* a plain `SELECT id` (not a locking read, so it
   may scan as many rows as it needs) over the index `(status, job_type,
   priority DESC, id)` for waiting `grade` jobs, with every filter in SQL:
   `JSON_CONTAINS(:capabilities, jobs.requires)` (the job's `requires` ⊆
   the worker's capabilities), `jobs.dataset_id` not quarantined, and this
   worker not in `excluded_worker_ids` unless the job has waited 60 s
   (§7.8 T3); `LIMIT 2 × max`. The filters must be in SQL: filtering in
   Ruby after the `LIMIT` would return nothing whenever the oldest jobs all
   belong to a quarantined dataset or need a capability this worker lacks,
   even with claimable jobs behind them. `max` is already cut to what the
   server's policy for this worker allows (§7.6).
2. *Lock one by primary key:* for each candidate in order, `SELECT … FOR
   UPDATE SKIP LOCKED WHERE id = ? AND status = wait`; a row that is gone or
   locked is skipped. Claim it (§7.8 transition T3), commit, and stop at
   `max`.

The legacy `WorkerController` endpoints and the shared passcode stay for the
legacy path until phase 4.

### 6.3 Envelope

One job = one submission against one dataset. Inside the worker the compile
and run phases are separate, and testcases of one submission may spread
across idle run-lane runners, so today's per-testcase parallelism is kept
without the protocol knowing. The compiled binary stays on the worker's disk.

```json
{
  "protocol": 1,
  "job": {
    "id": 123456, "kind": "grade", "shadow": false, "priority": 0,
    "attempt": 1,
    "lease": {"token": "…", "expires_at": "2026-10-04T09:00:00Z"},
    "cost": {"testcases": 14, "time_limit": 1.0, "estimate_s": 14.0},
    "requires": ["lang:cpp"]
  },
  "server": {"name": "cp-grader", "base_url": "https://grader.nattee.net/grader"},
  "submission": {
    "id": 987654, "language": "cpp",
    "source": {"inline": "…", "filename": "main.cpp"}   // + "encoding": "base64" when not JSON text
  },
  "language": {
    "name": "cpp", "pretty_name": "C++", "exec_filename": "a.out", "need_cg": false,
    "isolate_options": [], "input_redirect": true, "compile_timeout_s": 10, "compile_wall_s": 21
  },
  "dataset": {
    "id": 5566, "problem_id": 712, "problem_name": "d05_queue",
    "time_limit": 1.0, "cpu_kill_s": 1.2, "wall_limit_s": 3.0,
    "memory_limit": 256, "network_access": false,
    "evaluation_type": "default", "score_type": "sum",
    "compilation_type": "self_contained",
    "main_filename": null, "initializer_filename": null,
    "files": {
      "checker": {"name": "checker", "sha256": "…", "bytes": 48213, "mode": "0755"},
      "managers": [], "initializers": [], "data_files": []
    },
    "testcases": [
      {"id": 9001, "num": 1, "code_name": "1", "group": 1, "weight": 10,
       "input":  {"sha256": "…", "bytes": 1024},
       "answer": {"sha256": "…", "bytes": 12}}
    ]
  }
}
```

- `requires` is derived by the server: the language, plus `postgres` and
  `cg` when the language needs them, plus `net` exactly when
  `dataset.network_access` is true. The claim only returns jobs whose
  `requires` ⊆ the worker's capabilities.
- `dataset.network_access` is the dataset's admin-only setting (network
  gate spec §4.1). The engine adds isolate's `--share-net` to the run phase
  of such a dataset and to nothing else; `requires: net` only routes the
  job.
- **The timing rule travels in the envelope.** `time_limit` is the CPU
  limit the verdict is judged by; `cpu_kill_s` is where isolate kills
  (limit + 0.2 s) and `wall_limit_s` the wall-clock backstop (2 × limit +
  1 s), both computed by the server with the rule of rev 2342
  (`IsolateRunner.kill_point_for`, `.wall_limit_for`); `compile_wall_s` is
  the same backstop for the compile. The engine passes them to isolate as
  given, so two workers on different releases still judge one server's
  submissions alike, and a worker has no timing setting of its own.
- `source.inline` is used up to 256 KB, otherwise `source.sha256` and the
  file endpoint. Submission sources are text in the DB today, so inline is
  the normal case. Protocol 1 always sends the source inline (the model
  caps a source at 1,000,000 bytes and it is a text column, not a blob);
  the schema keeps `source.sha256` for a later protocol version and the
  server never emits it.
- `language` carries what the engine reads per language today
  (`Problem#exec_filename`, `JudgeBase#builtin_isolate_options`,
  `#isolate_need_cg_by_lang`, the compiler's timeout). The agent's engine
  has the per-language compile classes keyed by `language.name`; values in
  the envelope override the engine's constants. This is the hook for
  languages-as-data (§9.4).
- **`language.isolate_options` is a list of strings, one option per
  element** (`["-d", "/etc/alternatives"]`; the schema refuses a single
  string), and **`language.input_redirect`** (boolean, required) says
  whether the run reads stdin from the input file and merges stderr into
  the output (false only for `digital`). The library joins the list with a
  single space where it builds the command line.
- **`language.isolate_options` holds language-level options only** (for
  Python: threads allowed, `/venv`, one thread for numeric libraries). The
  host options are added by whoever runs the job, from its own file, after
  the envelope's; an envelope value never replaces them (§9.1, §9.4). Since
  rev 2278 `JudgeBase#isolate_options_by_lang` returns both parts joined,
  so an envelope built from it on the web host would carry that host's
  mounts (`-d /etc/java-21-openjdk`) to a worker with another JDK, where
  isolate refuses to start a box whose mount is missing. One built-in
  entry is also host-specific and moves to the host part: the `digital`
  language's mount of the directory that holds its jar.
- **Three fields the engine reads today are part of the envelope:**
  `dataset.compilation_type` (`self_contained` or `with_managers`: whether
  a submission filename is required and managers are compiled in),
  `language.pretty_name` (the "grader is not set up for …" message), and
  `submission.source.encoding: "base64"`, used when the source cannot be
  carried as JSON text (not valid UTF-8, e.g. an uploaded archive);
  otherwise the field is absent. `inline` then holds the base64 of the
  exact bytes.
- Every file is referenced by `sha256`; the agent fetches only hashes it does
  not already hold.
- Settings (limits, evaluation type, score type) are never cached on the
  worker; they arrive with every job. This removes today's
  `WorkerDataset.delete_all` invalidation entirely.
- **The envelope is built once, at enqueue, and stored on the job row**
  (`jobs.envelope`). A claim adds only the `attempt` and `lease` fields.
  Every attempt of a generation therefore runs the same snapshot, and the
  server scores that snapshot (§7.4). A dataset edited while a job waits
  does not change the job; staff rejudge after editing, as today. The one
  exception is a change to the set of testcases, caught at complete (§7.8
  T7).
- `job.id` is the generation; there is no separate generation column on
  `jobs`. `submissions.current_job_id` points at the current generation
  (§7.1).

### 6.4 Lease

- `claim` sets `jobs.status = process`, `judge_worker_id`, a new
  `lease_token`, `lease_expires_at = now + 120 s`, `deadline_at = now +
  the first stage's ceiling`, and increments `attempts`.
- **The ceiling is per stage and is the sum of the agent's own deadlines
  (§9.6) plus 60 s**, so it always sits above them (review round 2, F2):
  - *from the claim:* fetch (60 s + 1 s per MB of the snapshot's files) +
    the initializer timeout when the dataset has an initializer + the
    compile deadline (`compile_wall_s` + 10 s) + 60 s;
  - *from `compiled`:* 10 minutes, the longest a compiled job may wait on
    the worker for a run-lane runner (the prefetch bound of §9.3 keeps the
    real wait far below it);
  - *from `run_started`:* for every testcase, `wall_limit_s` + 5 s for
    box setup and cleanup + the checker timeout when the dataset has its
    own checker; + 60 s.
  Revision 2's single formula (`cost.estimate_s × 3 + 60 s` from the claim)
  was below what isolate itself allows since rev 2342 (wall clock 2 × limit
  + 1 s, more than 3 × limit when the limit is under 1 s), left out the
  checker, and counted the wait for a run-lane runner against the job.
- **A hard cap per attempt**: `compiled` and `run_started` restart
  `deadline_at`, but never past the claim time + the three stage ceilings
  (from the claim + 10 minutes + the run). The cap counts from the server's
  own `claimed` event of the attempt; a worker that keeps sending those
  events cannot hold a job longer (final review C1, 2026-12-25).
- Every `progress` that passes the lease check, and every `heartbeat` pair
  `{job_id, lease}` whose token is the job's current one, extends the lease
  by 120 s. The heartbeat never renews by job id alone: a pair from an
  older attempt is answered as `lost`.
- **The lease sweep**, a new Solid Queue recurring task `judge_lease_sweep`
  that runs **every minute**, handles two cases (§7.8 T12–T14):
  - *lease expired* (`lease_expires_at` passed): the job goes back to `wait`
    as the same generation, with the same envelope, if the dial still
    routes its submission to the pool; if the dial no longer does, the
    sweep converts it to a legacy generation through
    `Submission#add_judge_job`. Three attempts spent (`spent_attempts`) →
    `error`, and the submission → `grader_error` as today.
  - *waiting, no longer routed* (a backstop for §7.2's reconcile): up to 100
    waiting non-shadow `grade` jobs per run whose submission the dial no
    longer selects are converted as T15 does (final review C3, 2026-12-25).
  - *ceiling passed* (`deadline_at` of the current stage passed, however
    recently renewed): the same, counted as a job fault of class `timeout`; the job id goes into
    that worker's next heartbeat reply as `lost`, so the agent kills the
    runner.
- The 1-minute sweep replaces the 10-minute `grader_job_reclaim` interval
  (30 minutes stale) for `grade` jobs; `grader_job_reclaim` keeps serving
  the legacy path, and is restricted to it (§7.3). Its last run is shown on the Graders page (§7.5),
  because a recurring task can stop without a sound (§3).
- The `ps`-based watchdog has no equivalent for remote workers; the lease
  and the ceiling replace it. Inside the worker, every phase has its own
  deadline (§9.6), so the ceiling is the server's backstop, not the first
  line.

### 6.5 Progress events

| `type` | Payload | Server effect |
|---|---|---|
| `claimed` | lane, runner | timeline only |
| `compiled` | `ok`, `compiler_message` (≤ 15,000 chars), `elapsed_ms` | `submissions.status` → `compilation_success` / `compilation_error` + `compiler_message`, exactly today's fields; `deadline_at` restarts for the wait (§6.4); on failure the agent then sends `complete(compilation_error)` |
| `run_started` | runners used | `deadline_at` restarts for the run (§6.4); timeline |
| `testcase` | `testcase_id`, `result`, `time_ms`, `memory_kb`, `score`, `result_text` (≤ 250), `isolate_message`, `cpu_ms`, `wall_ms` | `Evaluation` upsert on `(submission_id, testcase_id)` (`find_by || create_or_find_by!`, as the legacy evaluator writes since 4.7.2); for a shadow job, a row in `shadow_gradings.evaluations` instead |
| `note` | free text ≤ 1 KB | timeline only (e.g. "cache miss, fetched 14 files, 9.2 MB") |

Events carry a `seq` that is unique per `(job, attempt)` (§6.2 rule 4).
Events may be batched; the agent flushes at most every 500 ms or 20 events.
A shadow job's events never touch the submission or its evaluations.

### 6.6 Complete and failure report

```json
{"lease": "…", "outcome": "done",
 "max_runtime_ms": 812, "peak_memory_kb": 10240}
```

`outcome` ∈ `done` (all testcases reported), `compilation_error`,
`infrastructure_error`. Giving a job back unprocessed is the separate
`release` endpoint (§6.2), never a `complete`. On `done` the server first
checks that every snapshot testcase has an evaluation row, and refuses with
422 and the missing ids if not; then it scores (§7.4). On
`infrastructure_error` the body carries the **failure report**:

```json
{"lease": "…", "outcome": "infrastructure_error",
 "failure": {
   "class": "missing_compiler | disk_full | isolate_failed | fetch_failed |
             file_gone | hash_mismatch | bad_envelope | initializer_failed |
             net_gate_missing | agent_exception | timeout",
   "phase": "fetch | init | compile | run | check",
   "testcase_id": 9003,
   "message": "…", "message_for_user": "…",
   "exception": "Errno::ENOSPC: …",
   "isolate_meta": {"status": "XX", "message": "…"},
   "agent_log_tail": "… last 8 KB of this job's log …",
   "job_dir": "/var/lib/cafe-judge/jobs/cp-grader/123456"
 }}
```

Server effect: decided by the class's fault domain (§6.7) and listed
transition by transition in §7.8. The failure report is stored on the
job's timeline either way and shown on the Graders page.

`message` is for staff; `message_for_user` (optional, ≤ 250 characters) is
what the student sees if the job ends as a grading error, the pool's form
of `GraderError#message_for_user` (for example "The grader is not set up
for problems that need network access. Please tell the staff."). Without
it the student sees the legacy path's generic grading-error text.

A checker that crashes or times out on one testcase is **not** an
infrastructure error: the testcase gets `!` and the submission continues,
as the legacy path does since 4.7.2 (rev 2251).

### 6.7 Fault domains

Revision 1 paused a worker for every infrastructure error, so one bad
dataset would pause every worker in turn as each claimed one of its jobs
(review round 1 point 6). Revision 2 sorts every failure into the one
domain it belongs to; each domain stops only what is broken.

| Domain | Classes | What stops | How it ends |
|---|---|---|---|
| **job** — this submission × dataset fails, others are fine | `agent_exception` (a runner crash counts as one) or `isolate_failed` on one job, `timeout` (ceiling passed), a 422 on complete | the job: back to `wait` with this worker in `excluded_worker_ids` (another worker gets it first; this one may take it again after 60 s, so a pool of one still retries); after its third spent attempt, `error` and the submission `grader_error`, as today | staff Retry or rejudge (§8.1) |
| **dataset** — every job of this dataset would fail | `initializer_failed`, `file_gone` (410: the server no longer holds a file of the snapshot), `hash_mismatch` after three fetches, `bad_envelope`; or three job faults of one class from three different jobs of one dataset within 10 minutes | the dataset is **quarantined** for the pool: claims skip its jobs, which stay waiting with their `spent_attempts` unchanged | staff fix the dataset and press *Release* on the Graders page; a `file_gone` job is first re-snapshotted as a new generation (§7.8 T11) |
| **worker** — this host is broken for every server | `missing_compiler`, `disk_full`; `isolate_failed` twice or `agent_exception` three times within 10 minutes, on any jobs | the agent **pauses itself for every server** (automatic pause), and the job goes back to `wait` without spending an attempt (`spent_attempts` unchanged) | automatic: the agent's own check (`cafe-judge check`, every minute while paused) passes again |
| **capability** — this host lost one thing it reported it could do | `net_gate_missing` (the network gate's self-test no longer passes, §9.6) | nothing pauses: the job goes back to `wait` without spending an attempt, and the agent **stops reporting that capability**, so claims no longer return jobs that need it; every other job keeps flowing | automatic: the agent's self-test passes again and the capability is reported again |
| **server or network** — one server is unreachable or failing | connection refused, timeouts, 5xx, 429, `fetch_failed` after three tries | the agent **backs off from that server** (1 s doubling to 60 s) and keeps serving the others; running jobs finish and post their results when the server answers, or their leases expire and the sweep takes over | automatic: the next request succeeds |

**Manual pause is a separate flag.** An admin's pause (`judge_workers.paused`,
per server, audited) is never cleared automatically; an automatic pause
(`auto_paused_at`, `auto_pause_reason`, reported in the heartbeat) is never
cleared by an admin's *Resume*. The page shows both, so "paused" always
says who paused it and why.

## 7. Server side

### 7.1 Data model

- `jobs`: new columns `judge_worker_id` (nullable), `lease_token`,
  `lease_expires_at`, `deadline_at`, `attempts` (default 0: the number of
  claims, only a claim changes it; it is the envelope's `attempt` and the
  events' key), `spent_attempts` (default 0: the attempts that count against
  `JudgePool::MAX_ATTEMPTS` = 3; Retry sets it to 0 and leaves `attempts`),
  `shadow`
  (boolean), `envelope` (JSON, the stored envelope, §6.3), `requires`
  (JSON array, copied from the envelope) and `dataset_id`, so the claim can
  filter in SQL (§6.2), `excluded_worker_ids` (JSON array),
  `resnapshot_of_id` (nullable: the job this one replaced after a
  `file_gone`, so §7.8 T11 can tell a first one from a repeat), and the new
  `job_type` value `grade: 4` (`preprocess` stays unused). Indexes: `(status, job_type,
  priority DESC, id)` for the two-step claim (§6.2); `(status,
  lease_expires_at)` and `(status, deadline_at)` for the sweep.
  `(status, priority DESC, id)` (2026-09-08) stays for the legacy claim and
  `arg` (4.7.2, rev 2253) for the chain check.
- `submissions`: new column `current_job_id` (nullable), the current
  generation. `Submission#add_judge_job` sets it on both paths: to the
  `grade` job's id or to the legacy compile job's id.
- `datasets`: new columns `judge_quarantined_at`, `judge_quarantine_reason`
  (§6.7). Setting and releasing them is audited.
- `evaluations`: the unique index on `(submission_id, testcase_id)` already
  exists (4.7.2, rev 2253, after deleting 4,279 orphan rows).
- `judge_workers`: `name` (unique), `token_digest`, `previous_token_digest`,
  `previous_valid_until`, `protocol_version`, `agent_version`,
  `capabilities` (json), `runners_total`, `runners_busy`, `disk_free_mb`,
  `last_heartbeat`, `paused` (boolean, manual), `pause_reason`,
  `auto_paused_at`, `auto_pause_reason`, `max_concurrency` (nullable, in
  jobs), `max_runners_per_job` (nullable), `allowed_kinds` (string, default
  all), `last_failure` (json), `created_by_id`, `revoked_at`. **Audited**
  via `Auditable` (`audited only: %i[name paused max_concurrency
  max_runners_per_job allowed_kinds revoked_at pause_reason]`; the digests are never
  logged — token changes are the manual actions of §7.7).
- `judge_job_events`: `job_id`, `attempt`, `judge_worker_id`, `seq`,
  `event_type` (the column for the wire field `type`: `type` is
  ActiveRecord's inheritance column), `at`, `payload` (json); unique index
  `(job_id, attempt, seq)`. The events the server writes itself (`claimed`,
  `completed`, `failed`, `released`, `swept`, `converted`) have a NULL `seq`,
  so the index applies to the agent's events only, and the timeline orders
  by `id`. Trimmed with the job by `Job.clean_old_job`.
- `judge_task_runs`: `name` (unique), `last_run_at`, `last_result` (json),
  written when a recurring task finishes. Solid Queue's own record says a
  run was scheduled, not that a worker ran it; the health line reads this
  table (§7.5).
- `shadow_gradings`: `submission_id`, `job_id` (the shadow job),
  `live_job_id` (the legacy generation it shadows), `judge_worker_id`,
  `points`, `grader_comment`, `evaluations` (json per testcase), `status`
  (`pending | graded | failed | superseded`), `diff_verdict` (`same |
  benign | timing | mismatch | structural`, from `Replay::ReplayDiff`;
  `timing` is a change where one side is a time-limit verdict), `created_at`.
  Kept 90 days.
- `blob_digests`: `blob_id` (unique), `sha256` (indexed), `byte_size`.
  Active Storage records only an MD5 checksum, so the SHA-256 the protocol
  names files by is computed when a dataset or testcase file is attached
  (filled for existing blobs by a one-off task). The files endpoint looks
  the hash up here.
- **File retention.** Today replacing a checker purges the old blob at once
  (`DatasetsController`), so a job waiting with the old snapshot would ask
  for a file that is gone. Every file a snapshot can name (checker,
  managers, initializers, data files, testcase input and answer) is
  instead detached at once and purged **24 hours later**. That covers the
  ordinary wait; it is not a bound (nothing limits how long a job may
  wait — a quarantined dataset's jobs wait until staff release it, and
  `Job::MAX_RECLAIM_AGE` is about jobs in `process`). Correctness rests on
  the other half: a request for a purged hash is `410 Gone`, which §6.7
  handles as a dataset fault that re-snapshots the job.

### 7.2 Routing: the dial

`Submission#add_judge_job(dataset, priority)` consults:

| Key | Type | Meaning |
|---|---|---|
| `judge.pool_share` | integer 0–100 | percentage of submissions enqueued as `grade`; selection is `submission.id % 100 < share`, so it is deterministic and reproducible |
| `judge.pool_languages` | string, optional | comma list; when set, only these languages are eligible for the pool |
| `judge.pool_problems` | string, optional | comma list of problem ids; same |
| `judge.shadow_share` | integer 0–100 | percentage of submissions that **also** get a `shadow` grade job; applies to submissions routed to the legacy path |

A rejudge or dataset re-grade goes through the same method and the same
dial.

**A dial change converts the waiting jobs it strands** (review round 1
point 4). Revision 1 relied on the sweep alone, which touches only leased
jobs, so a waiting `grade` job would wait forever once the dial went to 0
and no worker was left. Now saving any of the four keys runs
`JudgeRouting.reconcile!` after commit: every waiting, non-shadow `grade`
job whose submission the dial no longer routes to the pool is converted
through `Submission#add_judge_job`, which supersedes it and starts a legacy
generation (§7.8 T15). The sweep does the same every minute for up to 100
waiting jobs, as a backstop for what the save cannot see: a Retry at dial 0,
a submit that read the dial just before the change committed, a setting
written by hand, a reconcile that failed. Leased jobs finish on their worker;
if a lease expires instead, the sweep converts the job the same way (T13). Waiting
legacy chains are never converted to the pool: the legacy boxes serve them
until phase 4. Setting the share to 0 is therefore the whole rollback.

**A job no worker can take** (review round 2, F10). A waiting `grade` job
whose `requires` no live worker meets — a `net` dataset when no worker has
a proven gate, a language no worker has — would wait without a sound: the
dial did not change, so nothing converts it. The server does not convert it
on its own, because the legacy queue does not route by host and may be no
better placed. Instead the health line (§7.5) names such jobs once they
have waited 5 minutes, with what they require, and offers *Send to
legacy*, which converts them as a dial change would (§7.8 T15a). Staff use
it when this server's legacy hosts can run them; otherwise they fix a
worker.

**The shadow path is separate.** A shadow job is enqueued by
`ShadowGrading.enqueue(submission, live_job_id)`, called by `add_judge_job`
after it has created the legacy chain. It builds its own envelope from the
same dataset, creates a `shadow_gradings` row (`pending`), and never calls
`add_judge_job` itself, so it never supersedes the live generation or
deletes its evaluations (review round 1 point 1). Its retries go back to
`wait` like any job (§7.8 T12) but never touch the submission; after three
spent attempts the shadow row is `failed` with the failure report. The diff runs
when both the shadow job and the live generation are final, triggered by
whichever finishes second. A rejudge supersedes the shadow job together
with the live generation, and its row becomes `superseded`, not diffed.

### 7.3 Legacy path exclusion

`Job.take_oldest_waiting_job(grader_process, …)` restricts the legacy caller
to `%w[compile evaluate score]` regardless of the box's `job_type` filter.
Today a blank filter means *every* kind; without this change the old boxes
would claim `grade` jobs and fail them with "no handler".

The legacy chain check must also see pool generations. `Job#chain_id` and
`Job.chain_id_expression` (4.7.2) treat only a compile row as the start of
a chain; a `grade` row has no `parent_job_id`, so its id would be left out
of the newest-chain maximum, and a legacy chain overtaken by a rejudge onto
the pool would still look current. Slice 1.2 makes a **non-shadow** `grade`
row start a chain the way a compile row does (its own id), so the legacy
check and the pool check (`current_job_id`) always agree on which
generation is current. A shadow row never starts a chain (its chain id is
null): it is enqueued after the legacy chain it shadows, so its id is the
higher one, and as a chain start it would make that live chain look
overtaken and the legacy grader would skip it (review round 2, F4).

Three more legacy operations act on job rows of every kind today and are
narrowed in the same slice (review round 2, F8):

- `Job.reclaim_orphaned!` (the `grader_job_reclaim` task and the watchdog)
  takes every `process` row older than its threshold. It is restricted to
  `compile`, `evaluate` and `score` rows; `grade` rows belong to the lease
  sweep alone.
- *Clear All* deletes error rows with `delete_all`; it also deletes their
  `judge_job_events`.
- *Retry All* re-queues with `update_all`; for `grade` rows it applies the
  resets of §7.8 T18.

### 7.4 Scoring on complete

`complete(outcome: done)` runs `Scorer` server-side over the `Evaluation`
rows and calls `Submission#set_grading_complete`, exactly what the legacy
score job does on a box. No queue wait for the score. The legacy path keeps
its score job until phase 4.

**Score from the snapshot.** Today `Scorer#process` compares the
submission's evaluations with the *live* dataset's testcase ids and fails
with "Evaluations are missing, please rejudge" when they differ (review
round 1 point 2). For a `grade` job the scorer reads the snapshot instead:
its testcase ids, weights, groups and score type. It runs inside the
complete transaction, after the lease check, so only the current
generation writes a score. One case cannot be scored safely: the live
dataset's set of testcases no longer equals the snapshot's (a testcase was
added or deleted while the job ran), so the evaluation rows would point at
testcases that are gone or leave new ones blank. Then the server starts a
new generation instead of scoring (§7.8 T7), which repairs what the legacy
path reports as an error.

### 7.5 Diagnostics on the Graders page

The page keeps its queue card and the errored-job list with Retry All /
Clear All, and gains:

- **Judge Workers card**: one row per `judge_workers` row — name, versions,
  capabilities, runners busy / total on this server, disk, last heartbeat,
  current jobs, last failure, the manual pause and the automatic pause
  shown apart (§6.7), and the controls: pause / resume, max concurrency,
  max runners per job, allowed kinds, token rotate / revoke.
- **Health line** above the card, turning red when something that should be
  running is not: the lease sweep's last run is older than 5 minutes (§6.4);
  `grade` jobs are waiting and no worker has sent a heartbeat for a minute;
  `grade` jobs have waited 5 minutes and no worker with a heartbeat in the
  last minute meets their `requires` (listed with what they require and
  *Send to legacy*, §7.2); a worker reported `net_gate_missing`. One line
  is amber, not red: a dataset is quarantined (the list below it says what
  to do; decision log, 2027-01-01).
- **Quarantined datasets**: one row per dataset with its reason and the
  failure reports that caused it, a link to the dataset, and *Release*.
- **Job timeline**: each job links to its events, in order, with worker,
  lane, per-testcase CPU vs wall time, and the failure report when present.
  Infrastructure errors show the class, phase, exception and the agent log
  tail inline, and offer the envelope as a download for `cafe-judge replay`.
- **Shadow card**: counts per `diff_verdict` for the last 7 days and the
  mismatches, each linking to the submission and the shadow result.
- **Legacy boxes card**: today's per-box list, unchanged, until phase 4.

Verdicts (compile error, wrong answer, crash, timeout) never appear on the
error card; only infrastructure errors do.

### 7.6 Policy in the heartbeat reply

```json
{"paused": false, "pause_reason": null, "max_concurrency": 4,
 "max_runners_per_job": 4, "allowed_kinds": ["grade"],
 "lease_seconds": 120, "poll_ms": 200, "lost": [123450]}
```

The agent applies it immediately: a pause stops claims from that server
(running jobs finish); a lower `max_concurrency` (counted in jobs, in any
lane) stops claims until that server's jobs drop below it;
`max_runners_per_job` caps how many run-lane runners one submission's
testcases may spread over (§9.3); `poll_ms` lets a server slow idle polling
fleet-wide; every job id in `lost` is stopped and dropped (§6.2 rule 3).

### 7.7 Token page

Under the Judge Workers card: *New worker* asks for a name, shows the token
**once**, stores a SHA-256 digest (the token is 32 random bytes, so a slow
hash would protect nothing and would cost a check on every progress
request; the token is `cjw_<worker id>_<43 url-safe characters>`, so the row
is found by id and the digest compared in constant time). Rows are created only here; a heartbeat
with an unknown or revoked token is 401 and creates nothing. *Rotate*
issues a new token: the old digest moves to `previous_token_digest` with
`previous_valid_until = now + 10 minutes`, so an agent keeps working until
its config is reloaded with the new token; a request is accepted when its
token matches either digest that is still valid. *Revoke* sets
`revoked_at` and clears both digests; the next request gets 401. Each is
one manual audit row — actions `create_worker`, `rotate_token`,
`revoke_token` — with a badge in `AuditLogsHelper#audit_action_badge`.

### 7.8 State transitions (server side)

Every way a pool job's row can change, in one table (review round 1 asked
for this before phase 0). Agent-side states wait for the phase 2 plan.

**Job states:** `wait`, `process` (leased to one worker for one attempt),
`success`, `error`. Two facts sit beside the state: whether the job is the
submission's current generation (`submissions.current_job_id = jobs.id`),
and whether its dataset is quarantined. *Clear the attempt* below means: in
the same transaction, delete the submission's evaluation rows and set
`submissions.status = submitted` (non-shadow jobs), so the next attempt
starts clean and `complete(done)` counts only its own results.

Every transition happens inside a transaction that locks the job row and
re-checks its state (§6.2 rule 1), the sweep's and the dial's included; a
request that fails the lease check (§6.2 rule 2) is `409 lost` and changes
nothing (T5).

**Two counters.** `jobs.attempts` counts claims: only a claim changes it,
never a release, a fault or a Retry, because it numbers the timeline events
and an event's identity `(job, attempt, seq)` must stay unique over the
job's life. `jobs.spent_attempts` counts the attempts that count against the
limit of three; the rows below say which transitions spend one. (Revision 3
said "`attempts` − 1" for the transitions that spend nothing; that would
have repeated an event key, found while building Task 9.) **The claims cap:**
once a job has been claimed `MAX_CLAIMS` = 10 times, every transition below
that "spends nothing" (T10, T10a, T11, T13, T17, a `fetch_failed`) spends
one instead, so a worker that keeps taking a job back cannot loop on it
(final review C2, 2026-12-25).

| # | From → to | Trigger | Guard | Effects |
|---|---|---|---|---|
| T1 | — → `wait` | `add_judge_job`, dial routes to pool | — | the envelope is built first, outside any transaction (it only reads); then in one transaction: `Job.supersede!` (4.7.2) moves the submission's older `wait` / `process` jobs to `error`; evaluations deleted; submission `submitted`; the job stored with its envelope; `current_job_id` := this job; `attempts` 0 |
| T2 | — → `wait` (shadow) | `ShadowGrading.enqueue` after a legacy T1 | submission selected by `judge.shadow_share` | own envelope; `shadow_gradings` row `pending` with `live_job_id`; submission untouched; the row is not a chain start (§7.3) |
| T3 | `wait` → `process` | claim | `requires` ⊆ capabilities; worker not paused (manual or automatic); dataset not quarantined; worker not in `excluded_worker_ids`, or the job has waited 60 s since its last attempt (so a pool of one worker still retries); policy limits (§7.6) | `attempts` + 1; new `lease_token`; `lease_expires_at` = now + 120 s; `deadline_at` = now + the first stage's ceiling (§6.4); `judge_worker_id`; event `claimed` |
| T4 | `process` → `process` | progress, or a heartbeat pair | lease check | lease extended; events written once per `(job, attempt, seq)`; `compiled` sets the submission's compile fields; `compiled` and `run_started` restart `deadline_at` for the next stage, up to the attempt's hard cap (§6.4); `testcase` upserts an evaluation (shadow: the shadow row) |
| T5 | `process` → unchanged | any request that fails the lease check | — | `409 lost`; nothing written; logged; the agent kills the runner |
| T6 | `process` → `success` | `complete(done)` | lease check; every snapshot testcase has a result; live testcase ids = snapshot ids | score from the snapshot; `set_grading_complete`; lease token kept so a repeated complete is a 200 no-op. Shadow: results into the shadow row, `graded`, diff if the live generation is final |
| T6b | `process` → `error` | `complete(done)` | lease check; guards of T6 hold; the scorer raises (for example every testcase weight is zero) | `result` = the scorer's message; submission `grader_error` with that message; answered 200, so the agent does not retry a request that can never succeed. A snapshot with no testcases is not this case: it is scored as the legacy path does it, `done`, 0 points, "No testcase" (T6) |
| T6a | `process` → unchanged | `complete(done)` with results missing | lease check; the guard of T7 does not hold (T7 is checked first: a testcase deleted mid-job leaves a result the server cannot store) | 422 with the missing ids; the agent reports `agent_exception` (T9) |
| T7 | `process` → `error` | `complete(done)` | lease check; live testcase ids ≠ snapshot ids (checked before T6a) | `result` "dataset changed during grading"; `add_judge_job` starts a new generation (T1) |
| T8 | `process` → `success` | `complete(compilation_error)` | lease check | the `compiled` event already set the submission; event `completed` |
| T9 | `process` → `wait` / `error` | failure report, **job** domain | lease check | worker added to `excluded_worker_ids`; clear the attempt; `spent_attempts` + 1; at the third spent attempt → `error`, submission `grader_error` (shadow: row `failed`) |
| T10 | `process` → `wait` | failure report, **worker** domain | lease check | spends nothing (not this job's fault); clear the attempt; the agent pauses itself, so no exclusion is needed |
| T10a | `process` → `wait` | failure report, **capability** domain (`net_gate_missing`) | lease check | spends nothing; clear the attempt; no exclusion and no pause: the agent no longer reports `net`, so its claims stop matching the job; the report is the worker's `last_failure` and turns the health line red |
| T11 | `process` → `wait` / `error` | failure report, **dataset** domain | lease check | dataset quarantined; spends nothing; clear the attempt. A shadow job never quarantines (its row fails with the report, except a `file_gone`, which also just fails the row: no new generation). Except a first `file_gone` (the job's `resnapshot_of_id` is null): no quarantine; `error` and `add_judge_job` (T1) with `resnapshot_of_id` := this job, so the new generation's snapshot names files the server still holds; a `file_gone` from that new generation quarantines the dataset |
| T12 | `process` → `wait` / `error` | sweep: lease expired | dial still routes the submission to the pool (shadow: always) | clear the attempt; `spent_attempts` + 1; at the third spent attempt → `error`, submission `grader_error` (shadow: row `failed`) |
| T13 | `process` → `error` | sweep: lease expired | dial no longer routes to the pool | `result` "converted to legacy"; `add_judge_job` starts a legacy generation; spends nothing (a shadow job is never converted: T12 applies to it) |
| T14 | `process` → `wait` / `error` | sweep: ceiling passed | — | as T9 with class `timeout` (a shadow job's timeout is not counted toward the three-fault quarantine of §6.7); if the dial no longer routes the submission to the pool, the job that went back to `wait` is converted to legacy as in T13; job id listed `lost` in that worker's next heartbeat reply |
| T15 | `wait` → `error` | `JudgeRouting.reconcile!` after a dial change; the sweep, every minute, for up to 100 jobs | row locked with `SKIP LOCKED` and still `wait` (a job claimed meanwhile is left to finish); non-shadow; dial no longer routes to the pool | `result` "converted to legacy"; `add_judge_job` starts a legacy generation |
| T15a | `wait` → `error` | *Send to legacy* on the health line (§7.2) | row locked with `SKIP LOCKED` and still `wait`; non-shadow | `result` "converted to legacy"; `add_judge_job` with the pool route switched off for this call starts a legacy generation; audited |
| T16 | `wait` / `process` → `error` | rejudge: `add_judge_job` for the same submission | — | `Job.supersede!` (4.7.2) moves every waiting or processing job of the submission — pool, legacy and shadow — to `error`, "superseded by rejudge"; a `process` job's next request fails the lease check (T5); `shadow_gradings` rows of the old generation → `superseded` |
| T17 | `process` → `wait` | `release` | lease check | spends nothing; clear the attempt |
| T18 | `error` → `wait` | Retry / Retry All | current generation; submission exists and is not `done` / `compilation_error` (`Job.split_retryable`, 4.7.2) | `spent_attempts` 0 (`attempts` is left: it numbers the events); `excluded_worker_ids` cleared |
| T19 | (dataset) quarantined → released | *Release* on the Graders page | — | its waiting jobs become claimable again; audited |
| T20 | `success` / `error` → deleted | `Job.clean_old_job`; *Clear All* (error rows) | age (1 day / 30 days); none for *Clear All* | events deleted with the job |

What the table guarantees, and the review round 1 point each line closes:
a superseded job can never write the submission (T5, T16; point 2); a
retried request never writes twice (T4, T6; point 3); no `grade` job is
left without a path once the dial moves (T13, T15; point 4), and one no
worker can take is shown and can be sent to legacy (T15a; round 2 F10); a
hung runner ends at its ceiling (T14; point 5); a bad dataset stops itself, not the
workers (T11; point 6); a shadow job never touches the submission (T2, T6,
T12; point 1).

## 8. Legacy path during the transition

The legacy boxes and the pool share one `jobs` table and never see each
other's jobs. The agent may run on the same host as legacy boxes using box
ids the legacy watchdog does not manage (cp-worker: 9–16 are free). A server
without the judge API is simply absent from every agent's config and is
served by its own boxes as today. Phase 4 retires: `Grader` main loop and
watchdog, the cron entry, `worker_datasets`, `WorkerController`, the shared
passcode, and `GraderProcess` (kept read-only for one release for history).

### 8.1 What the legacy path already does (release 4.7.2)

Three hardening fixes shipped before phase 0 (revs 2251–2254, released as
4.7.2 on 2026-10-08). The pool keeps their behaviour, and they differ from
the design sketched in the handoff in the ways listed here.

- **Bounded checker and initializer** (rev 2251). `JudgeBase#run_bounded`
  runs a command in its own process group and kills the group at the
  deadline. A checker gets `JudgeBase::CHECKER_TIMEOUT` (30 s): on expiry
  the testcase gets `!` and the submission continues. A dataset initializer
  gets `INITIALIZER_TIMEOUT` (120 s): on expiry the submission gets a
  grading error and the `worker_datasets` row rolls back to `created` with
  its transaction, so the next job retries. Both can be overridden in
  `worker.yml` under `limits:`. The agent's per-phase deadlines (§9.6) use
  the same defaults.
- **Stuck-box watchdog** (rev 2251). `Grader.plan_box` kills a box's grader
  when its heartbeat is older than 600 s *and* the process is older than
  600 s, so a grader just respawned on a box with an old heartbeat
  survives.
- **Rejudge supersedes the running grading** (rev 2253). `add_judge_job`
  first calls `Job.supersede!`: the submission's waiting and processing
  jobs become `error`, "superseded by rejudge". The grader checks
  `Job.chain_current?` after it claims a job and again before every write
  (compiled binary and status, evaluation row, score, grading error). The
  chain check counts *every* row of a submission, not only compile rows —
  the chain id is the compile job's id, or `parent_job_id` for evaluate
  and score rows — because `Job.clean_old_job` deletes a successful compile
  row after a day but keeps the chain's error rows for 30, and "no newer
  compile job" alone would let a superseded error row look current again.
  The pool replaces the check with `current_job_id` (§6.2 rule 2); §7.3
  keeps the two in step.
- **One evaluation per submission and testcase** (rev 2253). The migration
  deleted the orphan rows and built the unique index; the evaluator writes
  `find_by || create_or_find_by!`, so a judge host deployed before its web
  host has migrated never creates a duplicate.
- **Retry guards** (rev 2252). Retry and Retry All re-queue a failed job
  only when its submission still exists, is not `done` or
  `compilation_error` (a newer chain finished, and its rows may all be
  gone), and the job's chain is current (`Job.split_retryable`); the toast
  counts the skipped jobs. Retry of a `grade` job uses the same guard with
  `current_job_id` (§7.8 T18). Clear All is unchanged.

None of the three sandboxes the checker; that is phase 0 slice 0.3 (§10).

## 9. Agent

Plain Ruby, no Rails. Lives in this repo under `judge_agent/` with its own
`Gemfile` (net/http, json, logger; no ActiveRecord) and shares the engine
library (§9.1). Same release tag as the web app; the protocol version is a
constant checked in the handshake.

### 9.1 Engine library (phase 0)

`lib/cafe_judge/` becomes a plain-Ruby library over the envelope: `Envelope`
(typed reader), `Compiler::*` (today's per-language classes, minus
ActiveRecord), `Evaluator`, `Checker`, `IsolateRunner`, `LanguageProfile`
(today's constants from `Problem#exec_filename`,
`JudgeBase#builtin_isolate_options`, `#isolate_need_cg_by_lang`, overridable
by envelope values), a `HostConfig`, and a `ResultSink` interface
(`compiled`, `testcase`, `done`, `failed`). `app/engine/*` becomes adapters:
`EnvelopeBuilder` (AR → envelope), `ActiveRecordSink` (today's writes), and
the legacy `Grader` loop calls the library. `Scorer` stays in the Rails app
(it is DB arithmetic). `engine:smoke` and `Replay::*` prove equivalence at
every slice.

**`HostConfig`** (review round 2, F1) is everything the engine reads about
the machine it runs on, and the only place it reads it from: compiler
paths, the isolate path, the host options (`isolate_options`,
`compiler_options`), the checker and initializer timeouts, the
`sandbox_network` block, and the judge directories. The legacy path fills
it from `worker.yml`, the agent from `agent.yml`. The library never reads
`Rails.configuration.worker`. The sandbox options of a run are the
envelope's `language.isolate_options` followed by `HostConfig`'s for that
language; the host tools that exist today (`SandboxDetect`,
`WorkerConfigPatch`, `LangCheck`, `SandboxNetwork`) move onto the library
and `HostConfig` with the engine (§12).

**What the sink is told** (review round 2, F6 and F7):

- `testcase(...)` carries isolate's status with the result. When isolate
  itself fails on one testcase (status `XX`), the library still reports
  it through `testcase` and goes on, because that is what the legacy path
  does: the testcase gets `!` (`Evaluation` result `grader_error`) and
  grading continues. `ActiveRecordSink` keeps exactly that, so phase 0
  replays legacy grading without a difference. The agent's sink is the
  one that turns an `XX` into `failed(isolate_failed)` (§9.9).
- `failed(...)` carries the staff message, the message for the student
  and the two flags `GraderError` has today (`end_job`,
  `update_submission`), so the legacy adapter can keep its behaviour and
  the agent can fill the failure report (§6.6).

### 9.2 Process model

- **agent** (one per host, systemd `cafe-judge-agent.service`,
  `Restart=always`): threads for one claim loop per server, the heartbeat
  loop, the policy applier, the local scheduler, and the cache janitor.
- **runners**: forked children, one per box, bound to that box id for life,
  JSON-lines over a pipe pair. A runner executes one phase (compile or run of
  one or more testcases) and reports events back; the agent posts them. A
  runner crash is an infrastructure error for its job; the agent restarts
  the runner and cleans the box (`isolate --cleanup`).
- **SIGTERM** = drain: no new claims, finish running jobs (bounded by
  `drain_timeout_s`), release the rest, exit. **SIGHUP** = reload config
  (servers, tokens, weights) without dropping jobs.

### 9.3 Lanes, prefetch, local scheduling

```yaml
worker:
  runners: 8
  compile_lane: {share: 10%, min: 2}   # 8 runners → 2 compile, 6 run
  reserve_cores: 1
```

- The agent claims when it has an idle run-lane runner **or** when the
  compile lane is idle and the local backlog is below the **prefetch bound**
  (2 × compile-lane size). The bound keeps a host from holding leased jobs
  another host could run.
- A compile-lane runner compiles immediately and posts `compiled`. A compile
  error completes the job there, so students get it after one claim plus
  one compile regardless of the run backlog — today's compile-only boxes,
  without a job type.
- A successful compile queues the job locally for the run lane. The run lane
  takes one submission at a time per runner; when several run runners are
  idle, one submission's testcases spread across them (same binary on local
  disk), up to the server's `max_runners_per_job` (§7.6).
- **One scheduler owns the idle budget.** The claim loops do not claim on
  their own: each asks the scheduler how many jobs it may claim from its
  server now, and the scheduler counts idle runners, jobs already claimed
  but not started, and the prefetch bound across all servers at once. Two
  claim loops can therefore never both claim against the same idle runner
  (review round 1 point 9).
- **Weighted service across servers.** When jobs from several servers wait
  locally, the scheduler shares runner time between them in proportion to
  their weights (worker config), by deficit round robin over sandbox
  seconds (`cost.estimate_s`). A server with nothing waiting gives its
  share to the others. Revision 1 ordered by weight first, which let a
  busy high-weight server starve a low-weight one. Within one server, the
  order is job priority, then claim time.
- **Concurrency is counted in jobs.** A server's `max_concurrency` caps how
  many of its jobs are in any lane at once; `max_runners_per_job` caps how
  far one job spreads. Neither counts runners.
- **Memory is accounted per job.** Each running phase reserves its
  dataset's `memory_limit` per runner it uses (a compile reserves a fixed
  `compile_mb`, default 1,024). The scheduler starts a phase only while the
  reservations fit in host memory minus `reserve_mb` (default 2,048).
  Eight runners at 256 MB use a fraction of cp-worker's 32 GB, but eight
  runners on a dataset with a 4 GB limit would ask for all of it; the
  reservation makes the runners beyond 30 GB wait instead.
- **No preemption.** A running phase is never stopped for a higher-priority
  job; priority and weight only decide what starts next.
- **Small-job reserve** is the compile lane itself: jobs with
  `cost.estimate_s` below `small_job_s` (default 3 s) may run in the compile
  lane when the run lane is full, and only while no compile is waiting.
  Trivial submissions never queue behind long ones, and a compile that
  arrives waits at most for one small job to finish on its runner
  (revision 1 said compiles "never queue behind small runs", which a
  non-preemptive scheduler cannot promise).

### 9.4 Language handling

Phase 0 keeps the per-language compile classes in the library, keyed by
`language.name`, with `LanguageProfile` holding the constants the envelope
can override. `LanguageProfile` holds language-level values only. What a
host adds — a mount for the JDK's configuration directory, the Pascal unit
directory as a compiler flag, the directory of the `digital` jar — comes
from `HostConfig` (§9.1), is never in an envelope, and is worked out per
host by the detect command (`engine:detect` on a legacy host, `cafe-judge
detect` on a pool worker; both write it into the host's file and never
change a line that is there). A language whose compiler path is missing on
the host is a grading error that says so (rev 2284); on the pool the job
is never claimed by such a worker, because the worker does not report
`lang:<name>`. Moving the constants into `languages` table columns and
building the envelope from them is the backlog item (issue #42), listed as
an optional slice in phase 1 (§12); the protocol does not change when it
lands.

### 9.5 Cache and job directories

```
/var/lib/cafe-judge/
  cache/sha256/ab/abcd…        # content-addressed files, immutable
  jobs/<server>/<job_id>/      # envelope.json, source/, bin/, tc/<n>/{meta,stdout,stderr}, agent.log
  init/<sha256-of-inputs>/     # PostgreSQL initializer workspaces (JudgeBase#run_initializer today)
```

- A job directory is built from the cache with hard links, so a dataset's
  files exist once per host regardless of how many jobs use them.
- The initializer workspace is keyed on the hash of all its inputs
  (initializer files + testcase files), so it is rebuilt exactly when any
  input changes.
- **PostgreSQL workspaces are namespaced** (review round 1 point 7). Today's
  initializer (`lib/templates/postgres/postgresql_initializer.rb`) and
  compiler (`app/engine/compiler/postgres.rb`) name tables by the bare
  testcase id (`<table>_<testcase_id>`), so two servers — or two datasets
  whose testcase ids collide — would overwrite each other's tables on a
  shared worker. Each workspace gets its own PostgreSQL schema,
  `cj_<server>_<first 12 hex of the workspace hash>`, and every statement
  of the initializer, the compile step and the run sets `search_path` to
  it. The per-testcase table renaming stays inside the schema. The janitor
  drops a schema with its workspace.
- Janitor: job dirs older than 24 h removed; cache trimmed LRU above
  `cache_max_gb` (default 20); disk below `low_disk_mb` (2,048, as
  `GraderProcess::LOW_DISK_MB`) pauses claims and is reported in the heartbeat.

### 9.6 Capabilities and admission

At start the agent detects: `lang:<name>` for every compiler path in config
that exists, `cg` if `isolate --cg --init` succeeds, `mem:<MB>` from the
host. It refuses to start with `runners > cores − reserve_cores`, and
pauses claims while the 1-minute load average exceeds `cores × 1.5` or disk
is low. There is no timing setting: the limits arrive in the envelope
(§6.3). Revision 2's `wall_slack_s` is gone; it described the rule before
rev 2342, and a per-worker value would make a verdict depend on the worker.

Two capabilities are proven by a test, not read from the config, and the
test is repeated while the agent runs (review round 2, F5 and F10):

- **`net`**: `sandbox_network.allow` is non-empty and the network gate's
  self-test passes (network gate spec §4.3: a sandboxed program with
  network is refused on an address that is not on the list). The agent
  runs it at start, and again before the run phase of every network job
  unless it passed within the last 60 seconds, as the legacy evaluator
  does. A failure there is `net_gate_missing` (§6.7): the job goes back
  unspent and the agent stops reporting `net` until the test passes again
  (it retries every minute). A network dataset therefore never runs on a
  worker whose rule was removed after it started.
- **`postgres`**: `postgres:` is configured and a program in a box with
  network can connect to it. On a host with the network gate installed
  that needs `sandbox_network: postgres: true`; without it the connection
  is refused, and a worker that reported `postgres` from its config alone
  would grade every PostgreSQL submission as wrong.

**Per-phase deadlines** (review round 1 point 5). The agent gives every
phase its own deadline and, at expiry, kills the runner's process group,
cleans the box and reports `timeout` with the phase — except an
initializer, which is reported as `initializer_failed` (a dataset fault,
§6.7), and a checker, which gives `!` on its testcase:

| Phase | Deadline |
|---|---|
| fetch | 60 s plus 1 s per MB still to download |
| init (dataset initializer) | `initializer_timeout_s`, default 120 s (as `JudgeBase::INITIALIZER_TIMEOUT`) |
| compile | the envelope's `language.compile_wall_s` + 10 s (isolate's own bound for the compile is its wall-clock limit, 21 s for C++ and 61 s for Go; a deadline below it would turn a slow but legal compile into a job fault) |
| run, per testcase | isolate's own limits already bound it (`cpu_kill_s`, `wall_limit_s`); the agent adds a backstop of `wall_limit_s` + 5 s for an isolate that does not return |
| check, per testcase | `checker_timeout_s`, default 30 s (as `JudgeBase::CHECKER_TIMEOUT`); a checker timeout is a `!` on that testcase, not a job failure (§6.6) |

The server's ceiling (§6.4) is built from these same deadlines plus 60 s
per stage, so it sits above all of them, for the case where the agent
itself is what hangs.

### 9.7 Config file

`/etc/cafe-judge/agent.yml` (readable only by the agent's user
`cafe-judge`, §10; `agent.yml.SAMPLE` tracked, per the uppercase-SAMPLE
convention):

```yaml
worker:
  name: cp-worker-1
  runners: 8
  compile_lane: {share: 10%, min: 2}
  reserve_cores: 1
  judge_dir: /var/lib/cafe-judge
  isolate: /usr/local/bin/isolate
  small_job_s: 3
  cache_max_gb: 20
  compile_mb: 1024
  reserve_mb: 2048
  checker_timeout_s: 30
  initializer_timeout_s: 120
  compilers: {cpp: /usr/bin/g++, c: /usr/bin/gcc, python: /usr/bin/python3, java: /usr/bin/javac, …}
  # written by `cafe-judge detect WRITE=1`, never by hand (§9.4):
  # isolate_options: {java: "-d /etc/java-21-openjdk"}
  # compiler_options: {pas: "-Fu/usr/lib/x86_64-linux-gnu/fpc/3.2.2/units/x86_64-linux/*"}
  # postgres: {host: 127.0.0.1, port: 5432, …}
  # sandbox_network:            # network gate spec §4.2; absent = no `net`
  #   allow: ["192.0.2.10:443"] # ip:port, TCP
  #   postgres: true            # let boxes reach this host's PostgreSQL
servers:
  - {name: cp-grader, url: https://grader.nattee.net/grader, token: "…", weight: 3}
  - {name: cedt,      url: http://10.0.5.80,                 token: "…", weight: 1}
```

Adding a server is one line; rotating a token is one value; both take
effect on SIGHUP. `sandbox_network` replaces revision 2's
`allow_share_net: true`, which would have given a network program every
address the worker can reach. After a change to it an operator reinstalls
the firewall rule with root (`cafe-judge netgate` prints the rule and the
commands, as `engine:netgate` does); the agent itself never runs as root.

### 9.8 Logs and CLI

- `log/agent.log`, rotated by size (10 × 50 MB); one `agent.log` per job
  directory, kept with it for 24 h. No single ever-growing judge log.
- `bin/cafe-judge`: `check` (config + capabilities, including the
  per-language compile-and-run check that `engine:langcheck` does today
  and the two capability tests of §9.6; exit non-zero if the host cannot
  start), `detect` (the host options this machine needs, §9.4), `netgate`
  (§9.7), `status` (servers, runners, current jobs, last error
  per server), `job <server> <id>` (that job's log and artifacts), `replay
  <envelope.json>` (run a downloaded envelope locally with a null sink, the
  reproduction tool for failure reports), `drain`.

### 9.9 Failure classification

Each class belongs to one fault domain (§6.7); the domain decides what
stops.

| Condition | Class | Fault domain |
|---|---|---|
| compiler binary missing, `isolate` missing, `--cg` unsupported | `missing_compiler` | worker: the agent pauses itself for every server |
| `ENOSPC`, disk below threshold | `disk_full` | worker |
| isolate returns `XX` (reported by the library as a testcase result, §9.1; the agent's sink makes it a failure) | `isolate_failed` | job; worker on the second within 10 minutes |
| the network gate's self-test fails before a network run (§9.6) | `net_gate_missing` | capability: the job goes back unspent, the agent stops reporting `net` |
| uncaught exception in a runner or the agent's job handling, a runner crash | `agent_exception` | job; worker on the third within 10 minutes |
| a phase passes its deadline (§9.6), the server's ceiling passes | `timeout` | job |
| dataset initializer exits non-zero or times out | `initializer_failed` | dataset: quarantine |
| file endpoint answers 410 | `file_gone` | dataset: re-snapshot, then quarantine if it repeats |
| downloaded file does not match its hash, three times | `hash_mismatch` | dataset |
| envelope fails schema validation | `bad_envelope` | dataset |
| connection refused, timeout, 5xx, 429; any other fetch failure after 3 tries | `fetch_failed` | server or network: back off from that server |
| checker crashes or times out on one testcase | — | none: `!` on that testcase (§6.6) |
| compile error, RE, SG, TO, wrong answer, partial | **verdict** | submission; never an error |

### 9.10 Deployment

The automation repo gains a host role `worker`: checkout, `bundle install`
in `judge_agent/`, `cafe-judge check`, `systemctl restart
cafe-judge-agent`, then `cafe-judge replay` of a bundled sample envelope as
the smoke step (replaces `engine:smoke` on worker-only hosts). The per-host
`agent.yml` is created from `.SAMPLE` once and never overwritten.

## 10. Security

- One bearer token per worker × server pair, issued on the server, stored as
  a digest, shown once, revocable, audited. Scope: the judge API only. It is
  a grade-altering secret and is handled like the DB password.
- HTTPS wherever a server has it (grader.nattee.net via the proxy); plain
  HTTP only inside 10.0.5/24. The toi box on 10.24.0.0 must use HTTPS.
- The agent fetches files only from the issuing server's `base_url`, verifies
  `sha256` and size, and caps output files at 50 MB (today's `-f 50000`).
- The server validates every progress / complete against the job's lease
  token and worker id; a stale lease is 409 and logged.
- Per-worker claim rate limit (default 20/s) protects Passenger from a
  misconfigured agent; so do the limits on heartbeat (5/s), progress (200/s)
  and complete (100/s), each per web process (429 beyond). A request body
  over 2 MB is refused (413) before it is parsed, and one attempt stores at
  most (testcases × 3 + 100) progress events (422) (final review D1,
  2026-12-25).
- Student code runs in isolate exactly as today; per-server separation on
  the worker is by directory, and runners of different servers share the
  host, as today's boxes share it.
- Any authenticated worker may fetch any file the server holds by its hash;
  the files endpoint does not check that a leased job names the file. The
  token is already a grade-altering secret, so this adds no new trust.
- **Network for a sandboxed program is per dataset and gated** (network
  gate spec): only a dataset an admin switched on runs with `--share-net`,
  only in its run phase, and only on a worker that proved its firewall
  rule lets box users reach the worker's address list and nothing else
  (§9.6). The list is per worker: every network dataset of every server
  the worker serves can reach every address on it, so a pooled worker's
  list is the union its operator accepts. With `postgres: true` the
  worker's own PostgreSQL is on that list too, and a network dataset's
  program could then try to connect to it; `cafe-judge check` warns when a
  worker has both an `allow` list and `postgres: true`, and the simple
  rule is to give the two jobs to different workers. What the gate does
  not cover is in the network gate spec §4.3.
- **Checkers and initializers run inside isolate** in the agent (phase 0
  slice 0.3): their own box, no network except the PostgreSQL connection
  an initializer needs (`--share-net`, only on a worker with the `postgres`
  capability; on a gated host the box's user is inside the gate's range,
  so that connection needs `sandbox_network: postgres: true`), the job
  directory read-only apart from their output, and the deadlines of
  §9.6. The agent runs as its own unprivileged user
  `cafe-judge`; `agent.yml`, which holds every server's token, is readable
  by that user only, so nothing inside a box can read it. The legacy path
  gets the same sandbox in slice 0.3, with a `worker.yml` switch
  `checker_sandbox: false` kept for one release so a legacy host can fall
  back without a redeploy; the agent has no such switch. Slice 0.3 is
  proven by the replay test in the handoff (§4 there): every custom-checker
  and PostgreSQL dataset on the prod copy, 100 sampled submissions each,
  no difference beyond T→P and x→P.

**Trust domain.** Whoever can upload a checker or a dataset initializer can
run code on the judge host outside the student sandbox, as the user that
runs the grader. On cp-grader that is 18 admins and 39 enabled group
editors (§3). Today the reach is one server's judge host. On a pooled
worker it would be every server that worker serves: their cached testcases
and answers, their job directories and their tokens. Hence the order: no
pool worker serves any server before slice 0.3 ships, so the pooled
exposure never exists.

**Interim decision (dae, 2026-10-04): accept the exposure** on today's
per-server judge hosts until phase 0 ships sandboxed checkers. Uploads are
not restricted meanwhile (§15).

## 11. Testing

| Layer | Proves | Tool | Where |
|---|---|---|---|
| Contract | state machine of claim / progress / complete / release, lease expiry and sweep, idempotency, 426 on version, 401/409 paths | rswag spec → `swagger/judge/v1.yaml`, part of `bin/rails check`; the agent's suite runs against a stub server (small Rack app in `judge_agent/test/`) built from the same YAML | CI |
| Engine equivalence | library grades exactly as the in-process engine | `engine:smoke` and `Replay::ReplaySampler` + `ReplayDiff` run through both adapters; only T→P and x→P are benign. `ReplayDiff` today ignores points (review round 1 point 8; `engine:smoke`, the deploy gate, does compare them): slice 0.5 makes it compare points and per-testcase scores with one verdict vocabulary, and moves ahead of slice 0.3 so nothing relies on it first | local, prod copy |
| Agent unit | lanes, prefetch bound, one budget owner, weighted service, memory reservation, cache, failure classification by fault domain, per-phase deadlines, `lost` handling, config reload, drain | minitest in `judge_agent/test/`, isolate stubbed | CI |
| Stress | the ceiling and what breaks first | `judge:stress` rake task enqueues sampled past submissions as `grade` jobs at low priority; collect claim latency and throughput from `judge_job_events`, Passenger queue depth, MySQL load, and the CPU/wall ratio of every run | staging: grader-cp-backup 10.0.5.55 with a prod DB copy + a fresh worker VM |
| Shadow | real traffic, zero student impact | `judge.shadow_share` on cp-grader through at least one quiz; mismatches reviewed on the shadow card | production |
| Canary | real students, limited blast radius | `judge.pool_share` 10 → 50 → 100 on one server, a week each, legacy boxes still enabled | production |
| Soak | nothing missed | legacy boxes disabled, not deleted, for a term | production |

Stress targets from §3: sustain 60 submissions/min and burst 80/min for 10
minutes with claim latency flat; then raise until something gives, and
record what.

**Acceptance scenarios** (review round 1 point s4). Each is a contract test
against the server (rswag or an integration test) and, from phase 2, an
end-to-end run on staging with a real agent. Each names the §7.8
transitions it proves.

| Scenario | Expected |
|---|---|
| A `complete` reply is lost; the agent sends it again | second call 200, no second score, one `completed` event (T6) |
| Progress events arrive twice and out of order | each `(attempt, seq)` written once; every testcase ends with exactly one evaluation row (T4) |
| A job's lease expires, a second worker claims it, then the first worker's late progress arrives | late progress 409; nothing written; first worker kills its runner (T5, T12) |
| Rejudge while a pool job runs | old job `error` "superseded by rejudge"; its next request 409; new generation scores; no evaluation row from the old one survives (T16, T1) |
| Shadow job fails three times | shadow row `failed` with the report; submission and its evaluations untouched (T12, T2) |
| Testcase added to the live dataset while a job runs | complete starts a new generation instead of scoring (T7) |
| Checker replaced while a job waits | the waiting job still fetches the old checker by hash (24 h retention) and grades against its snapshot |
| Server restarts mid-job | the agent backs off, then posts; idempotent writes leave one copy of each event (T4) |
| Dial set to 0 with jobs waiting and jobs leased | waiting jobs converted to legacy at once; leased ones finish or are converted when their leases expire (T15, T13) |
| A runner hangs and the agent keeps renewing | the job ends at its ceiling, counted as a job fault (T14) |
| A dataset's initializer fails | dataset quarantined; no worker pauses; *Release* resumes its jobs (T11, T19) |
| Lease sweep stops running | health line red within 5 minutes |
| Cold cache: a new worker's first job on a dataset it has never seen | claim → `compiled` latency and fetch time recorded in the ledger for a typical (14 × 663 KB) and the largest dataset; the target is set from the measurement, and the fetch deadline (§9.6) must sit above the largest |

## 12. Phases and slices

Everything lands on `master` in releasable slices (dae, 2026-10-04): each
slice keeps `bin/rails check` and `engine:smoke` green and is either inert
behind the dial or verified by the replay diff. No feature bookmark; an
unfinished slice stays in a local bookmark or the clone workspace, never
pushed. Sizes are sessions of a few hours. Each phase gets its own
implementation plan under `docs/superpowers/plans/` and its own ledger; the
next phase's plan is written when the previous phase ships.

**Freeze windows:** no phase-0 slice deploys within 7 days before a quiz or
final; `judge.pool_share` and `judge.shadow_share` change only while no
contest is active on that server and never on an exam day.

| Phase / slice | Content | Size |
|---|---|---|
| **Pre-phase-0 hardening** — shipped in 4.7.2 (revs 2251–2254): bounded checker and initializer, stuck-box watchdog, rejudge supersede + chain check, unique evaluations, retry guards (§8.1) | | done |
| **0 — engine extraction** (standalone value: cleaner engine, sandboxed checkers, groundwork for issue #42). Slices in this order: 0.1, 0.2, 0.5, 0.3, 0.4 | | 4–5 weeks |
| 0.1 | `lib/cafe_judge/envelope.rb` + `EnvelopeBuilder` (AR → envelope) + JSON schema + builder tests; **`HostConfig` and the split of sandbox options into language-level and host parts** (§9.1), which the builder needs before it can fill `language.isolate_options`; the timing fields and `network_access` in the snapshot | 1–2 |
| 0.2 | `Compiler::*` on the envelope and `HostConfig`; `ActiveRecordSink`; legacy `process_job_compile` through the library; `SandboxDetect`, `WorkerConfigPatch` and the compile half of `LangCheck` on the library (`engine:detect`, `engine:langcheck` keep working) | 2 |
| 0.5 (before 0.3) | `ReplayDiff` compares points and per-testcase scores (§11); `engine:smoke` and `Replay::*` through the library; replay diff on 100 sampled submissions per language on the prod copy, recorded in the ledger | 1 |
| 0.3 | `Evaluator` + `Checker` + `IsolateRunner` on the envelope; legacy evaluate through the library; **checkers and initializers inside isolate** with the `checker_sandbox` fallback switch (§10), proven by the replay test of every custom-checker and PostgreSQL dataset and a fleet census of checker types; `SandboxNetwork` and the run half of `LangCheck` on the library (`engine:netgate` keeps working); an engine test of the network run path (the replay cannot cover it: `engine:smoke` skips network datasets on purpose); on a host with the network gate installed, a PostgreSQL initializer in its box reaches PostgreSQL with `postgres: true` and fails as the notice says without it | 3–4 |
| 0.4 | `LanguageProfile` registry replacing the scattered language-level constants (the host part already moved in 0.1) | 1 |
| **1 — server side** (standalone value: timeline + error card for legacy boxes too; tokens replace the passcode) | | 4–5 weeks |
| 1.1 | `judge_workers` table, model, token page with rotation (two digests), audit actions | 1 |
| 1.2 | `jobs` columns incl. `envelope` and `deadline_at`, `grade` kind, legacy exclusion (claim, reclaim, *Clear All*, *Retry All*) and a non-shadow `grade` as a chain start (§7.3), `submissions.current_job_id`, dial keys, routing in `add_judge_job`, `JudgeRouting.reconcile!` | 1–2 |
| 1.3 | judge API: heartbeat with `{job_id, lease}` pairs + policy, two-step claim, files by hash; `blob_digests` + backfill; 24 h file retention | 2 |
| 1.4 | progress + complete + failure report under the rules of §6.2; server-side scoring from the snapshot, with the scorer-error and no-testcase cases (T6, T6b); `judge_lease_sweep` (1 minute, per-stage ceiling); `judge_job_events`, also written by the legacy `take_oldest_waiting_job` / `Job#report` (`claimed`, `completed`), so the timeline covers legacy boxes from this slice on; contract tests for every §7.8 transition | 2–3 |
| 1.5 | Graders page: Judge Workers card (manual and automatic pause), health line incl. jobs no worker can take and *Send to legacy* (T15a), job timeline, failure detail, envelope download | 2 |
| 1.5a | fault domains on the server: `excluded_worker_ids`, dataset quarantine and *Release*, the quarantine list on the Graders page | 1 |
| 1.6 | shadow mode: separate enqueue (`ShadowGrading.enqueue`), `shadow_gradings`, diff when both are final, shadow card | 1 |
| 1.7 | rswag spec + `swagger/judge/v1.yaml` + `/api-docs` entry + `doc/Judge-Worker-Pool.md` | 1 |
| 1.8 (optional, issue #42) | `languages` columns for the profile values; builder reads them | 1–2 |
| **2 — agent** | | 4–6 weeks |
| 2.1 | skeleton, config, capabilities detection with the `net` and `postgres` tests (§9.6), `cafe-judge check` / `detect` / `netgate` | 1–2 |
| 2.2 | HTTP client, claim loops, heartbeat + policy applier, version handshake | 1–2 |
| 2.3 | runners (fork), box lifecycle, pipe protocol, crash recovery | 2 |
| 2.4 | cache by hash, job directories, initializer workspace with its own PostgreSQL schema (§9.5), janitor | 1–2 |
| 2.5 | lanes, prefetch bound, one scheduler owning the idle budget, weighted service, memory reservation, small-job reserve | 2 |
| 2.6 | failure classification by fault domain, automatic pause and backoff, per-phase deadlines, per-job logs, `status` / `job` / `replay` CLI | 1–2 |
| 2.7 | systemd unit, drain/reload, deploy role in the automation repo | 1 |
| 2.8 | stub server + contract tests; agent unit tests | 2 |
| 2.9 | `judge:stress` task; staging run on .55 + worker VM; the acceptance scenarios of §11 end to end; results in the ledger | 2–3 |
| **3 — shadow** on cp-grader through one quiz | calendar-bound | — |
| **4 — canary, cutover, soak, retire** | dial 10 → 50 → 100 per server; legacy disabled a term; then remove `Grader` loop/watchdog/cron, `worker_datasets`, `WorkerController`, passcode; `GraderProcess` read-only one release, then dropped | 1–2 for the retire slices |

**Rollback at any point:** dial to 0 (waiting `grade` jobs are converted at
once, leased ones finish or are converted when their leases expire; §7.8
T13, T15), pause the worker on the server's page, or stop the agent
service (leases expire within 2 minutes and the 1-minute sweep converts or
re-queues them).

## 13. Documentation to keep current

- `doc/Judge-Worker-Pool.md` (new, phase 1.7): operator reference — protocol
  summary, config file, page controls, failure classes, runbook.
- `CHANGELOG.md`: user- and operator-facing slices (token page, dial keys,
  page cards, the agent) in the commit that lands them.
- `doc/backlog.md`: issue #42 entry points here; the deferred items in §14
  get entries when they are deferred.
- `CLAUDE.md` Background Processing section: one paragraph once phase 2
  ships.

## 14. Deferred, with the condition to reopen

| Item | Reopen when |
|---|---|
| Central broker (approach C) with a fleet dashboard | the server × worker config matrix or cross-server priority becomes a recurring operator chore |
| Server → worker wake-up nudge | measured idle polling load on Passenger matters; `poll_ms` in the policy is the first lever |
| isolate box reuse across testcases of one submission (init once, run many) | profiling shows isolate init/cleanup dominates short testcases |
| Storing testcase outputs for the timeline | a diagnosis needs them; `evaluations.output` exists unused |
| Preemption of a running phase for a higher-priority job | a measured case where exam compiles wait behind long runs despite the compile lane |
| Files endpoint serving only hashes named by a job leased to the asking worker | workers are no longer all trusted alike (e.g. a worker run by another department) |
| Legacy chain check reading `submissions.current_job_id` instead of job rows | the legacy path outlives phase 4's schedule; until then the two checks are kept in step (§7.3) |

## 15. Decision log

- **2026-10-03** — Approach B over A and C (dae). B's envelope and lease are
  designed so C is a drop-in.
- **2026-10-03** — Wire unit is one submission; per-testcase parallelism is
  internal to the host. Reason: no binary round trip, no fan-in on the
  wire, lanes recover the compile-first behaviour.
- **2026-10-03** — Scoring moves server-side. Reason: DB arithmetic, no
  sandbox; removes the score job's queue wait.
- **2026-10-03** — Root cause of the 2024–25 "more boxes = slower" memory is
  the missing `jobs.status` index, fixed 2026-09-08; B makes it structurally
  impossible to regress (pollers = hosts, batch claim, one indexed statement).
- **2026-10-04** — Lanes (compile share + minimum) replace the per-box
  job-type filter; capabilities replace manual routing; pause / concurrency /
  kinds live on the server's page, trust and host facts in the worker file.
- **2026-10-04** — Failure report and event timeline are protocol objects;
  infrastructure errors pause the worker and re-enqueue elsewhere; verdicts
  never reach the error card.
- **2026-10-04** — All work on `master` in releasable slices, no feature
  bookmark; freeze windows around exams; phases ordered so each has
  standalone value if the project pauses.
  *Reason* (added 2026-11-19: the entry had none, and dae asked why the
  rule exists while weighing a `judge-pool` bookmark; the rule was kept):
  1. A branch adds no protection. Each slice is safe on `master` without
     one: inert while `judge.pool_share` is 0 % (phase 1; the phase-2
     agent in `judge_agent/` is never loaded by the web app), or proven by
     the replay diff before it lands (phase 0). The same code reaches the
     fleet when it merges either way.
  2. A long-lived pushed bookmark drifts. During the pause from 2026-10-10
     to 2026-11-19 `master` changed `app/engine/` in six commits (revs
     2278–2286); a bookmark would have had to merge through the very files
     phase 0 rewrites. On `master` a finished phase keeps its value when
     the project pauses.
  3. The repository rule that every commit lands on `master` (CLAUDE.md)
     exists because commits made off `master` had to be grafted back and
     stripped, in 2026-05 and again 2026-07-21.
  Unfinished work lives in a local bookmark or the clone workspace, one
  slice at a time, never pushed.
- **2026-10-04** — **Interim trust: accept the exposure** (dae). Custom
  checkers and dataset initializers keep running unsandboxed on today's
  per-server judge hosts until phase 0 ships sandboxed checkers; no upload
  restriction meanwhile (handoff §6). What bounds it: today each judge host
  serves one server, and no pool worker serves any server before slice
  0.3, so the exposure never extends across servers (§10).
- **2026-10-04** — Review round 1 (independent session; every citation
  verified against the code and the prod copy): nine main points and four
  smaller ones; eight of the nine real, the ninth partly. Outcomes in
  `doc/judge-worker-handoff-2026-10-04.md` §2; revision 2 (2026-10-08)
  folds them in as the entries below.
- **2026-10-08** — **Generation = job id** (point 2). `submissions.current_job_id`
  names the current generation; only it may write the submission. The
  envelope is stored on the job at enqueue, and scoring reads that snapshot,
  not the live dataset. A changed set of testcases starts a new generation
  instead of scoring (§6.3, §7.4, §7.8 T7). The legacy path keeps its
  job-row chain check from 4.7.2; slice 1.2 makes `grade` rows start a
  chain so the two checks agree (§7.3).
- **2026-10-08** — **Five protocol rules** (point 3): heartbeat renews by
  `{job_id, lease}` pair; `seq` unique per `(job, attempt)`; `complete(done)`
  refused until every snapshot testcase has a result; lease check, writes
  and state change in one transaction with the job row locked; `409 lost`
  makes the agent kill the runner (§6.2).
- **2026-10-08** — **Shadow has its own enqueue, retries and storage**
  (point 1); it never goes through `add_judge_job`, and the diff runs when
  both gradings are final (§7.2).
- **2026-10-08** — **The sweep no longer re-routes everything** (point 4).
  An expired lease returns the job as the same generation; only a job the
  dial no longer routes to the pool is converted. A dial change converts
  waiting jobs at once (`JudgeRouting.reconcile!`). The sweep runs every
  minute instead of every 10, and its silence shows on the Graders page,
  because the 4.7.3 finding showed a recurring task can stop on every host
  without a sound (§3, §6.4, §7.5). Retry All re-queues only current
  generations (shipped for the legacy path in 4.7.2).
- **2026-10-08** — **Deadlines on both sides** (point 5): per-phase
  deadlines in the agent with the 4.7.2 defaults (checker 30 s,
  initializer 120 s); a server-side ceiling per attempt of
  `cost.estimate_s × 3 + 60 s` as round 1 decided, plus allowances for
  compile, initializer and a cold-cache fetch (§2 "ceiling", §6.4, §9.6).
  The allowances are new in revision 2: without them a PostgreSQL dataset
  whose initializer legitimately takes 120 s would pass a 14-testcase
  job's 102 s ceiling.
- **2026-10-08** — **Three fault domains plus the server/network one**
  (point 6): a job fault retries elsewhere; a dataset fault quarantines the
  dataset; a worker fault pauses that worker everywhere; a server or
  network fault backs off from that server. Manual and automatic pause are
  separate flags (§6.7). Revision 1 paused the worker for each failure,
  so one bad dataset would have paused every worker in turn.
- **2026-10-08** — **Checkers and initializers in isolate, PostgreSQL
  namespaced** (point 7): checkers and initializers move into isolate in
  slice 0.3, proven by the full replay test; the agent runs as its own
  user and nothing in a box can read `agent.yml`; each PostgreSQL workspace
  gets its own schema (§9.5, §10).
- **2026-10-08** — **`ReplayDiff` compares points before anything relies
  on it** (point 8): slice 0.5 moves ahead of 0.3 (§11, §12).
- **2026-10-08** — **Scheduling** (point 9): one scheduler owns the idle
  budget; weighted service by deficit round robin replaces weight-first
  ordering, which starved low weights; concurrency is counted in jobs,
  with `max_runners_per_job` capping spread; memory is reserved per job
  from its limit; no preemption, stated (§9.3).
- **2026-10-08** — **Smaller points**: SHA-256 per blob in
  `blob_digests`, and every file a snapshot can name is purged 24 h after
  it is detached instead of at once (s1 — the round-1 note said "kept while
  jobs reference them"; a fixed 24 h, the longest a job can wait, does that
  without reference counting, and `410 Gone` re-snapshots anything that
  slips past); a two-step claim, so a locking read never scans rows the
  capability filter skips (s2); token rotation with two digests and
  `rotate_token` audit rows (s3); the acceptance scenarios of §11 (s4).
- **2026-10-08** — **State-transition table, server side only** (round 1
  asked for one before phase 0): §7.8. Agent-side states wait for the
  phase 2 plan.
- **2026-10-08** — **Pre-phase-0 hardening shipped** as 4.7.2 (revs
  2251–2254); where the code differs from the handoff's sketch it is
  recorded in §8.1, and the pool keeps the same behaviour.
- **2026-12-02** — **Revision 3, after review round 2** (eleven points,
  all verified against the code at rev 2351; table in the handoff §2).
  One blocked phase-0 planning: the envelope would have carried the web
  host's sandbox mounts.
- **2026-12-02** — **Host options never travel** (F1): the envelope holds
  language-level sandbox options; each host adds its own from its file
  through `HostConfig`, the one place the engine reads the machine from.
  The split moves into slice 0.1, because the envelope builder needs it
  (§6.3, §9.1, §9.4, §12).
- **2026-12-02** — **The timing rule travels** (F3): the server computes
  the CPU kill point and the wall-clock limits with the rule of rev 2342
  and puts them in the envelope; `wall_slack_s` and the deferred
  "proportional wall slack" row are removed, since rev 2342 is that rule
  (§6.3, §9.6, §14).
- **2026-12-02** — **Ceiling per stage, from the agent's own deadlines**
  (F2). *Claude's choice, approved by dae 2026-12-03:* three stages (claim,
  `compiled`, `run_started`) with a new `run_started` event, and a fixed
  10 minutes for the wait between compile and run. The reviewer asked only
  that the ceiling be the sum of the deadlines and restart at `compiled`;
  the extra event keeps the wait for a run-lane runner out of the run's
  own bound (§2, §6.4, §6.5, §9.6).
- **2026-12-02** — **Network through the gate** (F5; network gate spec
  §4.5): `dataset.network_access` in the snapshot, `requires: net` from
  it, `sandbox_network` in `agent.yml` instead of `allow_share_net`. `net`
  is proven by the self-test and proven again before a network run, within
  60 seconds. *Claude's choice, approved by dae 2026-12-03:* a fourth fault domain, **capability**, for
  `net_gate_missing` — the job goes back unspent and the worker drops the
  capability, instead of pausing the worker for every server (§6.6, §6.7,
  §7.8 T10a, §9.6, §9.9, §10).
- **2026-12-02** — **`postgres` is a tested capability** (F10): a connect
  test from inside a box, because on a gated host the config alone does
  not say whether a box can reach PostgreSQL (§9.6).
- **2026-12-02** — **A job no worker can take is shown, not converted**
  (F10). *Claude's choice, approved by dae 2026-12-03:* the health line lists it after 5 minutes with
  *Send to legacy*; no automatic conversion, because the legacy queue does
  not route by host (§7.2, §7.5, §7.8 T15a).
- **2026-12-02** — **Only a non-shadow `grade` row starts a chain** (F4);
  the legacy reclaim, *Clear All* and *Retry All* are narrowed or extended
  for `grade` rows (F8) (§7.3).
- **2026-12-02** — **The sink keeps legacy behaviour for isolate `XX`**
  (F6) and **`failed` carries the student's message** (F7); a scorer error
  at complete ends the job with a 200, and a snapshot with no testcases is
  scored as today (T6, T6b) (§6.6, §9.1, §7.8).
- **2026-12-02** — **24 h file retention is an allowance, not a bound**
  (F9): the `410` path is what keeps grading correct; `resnapshot_of_id`
  marks a job that replaced a `file_gone` one (§7.1, §7.8 T11).
- **2026-12-02** — **Phase 0 carries the host tools** (F11): detect,
  langcheck and the network gate move onto the library in slices 0.2 and
  0.3, with a gated-host check and a test of the network run path (§12).
- **2026-12-03** — **Revision 3 approved** (dae), with the three choices
  above. Phase-0 planning starts.
- **2026-12-25** — **Phase 1 built (the server side).** Everything below dated
  2026-12-25 is a choice made while planning or building it; each is
  *Claude's choice — awaiting dae's approval*, and the text above was
  corrected where the choice changed it. Plan:
  `docs/superpowers/plans/2026-12-25-judge-pool-phase-1.md`.

  Choices made while planning (the plan's thirteen rulings):
  1. **The token digest is SHA-256, not BCrypt** (§7.7). The token is 32
     random bytes, so a slow hash protects nothing, and it would cost a
     check on every progress request.
  2. **`blob_digests` and the 24-hour file retention come before routing**
     (§7.1, slice 1.3 before 1.2): the stored envelope names files by
     SHA-256, so the digest table must exist before the first envelope.
  3. **A source is always inline in protocol 1** (§6.3): a source is a text
     column capped at 1,000,000 bytes; the schema keeps `source.sha256` for
     a later version and the server never emits it.
  4. **A submission whose envelope cannot be built goes to the legacy
     path**, whatever the dial says (a testcase with no attached file, an
     unusable file name, a manager problem with no submission filename). The
     legacy path already reports each to the student. To be revisited before
     phase 4 retires it.
  5. **At complete, T7 is checked before T6a** (§7.8): in the other order a
     testcase deleted mid-job gives three 422s and a grading error instead
     of a new generation.
  6. **The server computes `max_runtime` and `peak_memory` from the
     evaluation rows**, as the legacy scorer does; the two numbers in the
     complete body stay on the timeline.
  7. **The ceiling uses the default checker and initializer timeouts** (30 s,
     120 s), because the server cannot see a worker's `agent.yml`. Phase 2:
     `cafe-judge check` refuses larger values (§6.4).
  8. **`judge_job_events.event_type`** is the column of the wire field
     `type`; events the server writes itself have a NULL `seq` (§7.1).
  9. **The claim rate limit is per web process** (20 a second), because
     production has no shared cache store; it only has to stop an agent in
     a tight loop.
  10. **`shadow_gradings.diff_verdict` has a fifth value, `timing`**, because
      `Replay::ReplayDiff` has had it since phase 0 (§7.1).
  11. **A `fetch_failed` that reaches complete** returns the job unspent,
      like a worker fault, with no pause (the agent normally backs off).
  12. **The last run of a recurring task is stored in `judge_task_runs`**,
      because Solid Queue's own record says a run was scheduled, not that a
      worker ran it: the 4.7.3 finding (§7.1, §7.5).
  13. **Slice 1.8 (languages as data, issue #42) is not built**: optional,
      and it changes nothing on the wire.

  Choices made while building:
  14. **Two attempt counters (the largest change to this text).**
      `jobs.attempts` is the number of claims and only goes up (it is the
      envelope's `attempt` and the events' key); `jobs.spent_attempts` counts
      against the limit of three; a release, a worker or capability fault,
      a quarantine and a first `file_gone` spend nothing; Retry resets
      `spent_attempts` only. *Why:* the spec said "`attempts` − 1", which
      would give the next claim the same attempt number and so a repeated
      event key `(job, attempt, seq)`. *Cost:* one more column; operators see
      two counters (§2, §6.4, §6.7, §7.1, §7.8 T9–T12, T17, T18).
  15. **The dev database was not migrated during the build**, and the
      replays ran against an unmigrated database, which exercises the
      `Job.pool_schema?` guard. Replays and the production-copy measurements
      were run by the controller, not the implementers. *Cost:* a measurement
      that would have changed a task is found late.
  16. **Shared module file:** `app/services/judge_pool.rb` (the bare module,
      constants, `Invalid`, `writer_for`) is created once and each task adds
      to it; `JudgePool::` names are used inside callbacks only, so they
      autoload.
  17. **The final-status hook guards on the `shadow_gradings` table itself**
      (cached), not on `Job.pool_schema?`, because that table is a later
      migration than the pool columns.
  18. **The 429 spec clears the rate-limit store before each example**, so
      counts do not leak between examples.
  19. **`allowed_kinds` NULL means every kind the server knows**
      (`JudgeWorker::KINDS`, now `grade`); a stored value must be a comma
      list of known kinds. *Cost:* none until a second kind exists.
  20. **`reconcile!` stays synchronous**, so a rollback to dial 0 works on a
      host with no Solid Queue worker. *Cost:* a slow settings save on a
      queue of thousands of waiting jobs (about 14 queries each).
  21. **A failure to build an envelope (any StandardError except a
      transaction rollback) goes to the legacy path** with one warning in the
      log; the student never sees it. *Cost:* a pool-side bug looks like
      "legacy" and shows only in the log.
  22. **A gone dataset falls back to the live dataset; a gone submission, or a
      job with no dataset, ends the job in `error` with a result text.**
  23. **A bad heartbeat value is dropped or bounded and the heartbeat still
      answers 200**, so a worker keeps reporting. *Cost:* a broken agent's
      bad report is silent (blanks on the Graders page).
  24. **Lock order is worker row, then job row**, in every transaction that
      takes both; complete and release never lock a worker row (the worker's
      `last_failure` and the dataset's quarantine are written after the
      commit). *Cost if broken:* deadlocks between claim and complete.
  25. **The lease check does not look at `lease_expires_at`, and a renewal
      is not capped at the ceiling** (§6.2 rule 2 and §6.4 as written): a
      request that arrives after the lease ran out but before the sweep took
      the job back still passes; the ceiling is checked. This is safe
      because a claim needs status `wait` and a job back in `wait` has a new
      token.
  26. **`ScoreMath` does not sort.** The legacy `Scorer` keeps its SQL
      `ORDER BY`; `SnapshotScorer` orders through MySQL with the same
      expression, because the collation decides the letter order inside a
      group.
  27. **A dataset whose testcase groups are all nil keeps today's behaviour**
      (a grading error: three tries and the legacy sentence on the legacy
      path, a named error that ends the job at once on the pool); a backlog
      entry asks dae whether to score it as one group. The legacy path must
      not change behaviour in this phase.
  28. **A submission that cannot be saved ends the job as `error` and answers
      200** (the legacy path ignored the false), instead of a retry loop.
  29. **`settle!` never changes the response**; the quarantine is one guarded
      `update_all` plus an `AuditLog.record!` (no dataset validations).
  30. **`Job.pool_schema?` tests the newest pool column** (`spent_attempts`),
      so a database migrated half-way counts as not migrated.
  31. **A migration adds `judge_job_events(event_type, at)`**: failed and
      swept events are rare, so the escalation count is a small range scan.
      *Cost:* a third B-tree insert per event on a write-heavy table. A
      console *Send to legacy* writes an audit row with the note
      `actor: console`.
  32. **Jobs of a quarantined dataset are never listed as unclaimable**:
      they belong to the quarantine list. *Cost:* with no worker at all,
      staff release the dataset before sending its jobs to legacy.
  33. **Pausing an already paused worker is a no-op with a warning**;
      `pause_reason` joins the audited fields.
  34. **The `reclaim` health line is never red for a run that was never
      recorded** (a host with no Solid Queue worker has none). *Cost:* a host
      whose recurring tasks never started shows no warning, as before.
  35. **A live `grader_error` is not compared by the shadow diff**: the row
      stays graded, and the recurring cleanup marks it `structural` after a
      day if still errored. *Cost:* a legacy outage shows as "not compared"
      for a day.
  36. **A shadow job's faults never quarantine a dataset and never count
      toward the escalation.** *Cost:* a faulty dataset is found only by a
      live pool job.
  37. **A shadow job no worker took for an hour is ended by the sweep** (row
      `failed`, class `not_claimed`).
  38. **A shadow job's priority stays one below its live job's** (§7.2 as
      planned). A fresh submission's shadow therefore runs ahead of live pool
      rejudges (−10) and dataset regrades (−50), and takes worker slots.
      Advice for phase 3 (written into `doc/Judge-Worker-Pool.md`): keep
      `judge.shadow_share` low while `judge.pool_share` is above 0, or lower
      the shadow priority in a later phase. *For dae to decide.*

  Choices made in the final fix wave (after the whole-branch review):
  39. **A hard cap on a job's deadline** (§6.4): progress moves `deadline_at`
      only up to the claim time + the three stage ceilings, counted from the
      server's own `claimed` event (no new column); without that event the
      deadline stays. *Why:* every new `compiled` / `run_started` reset the
      ceiling, so a worker could hold a job forever (review C1). *Claude's
      choice, awaiting dae's approval.*
  40. **`MAX_CLAIMS` = 10** (§7.8): an unspent requeue of a job already
      claimed 10 times spends a try. *Cost:* a job handed back at every claim
      (graceful shutdowns, say) ends as a grading error at its 12th claim:
      the hand-backs of claims 10, 11 and 12 use its three tries. *Claude's
      choice, awaiting dae's approval.*
  41. **The sweep converts waiting jobs the dial no longer routes** (§6.4,
      §7.2, T15), up to 100 a run. *Why:* Retry at dial 0 and a submit racing
      the reconcile left a waiting grade job no one would claim (review C3).
      *Claude's choice, awaiting dae's approval.*
  42. **Bounds on the judge API** (§10): 2 MB body (413, before parsing);
      heartbeat 5/s, progress 200/s, complete 100/s per worker and process
      (429); (testcases × 3 + 100) events per attempt (422), counted per
      attempt so a job retried legitimately is not refused. *Claude's choice,
      awaiting dae's approval.*
  43. **Entry 37 amended:** the one-hour rule for an unclaimed shadow job
      counts from the time it was last queued, so a shadow requeued after a
      claim also ends (it waited forever before; review C6).

- **2027-01-01** — **dae approved the phase-1 choices that change the
  design**, from a review page that gave each with its reason and its cost:
  entries 14 (two counters), 39 and 40 (the hard cap on a deadline, and
  `MAX_CLAIMS` = 10), 36 (a shadow job never quarantines), 35 (a live
  grading error is not compared), 21 (a submission whose envelope cannot be
  built goes to the legacy path), 34 (the reclaim line is never red for a run
  never recorded), and 33 with 32 (pausing a paused worker; jobs of a
  quarantined dataset are not listed as unclaimable). The other entries of
  2026-12-25 were pointed to and not shown one by one; dae raised no objection.
  **Entry 38 is decided:** the shadow priority stays one below its live job
  in phase 1 (both dials are 0, so it has no effect yet), and the phase-3 plan
  lowers it below every live job (a value such as −60, under the −50 of a
  dataset regrade). *Cost:* at busy times shadows run late, and one that no
  worker took for an hour is dropped (entry 37), so fewer comparisons at peak
  load.
  The same day dae approved the Graders page from screenshots, with five
  changes (rev 2467): a worker with no heartbeat in the last 60 seconds has a
  grey *not connected* badge and only a connected one is *active*; the two
  pause reasons share one line; figures no longer wrap; a dash for an unknown
  version; and the health line for held-out datasets is amber (§7.5
  corrected).
