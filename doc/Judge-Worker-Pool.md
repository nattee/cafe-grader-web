# Judge Worker Pool — operator reference

This page is for the person who runs a Cafe-Grader server. You do not need to
have read the design. It says what the judge worker pool is, what the first
phase gives you, which settings and controls exist, what each warning on the
Graders page means, and what to do about it.

Everything here describes what the code does today. The design (why it is
built this way) is `docs/superpowers/specs/2026-10-04-judge-worker-pool-design.md`.

## 1. What it is, and what phase 1 ships

Today a server grades submissions with **legacy graders**: processes that run
on the judge hosts, read the server's database directly, and work through
small jobs (compile, evaluate, score) one at a time.

The pool is a second way to grade. A **judge worker** is a separate program on
a judge host that claims and runs jobs; phase 2 builds it. By design, the
worker will have no database: it will talk to the server over HTTP, take one
whole submission at a time, grade it, and send the result back, and one worker
will be able to serve several servers. Everything this page says about what a
worker does is that design; the server side below is what the code does today.

**Phase 1 ships the server side only.** The server can now describe a
submission to a worker, hand it out, watch it, take it back, and score it. The
worker program itself does not exist yet; it is phase 2. So today:

- The setting that sends submissions to the pool (`judge.pool_share`) stays at
  **0**. At 0, no pool job is ever created and grading is exactly as before.
- You can register a worker name and get a token, and the Graders page shows
  the pool cards, but no worker will connect until phase 2.

Phase 1 is also safe to deploy before phase 2: with both settings at 0 the
legacy graders behave as they did.

## 2. Words used on this page

| Word | Meaning |
|---|---|
| **job** | one row of work in the queue. A legacy job is a small step (compile, evaluate or score). |
| **grade job** | a job that is one whole submission graded against one dataset by a judge worker. Only the pool makes them. |
| **legacy grader** | a grader process of today's design. It never takes a grade job. |
| **judge worker** (or **worker**) | the program on a judge host that claims and runs jobs; phase 2 builds it. Each has a name and a token, made on the Graders page. `agent` in file and field names (`agent.yml`, `agent_version`, `X-Judge-Agent`) means the worker program. |
| **envelope** | the full description of a grade job: the submission's source, the language settings, the dataset's limits and the list of its files and testcases (each file named by its SHA-256 hash). It is built once, when the job is created, and stored on the job. |
| **claim** | a worker taking a waiting grade job. |
| **claim count** | how many times a job was claimed (`jobs.attempts`; `attempt` on the wire). It only goes up, because it numbers the timeline events. A job can be claimed more than once. |
| **tries used** | how many of a job's 3 tries have been used up (`jobs.spent_attempts`). A job that reaches 3 ends in `error`. Section 6 says what uses one up. |
| **lease** | the right of one worker to one job for one claim. It lasts 120 seconds and is renewed by every progress report and every heartbeat. A worker that goes silent loses it. |
| **sweep** | a task that runs every minute on the server and takes back jobs whose lease ran out or whose ceiling passed. |
| **ceiling** | the latest moment a job may still be in its current stage, however often its lease was renewed. It catches a job that hangs while its worker keeps reporting. |
| **dial** | the settings that decide which submissions go to the pool (section 3). |
| **shadow** | a grade job made for a submission that the legacy graders grade for real. The pool grades it in silence; the result is only compared with the real one. |
| **quarantine** | a dataset held out of the pool because it keeps breaking jobs. Its grade jobs wait until you release it. The Graders page card that lists these datasets is titled **Held Out of the Pool**. |

## 3. Settings

Four settings on the Configuration page (admin only). The migration that adds
them creates them at 0 or empty.

| Setting | Type | Default | Meaning |
|---|---|---|---|
| `judge.pool_share` | whole number 0 to 100 | 0 | Share of submissions graded by a worker. A submission goes to the pool when its number modulo 100 is below this value, so the same submission always goes the same way. |
| `judge.pool_languages` | comma-separated language names | empty | When not empty, only submissions in these languages can go to the pool. |
| `judge.pool_problems` | comma-separated problem ids | empty | When not empty, only submissions to these problems can go to the pool. |
| `judge.shadow_share` | whole number 0 to 100 | 0 | Share of submissions that **also** get a shadow grade job. It applies only to submissions that go to the legacy graders. |

A value that is not a whole number from 0 to 100 counts as 0. A rejudge and a
dataset regrade go through the same dial as a new submission.

