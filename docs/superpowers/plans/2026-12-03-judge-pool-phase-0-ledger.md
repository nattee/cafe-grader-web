# Judge pool, phase 0: ledger

Plan: `2026-12-03-judge-pool-phase-0.md`. Aggregate counts only: no submission
ids, logins or individual grades here. The replay files themselves
(`tmp/replay/*.json`) are never committed.

Baseline taken on the unchanged engine at rev 2354, on the development
machine, with `bin/rails engine:replay` (box 99). The web server must be up
on the `worker.yml` `web:` address while it runs: the engine fetches testcase
files from it.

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

The unchanged engine (rev 2357, engine code identical to 2354) re-grading its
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
| 2 languages | 2359 | 583 | 0 | 2 | 0 | 0 | 0 |
| 2 checkers | 2359 | 336 | 0 | 3 | 0 | 0 | 0 |
| 4 languages (covers 3) | 2364 | 582 | 0 | 3 | 0 | 0 | 0 |
| 4 checkers (covers 3) | 2364 | 334 | 0 | 5 | 0 | 0 | 0 |
| 5–7 languages | 2371 | 581 | 0 | 4 | 0 | 0 | 0 |
| 5–7 checkers | 2371 | 331 | 1 | 7 | 0 | 0 | 0 |
