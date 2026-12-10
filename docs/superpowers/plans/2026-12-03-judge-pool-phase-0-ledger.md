# Judge pool, phase 0: ledger

Plan: `2026-12-03-judge-pool-phase-0.md`. Aggregate counts only: no submission
ids, logins or individual grades here. The replay files themselves
(`tmp/replay/*.json`) are never committed.

Baseline taken on the unchanged engine at rev 2354, on the development
machine, with `bin/rails engine:replay` (box 99). The web server must be up
on the `worker.yml` `web:` address while it runs: the engine fetches testcase
files from it.

**Revision numbers (2026-12-05):** the phase was built on top of rev 2354,
moved onto release 4.9.0, moved again onto the Rails 8.1 master (rev
2381), and moved a third time onto release 4.10.0 (rev 2383) when it was
brought into the main repository. Every phase-0 revision number in this
file is the number the commit has now, not the one it had when the run it
names was made: the first
phase-0 commit is 2385, the last of the build 2412, and this note's own
commit 2414. Nine commits of the build (the sandboxed checker of Task 8,
the Task 9 hardening and its fix rounds) were folded into one, rev 2405,
on the second move; a row or sentence below that names 2405 for an
intermediate run of Task 9 means the state of the build at that step, and
only the last such run is the state rev 2405 holds. Release 4.9.0 already
carries the compile and run hardening of Task 9 (its rev 2362).

The third move put nothing new under the phase's files: release 4.10.0
(revs 2382 and 2383) changed `CHANGELOG.md`, `APP_VERSION` and `.hgtags`
only, so every other file is identical to the one replayed, and the replay
was not run again. The phase's changelog entries now sit under
`[Unreleased]`.

## Coverage of the baseline

Per language (`baseline-langs.json`):

| language | problems with files here / all | problems giving submissions | submissions |
|---|---|---|---|
| cpp | 96 / 447 | 96 | 100 |
| python | 70 / 287 | 70 | 100 |
| c | 91 / 418 | 78 | 100 |
| java | 43 / 186 | 42 | 100 |
| haskell | 29 / 98 | 29 | 100 |
| ruby | 35 / 113 | 34 | 100 |

Not covered here: `pas`, `php` (the compilers work, but no problem with local
files has a submission in them), `digital`, `postgres` as a language,
`archive`, `text` (not installed or not gradable on this machine). Their
compile and run paths are covered by `engine:langcheck` where a toolchain
exists and by unit tests otherwise; Task 12 lists what stays unproven.

Per evaluation type (`baseline-checkers.json`):

| evaluation type | problems with files here / all | problems giving submissions | submissions |
|---|---|---|---|
| custom_cafe | 22 / 22 | 22 | 208 |
| custom_testlib | 5 / 5 | 5 | 50 |
| custom_testlib_raw | 6 / 6 | 6 | 60 |
| cms_comparator | 0 / 0 | 0 | 0 |
| postgres | 2 / 2 | 2 | 20 |
| relative | 11 / 11 | 5 | 32 |

`cms_comparator` has no problem in the data. Up to 10 submissions per problem
(`PER_PROBLEM=10`), so every uploaded checker in the data is run.

Records that end in an engine error in the baseline (the same error on every
run, so they still pin behaviour): 11 of 600 in the language file and 15 of
370 in the checker file. Two causes, both in the local data copy and not in
the engine: a dataset whose attached file has no stored blob here
(`get_attachment` with a nil id; six datasets, one of them a `custom_testlib`
dataset that loses all 10 of its submissions), and five `custom_testlib_raw`
Python submissions whose compiled file gives 404 on download.

## Noise floor

The unchanged engine (rev 2387, engine code identical to 2354) re-grading its
own baseline on the same machine:

| file | records | exact | benign | timing | mismatch | structural | new errors |
|---|---|---|---|---|---|---|---|
| languages | 600 | 585 | 0 | 3 | 1 | 0 | 0 |
| checkers | 370 | 339 | 0 | 15 | 1 | 0 | 0 |

The two mismatches are submissions that do not give the same answer twice by
themselves: one calls a random-number function, the other is a C++ program
whose verdicts move between correct, wrong and crash from run to run with no
time limit involved (the pattern of reading memory it never set). Neither
says anything about the engine.

The timing changes sit on a few problems whose testcases run close to the
time limit; in the checker file they reach the allowance (15 of 15), so a
later replay could fail the gate by chance.

Ruling (2026-12-03): the working baseline keeps only the records that came
out identical in this second run: 596 language records and 354 checker
records (4 and 16 dropped). The full files are kept beside them as
`baseline-*-full.json`. The gate stays: no mismatch, no structural change, no
new error, and timing within max(5, 4 % of records). Cost: testcases within a
hair of the time limit are no longer watched by replay; the limits handed to
isolate are pinned by unit tests instead (Tasks 4 and 7).

## Replay after each task