**Rules for changing them**

- Do not change them during a contest or on an exam day.
- Set them on the Configuration page. Saving any of the four runs the
  **reconcile step**: every waiting grade job whose submission the dial no
  longer selects is converted to a legacy job at once (the grade job ends as
  an error with the result `converted to legacy`, and the submission is
  graded by the legacy graders). A job that a worker already holds is left to
  finish; if its lease runs out instead, the sweep converts it the same way.
- A write that skips Rails callbacks (`update_all`, `update_columns`, raw SQL)
  does **not** run the reconcile step; a console `update!` does. After such a
  write, waiting jobs the new values strand are not converted at all, and
  leased ones only when their lease runs out. Use the Configuration page.
- Waiting legacy jobs are never moved to the pool.

**Shadows and the dial.** A shadow takes a worker slot, and it sits just one
priority step below its own live job, so a new submission's shadow runs ahead
of a rejudge or dataset regrade that went to the pool. Keep
`judge.shadow_share` low while `judge.pool_share` is above 0.

## 4. Deploy order and rollback

**Deploy order** (the first time, on each server):

1. Migrate the web host's database (`bin/rails db:migrate`). The web host
   goes first. Do it outside busy hours: each change to the `jobs` table waits
   for the transactions already open and holds up the queries that arrive
   behind it.
2. **Restart every process that runs this code**, on the web host and on
   every judge host:
   - the web server: `bin/rails restart` asks a Puma or Passenger server
     started from this directory to restart (or restart it the way your host
     runs it);
   - the Solid Queue worker: restart its supervisor (`bin/jobs`, or the
     service that runs it);
   - each legacy grader process: on each judge host, `bin/rails runner
     'Grader.restart'` stops that host's graders and starts the same number
     again. The per-minute `Grader.watchdog` (`config/schedule.rb`) only
     starts graders that are missing; it never restarts a running one.

   Each of these processes remembers, from when it started, whether the pool
   columns exist, and a process started before the migration keeps behaving
   as if they do not. That is harmless while the dial is 0, but a legacy
   grader that was not restarted does not see grade jobs when it decides
   which grading of a submission is the current one. Restart all of them
   before the dial ever leaves 0.
3. `bin/rails judge:backfill_digests` is optional in phase 1. It stores the
   SHA-256 of every existing dataset and testcase file (the envelope names
   files by hash); nothing needs it while the dial is 0, because building an
   envelope stores any digest that is missing. It reads every dataset and
   testcase file, so run it outside busy hours. It is safe to stop and to run
   again (it skips the files already done), and it prints how many files it
   read, how many have no file in storage and how many failed.
4. Check the Graders page: it should show the Judge Workers card and no red
   line.

A legacy judge host can run the new code before its web host has migrated:
the legacy path does not touch the new tables until they exist.

**What to watch after the deploy:**

- the log for `ActiveRecord::Deadlocked` on a submit. There should be none.
  A submit that meets a deadlock is retried once by itself and logs
  `add_judge_job: submission <id>: deadlock, retrying once`;
- `[JudgeJobEvent]` warnings in the log: a timeline row that could not be
  written (the grading itself goes on);
- the size of the `judge_job_events` table: about two rows per legacy job
  (its claim and its report), deleted with the jobs each night;
- the health line on the Graders page.

**A server with no Solid Queue worker must keep the dial at 0.** The sweep and
the shadow cleanup are recurring Solid Queue tasks, in production only. The
purge of a replaced dataset or testcase file is a delayed job
(`JudgeFilePurgeJob`, 24 hours after the replacement) that runs wherever a
Solid Queue worker runs, in any environment. Without the sweep a pool job
whose worker vanished would never be taken back. Without any Solid Queue
worker a replaced dataset or testcase file is never deleted from storage
(before phase 1 it was deleted at once), so storage grows by each replaced
file.

**Rollback of the dial.** Set `judge.pool_share` and `judge.shadow_share` to 0
on the Configuration page. Waiting grade jobs are converted to legacy jobs at
once; one that this misses (a submit that read the dial just before the
change, a Retry afterwards, a setting written outside the Configuration page)
is converted by the sweep within a minute. Jobs a worker holds finish, or are
converted when their lease expires (about two minutes after the last renewal,
plus up to one minute for the sweep). Shadow jobs already waiting are not
converted: a shadow no worker takes within one hour of being queued ends by
itself.

**Rollback of the code.** Going back to a release before phase 1 is safe with
the dial at 0, and it keeps the new schema: the old code does not read the new
columns and tables, and every new column allows NULL or has a default. Never
run `bin/rails db:rollback` on these migrations while any process runs the new
code: a process that has seen the pool columns keeps using them. If the schema
must go, stop every process first.

**Not in phase 1.** No worker program is shipped, so the dial stays at 0
until phase 2.

## 5. The Graders page

The page is refreshed by the browser every ten minutes. It shows the pool
cards only on a database that has been migrated.

### Health line

At the top. One green line, `Judge pool: nothing needs attention` (shown only
once at least one worker is registered), or one line per problem: red, except the
last one of the table, which is amber because its card further down already
lists what to do. The lines, with their exact texts:

| Line | Shows when | What to do |
|---|---|---|
| `The lease sweep last ran <time>. Is a Solid Queue worker running on this host?` | there is a grade job in the queue or a worker registered, and the sweep's last finished run is more than 5 minutes old (or never) | Start or restart the Solid Queue worker. Until it runs, no job is taken back from a silent worker. |
| `The legacy job reclaim last ran <time>.` | the legacy reclaim task has a recorded run and it is more than 30 minutes old | Same cause: check the Solid Queue worker. Never red for a run that was never recorded. |
| `<n> grade jobs are waiting and no judge worker is connected.` | grade jobs wait and no worker has sent a heartbeat in the last 60 seconds | Start a worker, or set the dial to 0 (the reconcile step moves the waiting jobs to legacy). |
| `<n> jobs need <capabilities> and no connected worker has it.` (when the jobs require no capability, the text is `<n> jobs need a worker and no connected worker has it.`; with n = 1 it is `1 job needs ...`) | grade jobs have waited over 5 minutes and no connected worker, unpaused and able to take grade jobs, reports every capability they require. It has a **Send to legacy** button. | Fix a worker so it reports the capability, or press *Send to legacy* to grade these jobs on the legacy path (only if your legacy graders can run them). Jobs of a quarantined dataset are not listed here. |
| `<name> lost its network gate.` | a connected worker's last failure was `net_gate_missing` and it does not report the `net` capability | The worker's host lost the firewall rule or self-test that lets a dataset use the network. Repair it on that host. Other jobs keep flowing. |
| `<n> datasets are held out of the pool.` | at least one dataset is quarantined | See section 7. |

### Judge Workers card

One row per worker, with its name, who created it, a badge (active, not connected, paused or
revoked), the worker's version (`agent_version`) and protocol (a dash until a heartbeat reports them), its capabilities, runners busy of
total, free disk, last heartbeat, the jobs it holds right now, and its last
failure (a drop-down with class, phase, message and the end of the worker's
log). A worker is **connected** when its last heartbeat is under 60 seconds old;
only a connected worker that is neither paused nor revoked has the green
*active* badge. A worker paused by an admin and by itself shows both reasons
on one line; hover over it for the whole text.

Controls:

| Control | What it does |
|---|---|
| **New worker** (a name, then the button) | Creates the worker and shows its token **once**. Copy it then; it cannot be shown again. Names are unique. |
| **Pause...** (asks for a reason) | The worker takes no new job; jobs it holds finish. The page says who paused it and why. This is the *manual* pause. |
| **Resume** | Clears the manual pause. It does **not** clear an automatic pause. |
| **Edit limits...** | *Max concurrency* (jobs the worker may hold at once), *max runners per job*, *allowed kinds* (comma list; blank means all; the only kind today is `grade`). A blank limit means the worker decides. |
| **Rotate token** | Issues a new token and shows it once. The old token keeps working for 10 more minutes, so the worker can be reconfigured without a gap. |
| **Revoke** | The token stops working at once (the worker's next request gets 401). |

An **automatic pause** is set by the worker itself (by design) when its host is broken
(for example `missing_compiler` or `disk_full`). It shows as "Paused itself"
with the reason (the worker reports it in its heartbeat) and clears when the worker reports it is well again. The page
shows the manual and the automatic pause separately, so "paused" always says
who paused it.

Every action above is written to the audit log (`/audit_logs`): `create_worker`,
`rotate_token`, `revoke_token`, and the audited fields of the worker.

### Held Out of the Pool card

Shown only while a dataset is quarantined. See section 7.

### Shadow Grading card

Shown when there was a shadow grading in the last 7 days. See section 8.

### Errored jobs

The list of errored jobs, with **Retry** and **Retry All**, applies to grade
jobs too (section 6). **Clear All** also deletes their timelines; a job that
someone retried while Clear All ran stays, with its timeline.

### The job page and its timeline

Every `job #<id>` link opens the job page. It shows:

- the job's kind, state and result, and its submission;
- the claim count and tries used, as `Claimed N times; M of 3 tries used` (section 6);
- whether this is the submission's current grading or one a newer grading has
  replaced;
- the dataset (with a *quarantined* badge when it is) and the worker;
- the **timeline**: every event in order, with its time, the claim count (column
  *Claim*), the worker and the type. A testcase event shows its
  result with CPU time against wall time, memory and score. A failure shows its
  class and phase, the message, the exception, the isolate status, and the
  end of the worker's log. A job with more than 1,000 events shows the first
  200 and the last 800 and says how many are not shown;
- a download of the **envelope**. It holds the submission's source code, so
  treat the file as private.

Timelines are deleted with their job: finished jobs after a day, errored jobs
after 30 days. The same nightly cleanup deletes timeline rows older than two
days whose job is gone some other way (for example deleted by a host still on
older code during a deploy).

## 6. Failure classes and what they stop

By design a worker that cannot grade a job sends a **failure report** (the server accepts it today) with one of eleven
classes. The class decides what the server stops. Each class belongs to a
**fault domain**:

| Class | Domain | What happens |
|---|---|---|
| `agent_exception`, `isolate_failed`, `timeout` | **job**: this submission against this dataset fails | The job goes back to waiting, tries used goes up by one, and this worker is kept off the job for 60 seconds (another worker gets it first; with only one worker, that worker gets the job again after the 60 seconds). When tries used reaches 3 the job ends in `error` and the student sees a grading error. Three job faults of one class from three different jobs of one dataset within 10 minutes quarantine the dataset. `timeout` is also what the sweep records when a job passes its ceiling. |
| `initializer_failed`, `hash_mismatch`, `bad_envelope` | **dataset**: every job of this dataset would fail | The dataset is quarantined. The job goes back to waiting; tries used does not change. |
| `file_gone` | **dataset** | The server no longer holds a file the job names. The first time, the job ends and a new job is made from the files held now (tries used does not change, nothing is quarantined). If that new job reports `file_gone` too, the dataset is quarantined. A shadow job that reports `file_gone` just ends: its shadow result is marked failed and no new job is made. |
| `missing_compiler`, `disk_full` | **worker**: this host is broken | The job goes back to waiting, tries used does not change, and the worker's last failure is recorded. By design the worker then pauses itself (automatic pause). |
| `net_gate_missing` | **capability**: the host lost one thing it could do | The job goes back to waiting, tries used does not change, and the worker's last failure is recorded (this turns the network-gate health line red while the worker does not report `net`). By design the worker stops reporting `net`. |
| `fetch_failed` | **server or network** | The job goes back to waiting; tries used does not change. By design the worker normally backs off instead of reporting it. |

A shadow job never quarantines a dataset and its faults are not counted
toward the three-fault rule. A shadow job that hits a dataset fault ends
with its shadow result marked failed.

**The two counters.** Each grade job has two numbers, and these are their
only two names:

- **claim count** (`attempts` in the database, `attempt` on the wire): how many
  times the job has been claimed. It only goes up. It numbers the timeline
  events, so it must never repeat.
- **tries used** (`spent_attempts`): how many of the 3 tries the job has used
  up. A job fault, a lease that ran out and a passed ceiling each add one. A
  release (a worker handing the job back), a worker fault, a capability
  fault, a fetch failure, a dataset quarantine and a first `file_gone` add
  nothing. A lease that ran out is the exception to the exception: if the dial
  no longer routes the submission to the pool, the job adds nothing and goes to
  the legacy graders. A shadow job's lease that ran out always adds one.
  Once the claim count has reached 10, each of these that would add nothing
  adds one all the same, so a worker that keeps taking a job and handing it
  back ends it: the hand-backs of its 10th, 11th and 12th claims use its three
  tries, and the job ends in `error`.

The job page shows both: `Claimed 4 times; 2 of 3 tries used`. **Retry** (on
an errored job that is its submission's current grading and whose submission is
not settled) sets tries used back to 0, clears the worker exclusions, deletes
the results the failed attempt left, and leaves the claim count as it is. With
the dial at 0 the retried job then goes to the legacy graders within a minute
(the sweep).

**Ceiling.** The ceiling is set per stage:

| Stage | Starts | Ceiling |
|---|---|---|
| fetch, initializer, compile | at the claim | 60 s + 1 s per MB of files, + 120 s when the dataset has an initializer, + the compile wall limit + 10 s, + 60 s |
| waiting for a runner | after `compiled` | 600 s |
| running | after `run_started` | for each testcase: its wall limit + 5 s (+ 30 s when the dataset has its own checker); then + 60 s for the stage |

The server uses the default checker (30 s) and initializer (120 s) timeouts
here, because it cannot see a worker's own settings.

Each stage's ceiling starts when the stage starts, but no event moves a job's
deadline past its **hard cap**: the time of the claim plus all three ceilings
above. A worker that keeps sending `compiled` or `run_started` cannot hold a
job longer than that.

## 7. Quarantine

A **quarantined** dataset is held out of the pool: workers are not given its
grade jobs. The jobs stay waiting and tries used does not change. Nothing else
stops: other datasets, other workers and the legacy graders are unaffected.

A dataset is quarantined by a dataset-domain failure report, or by the
three-fault rule in section 6. The **Held Out of the Pool** card lists each
one with its reason, how long it has been held, how many grade jobs wait on
it, a link to the dataset, and its last three failure reports (collapsed).

To release one: fix the dataset (for example the initializer or the missing
file), then press **Release** on the card. Its waiting jobs become claimable
again at once. Quarantine and release are both written to the audit log
(`judge_quarantine`, `judge_quarantine_release`).

A quarantined dataset's waiting jobs are converted to legacy jobs like any
other waiting grade job when the dial no longer selects their submissions (for
example at `judge.pool_share` 0). The health line's *Send to legacy* does not
list them.

## 8. Shadow grading

With `judge.shadow_share` above 0, that share of the submissions the legacy
graders grade also gets a shadow grade job. The pool grades it, and the result
is kept in its own table (`shadow_gradings`), apart from the submission. A
shadow never changes the submission, its evaluations or its jobs, and a
failure in a shadow never fails or delays the real grading. A rejudge replaces
the old shadow.

The result is compared with the real one when both are final. The
**comparison** is one of:

| Comparison | Meaning |
|---|---|
| `same` | identical grading string and points |
| `benign` | differs only where a testcase went from time limit exceeded to pass, or from crash to pass (machine speed or memory) |
| `timing` | differs only where either side is a time-limit verdict, and not benign |
| `mismatch` | a real difference in a testcase result, score or points |
| `structural` | one side is a compile error and the other not, the testcase sets differ, or the real result stayed a grading error for a day |

A real grading error is not compared: the shadow stays unlabelled until the
real grading ends well, and is marked `structural` after one day.

A shadow's **state** is `pending`, `graded`, `failed` (it could not be graded:
tries used reaching 3, a dataset fault, or no worker took it for an hour) or
`superseded` (a rejudge replaced the real grading before they were compared).
Rows are kept for 90 days.