`timing` counts a submission with a testcase whose result changed where one side is a time-limit verdict (and the change is not time limit to correct); the unchanged engine does this by itself on testcases near the limit, see the noise floor.

| task | rev | exact | benign | timing | mismatch | structural | errored |
|---|---|---|---|---|---|---|---|
| 2 languages | 2389 | 583 | 0 | 2 | 0 | 0 | 0 |
| 2 checkers | 2389 | 336 | 0 | 3 | 0 | 0 | 0 |
| 4 languages (covers 3) | 2394 | 582 | 0 | 3 | 0 | 0 | 0 |
| 4 checkers (covers 3) | 2394 | 334 | 0 | 5 | 0 | 0 | 0 |
| 5–7 languages | 2401 | 581 | 0 | 4 | 0 | 0 | 0 |
| 5–7 checkers | 2401 | 331 | 1 | 7 | 0 | 0 | 0 |

## Checker census (Task 8)

Local copy of the main production database, 2026-12-03. Counts are datasets.

Uploaded checkers (35 with a file here, 2 whose file is not in the local
storage copy, 1 dataset with the type set and no checker attached):

| evaluation type | compiled, dynamic | compiled, static | `#!/usr/bin/env python3` | `#!/usr/bin/env ruby` |
|---|---|---|---|---|
| custom_cafe | 7 | 0 | 12 | 4 |
| custom_testlib | 0 | 3 | 1 | 0 |
| custom_testlib_raw | 0 | 6 | 0 | 0 |
| cms_comparator | 0 | 0 | 0 | 0 |

Sizes: median 2 KB, largest 2.4 MB (a static binary).

Initializers: 57 datasets, each with one Ruby script (`.rb`, named in
`initializer_filename`) and one `.yml` beside it. Only 2 of the 57 have their
files in the local storage copy; both start with `#!/usr/bin/env ruby`.

What a checker or initializer box must see:

- **python3** through `env`: `/usr/bin/python3` is under isolate's default
  mounts. A checker that imports a package from a virtualenv would need that
  directory mounted too; none of the 13 Python checkers was read for imports
  here, so Task 9's replay of every checker dataset is the proof.
- **ruby** through `env`: on the development machine Ruby is rvm under
  `/usr/share/rvm`, which is inside the default `/usr` mount, but its `bin`
  directory is not on a box's default `PATH`. Where the judge hosts keep
  their Ruby was not measured here; an rvm in a home directory would not be
  visible in a box at all. Either way the box needs the Ruby `bin` directory
  on `PATH`, and a mount under `isolate_options: checker:` and
  `isolate_options: initializer:` when it lies outside the default mounts.
  Task 9 makes `engine:detect` propose this and `engine:langcheck` report a
  missing interpreter.
- **dynamic binaries** (7): need the shared libraries they were linked
  against; `/lib` and `/usr/lib` are default mounts.

Other servers: not measured in this task. The local numbers come from the
largest server. For dae to run on each other web server before its judge
hosts turn the checker sandbox on (read-only):

    bin/rails runner 'p Dataset.where(evaluation_type: %w[custom_cafe custom_testlib custom_testlib_raw cms_comparator]).group(:evaluation_type).count; p Dataset.where.not(initializer_filename: [nil, ""]).count'

and then `bin/rails engine:langcheck` on its judge hosts, which after Task 9
names any interpreter a checker there needs and the box cannot see.
| 7 fixes languages | 2403 | 579 | 0 | 6 | 0 | 0 | 0 |
| 7 fixes checkers | 2403 | 334 | 0 | 5 | 0 | 0 | 0 |
| 9 checkers (in the box) | 2405 | 333 | 0 | 6 | 0 | 0 | 0 |
| 9 fixes checkers | 2405 | 336 | 0 | 3 | 0 | 0 | 0 |
| 9 fixes languages | 2405 | 581 | 0 | 3 | 1 | 0 | 0 |

The one mismatch at 2405 is a Java submission on which one testcase went from
wrong to crash and one from wrong to time limit, with no change in points,
while other sandbox trials were loading the machine. Regraded alone three
times on the same code it gave the baseline result each time, so it is
counted as load, not as a change in the engine.
| 9–10 checkers | 2407 | 333 | 0 | 6 | 0 | 0 | 0 |
| 9–10 languages | 2407 | 584 | 0 | 1 | 0 | 0 | 0 |

The run at 2407 was made with nothing else using the sandbox; the Java
mismatch of 2405 did not come back.

| task | rev | exact | benign | timing | mismatch | structural | errored |
|---|---|---|---|---|---|---|---|
| final (11 + fix round) checkers | 2411 | 337 | 0 | 2 | 0 | 0 | 0 |
| final (11 + fix round) languages | 2411 | 580 | 0 | 5 | 0 | 0 | 0 |

Rev 2410 (Task 11) was not replayed by itself: its run was stopped when the
fix round landed, and the run at 2411 covers both. At 2411 `engine:detect`
printed the same proposal as at 2410, `engine:langcheck` passed 13 of 13
rows, `engine:namecheck` found no refused name in the local data, and
`bin/rails check` passed (2,105 tests, 154 API examples, swagger fresh).