The **Shadow Grading card** counts both for the last 7 days and lists up to 50
of the newest `mismatch` and `structural` ones. Each links to the submission
and to the **shadow result page**: the real and the shadow result side by side
(state, points, grading text, comparison), then one row per testcase with
result, score, time and memory on both sides, differences highlighted, and a
link to the shadow job's timeline. The page carries numbers and fixed words
only, no names.

## 9. The protocol, in short

Workers talk to `/judge/v1/` on the server, JSON in and out (by design: no worker exists yet). Every request
carries `Authorization: Bearer <token>`, `X-Judge-Protocol: 1` and
`X-Judge-Agent: <version>`. A request with an unknown or revoked token gets
401; a protocol version outside the server's range gets 426.

| Request | Purpose |
|---|---|
| `POST /judge/v1/heartbeat` | Stay alive (by design every 5 seconds): reports capabilities, runners, disk and the jobs held; renews the lease of each `{job_id, lease}` pair that is current. It registers nothing: worker rows are made only on the Graders page, and an unknown token gets 401. The reply is the server's policy for that worker (paused, limits, kinds, poll interval) and the list of jobs the worker has `lost`. |
| `POST /judge/v1/claim` | Take up to `max` (at most 16) waiting grade jobs the worker can run. At most 20 claims a second per worker, per web process (429 beyond). |
| `GET /judge/v1/files/<sha256>` | Fetch one file by hash. 410 when the server no longer holds it. |
| `POST /judge/v1/jobs/<id>/progress` | Events for a leased job (`compiled`, `run_started`, `testcase`, `note`, `claimed`). Each `(attempt, seq)` pair (`attempt` is the claim count) is stored once, so a repeat is harmless. Extends the lease. |
| `POST /judge/v1/jobs/<id>/complete` | The result (`done`, `compilation_error`) or a failure report (`infrastructure_error`). Safe to send again. The server computes the score; the worker never sends points. |
| `POST /judge/v1/jobs/<id>/release` | Give a job back unprocessed. Tries used does not change. |

A request about a job the worker no longer holds (lease expired, another
worker, ceiling passed, the submission was rejudged) gets **409** and changes
nothing; a worker must stop working on that job.

**Bounds.** A request body over 2 MB gets **413** before the server reads it.
Per worker and per web process, at most 5 heartbeats, 200 progress requests
and 100 completes a second (and 20 claims) are answered; beyond that **429**.
One claim of a job stores at most (testcases × 3 + 100) progress events; a
progress request that would go past that is refused whole with **422**. A
correct worker stays far below all of these. A progress, complete or release
that meets a database deadlock or lock timeout gets **503** with
`Retry-After: 1` and has written nothing; the worker sends it again.

The full contract, with every field, is the Swagger document **Judge API v1**
at `/api-docs` on the server (generated from the specs in
`spec/requests/judge/v1/`).

Fixed numbers: lease 120 s; heartbeat every 5 s (by design; a worker is connected when its last heartbeat is under 60 s old); claim poll interval 200 ms
when idle; a file kept 24 hours after it is detached from a dataset or
testcase (so a waiting job can still fetch it); sweep every minute; shadow
rows kept 90 days.

## 10. `worker.yml` today and `agent.yml` later

Today `config/worker.yml` is read by `CafeJudge::HostConfig`. In phase 2 the
worker will read `agent.yml` instead. This table maps today's `worker.yml`
key to the `agent.yml` key (design section 9.7). The `agent.yml` keys sit under
its `worker:` section (the design's sample has a `worker:` section for the
host's own settings and a separate `servers:` list). Keys with the same name
are marked "same".

| Setting | `worker.yml` key today | `agent.yml` key |
|---|---|---|
| compiler program per language | `compiler:` | `compilers:` |
| path of the isolate program | `isolate_path` | `isolate` |
| directory the judge works in | `directory.judge_path` | `judge_dir` |
| checker time limit (default 30) | `limits.checker_timeout` | `checker_timeout_s` |
| initializer time limit (default 120) | `limits.initializer_timeout` | `initializer_timeout_s` |
| memory of the sandbox for uploaded checkers and initializers, MB (default 2048) | `limits.checker_memory_mb` | `checker_memory_mb` |
| extra isolate options per language | `isolate_options` | same |
| extra compiler options per language | `compiler_options` | same |
| process limit of the run box per language | `process_limits` | same |
| process limit of the compile box per language | `compile_process_limits` | same |
| network gate: addresses a sandbox may reach | `sandbox_network` | same |
| let sandboxes reach the host's PostgreSQL | `sandbox_network.postgres` | same |
| run uploaded checkers and initializers outside the sandbox | `checker_sandbox: false` | none: by design the worker always uses the sandbox |

`isolate_options` and `compiler_options` are written by `engine:detect WRITE=1`,
not by hand. The grader's own `worker_id` and the shared passcode of
`worker.yml` have no `agent.yml` counterpart: the worker is named by
`worker.name` and authenticates with its token. A top-level `postgres:`
connection block appears in the design's sample `agent.yml` but nothing
reads one from `worker.yml` today.

## 11. Before phase 2: the initializer census

Phase 2 will turn a non-zero exit of a dataset's initializer into the failure
class `initializer_failed` on the pool path, but only if the exits seen today
are explained. The legacy path does not judge that exit status. To count
them, run this read-only command on each judge host, in the Rails directory:

    grep -h 'init finished' log/judge.log* | wc -l
    grep -h 'init finished' log/judge.log* | grep -c 'exit status not judged'

The first number is the initializer runs in the logs kept; the second is how
many of them exited non-zero.