## Replay after the move onto Ruby 3.4.13 and Rails 8.1 (2026-12-05)

The whole phase on top of master rev 2381 (Ruby 3.4.13, Rails 8.1.4.1), at
rev 2413; rev 2405 was folded afterwards and the files of the folded
history are identical to the ones replayed (empty diff).

| run | rev | exact | benign | timing | mismatch | structural | errored |
|---|---|---|---|---|---|---|---|
| languages | 2413 | 582 | 0 | 3 | 0 | 0 | 0 |
| checkers | 2413 | 336 | 0 | 1 | 2 | 0 | 0 |

The two mismatches are two submissions of evaluation type `postgres`, one
after the other, on the same testcase: the SQL client ended with exit
status 1 where the baseline has a partial score. Each was then re-graded
by itself with `engine:smoke` (three runs in all) and gave the baseline
result every time. The type shares one database across runs and already
gives no signal in replay (see "Not run on this machine"), so this is
recorded as not reproduced, not as explained. Five checker submissions
whose baseline run could not download its executable now grade.

The replay made when the phase was moved onto 4.9.0 was stopped before it
finished; this run is the only complete one after the final review.
`engine:langcheck` passed 13 of 13 rows and `bin/rails check` passed
(2,122 tests, 154 API examples, swagger fresh).

## Not run on this machine

- **Network run path (Task 7) and the gate cases of the PostgreSQL pre-check
  (Task 10):** the firewall rule of the sandbox network gate is not installed
  here. On a host that has it: `bin/rails engine:netgate CHECK=1`, then grade
  one submission of a network dataset with `bin/rails engine:smoke SUB=<id>
  BOX=<free box>` and check in `log/judge.log` that the run lines carry
  `--share-net` and the compile line does not.
- **Table loading by an initializer in the box (Task 10):** the local
  PostgreSQL server rejects the datasets' credentials, on the host as in the
  box. On a judge host: `bin/rails engine:reset_datasets TYPE=postgres
  CONFIRM=1`, grade one PostgreSQL submission with `engine:smoke`, and compare
  with its stored grade.
- **Languages** `digital`, `postgres`, `archive`, `text`, and `pas` / `php`
  submissions: no toolchain or no submissions here (see coverage above);
  covered by unit and pin tests only.
- **`cms_comparator`:** no dataset of this type exists in the data.
- **`rust` and `go`:** no submissions in the data; proven only by the
  `engine:langcheck` row (compile and run of a fixed program).
- **Evaluation type `postgres`:** its replay records fail the same way before
  and after (see table loading above), so the replay gives no signal for it.
- **An uploaded checker or initializer that needs a gem, a Python package or
  an environment variable the box does not have:** the census read the
  checkers of this data set only. On each server, run `engine:langcheck`
  (rows `checker:ruby`, `checker:python`, `initializer:ruby`) and read the
  initializers and any checker the census did not cover before the first
  graded exam. `checker_sandbox: false` in `worker.yml` is the way back.

## Open points for later phases

These are known and deliberately not settled in phase 0. The phase that
needs each one is named.

- **The library trusts the envelope it is given** (before a remote agent
  exists, phase 1.8 / 2): the name rule lives in the app's `EnvelopeBuilder`,
  not in the library; `Envelope.validate!` is not called on the library's
  entry points; isolate options travel as one string. Before an envelope
  arrives over the wire, the library must check names and limits itself and
  take options as a list.
- **Initializer exit status is not judged** (phase 1, with the failure
  classes): a failing initializer is logged and grading goes on, as before
  phase 0. Only "could not be started" (exit 126 / 127) is a grader error.
- **No whole-job driver** (phase 2): the library has `Compiler` and
  `Evaluator`; the sequence compile → every testcase → score for one
  submission is still the job chain's.
- **Built-in comparisons run outside the box** (`default`, `exact`,
  `relative`, …): they are the worker's own code reading the output file, with
  a size cap and a regular-file check. Moving them into the box is optional;
  decide in phase 2.
- **The checker's fallback to the host** (`checker_sandbox: false`) must not
  exist in the agent (phase 2): a pool worker serves several servers.
- **Directory layout is assumed, not passed** (phase 2): `Workspace` and
  `BoxPaths` know the old worker's `isolate_submission/<id>/…` tree. The
  agent's cache by content hash needs its own layout object.
- **Output directory per box or per grading** (before two workers can grade
  one submission, phase 2): see `doc/backlog.md`, "Judge sandboxes —
  follow-ups".
- **Per-language process limits** (independent of the pool; `doc/backlog.md`,
  marked "before the next exam"): done in rev 2415.
- **Mapping to `agent.yml`, `input_redirect` in the envelope, and the failure
  classes of spec §6.2** (phase 1): `HostConfig` reads `worker.yml` keys
  today; the envelope has no field for a language's input redirection.

