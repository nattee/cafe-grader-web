# Dataset scoring & evaluation — reference

Verified semantics for `Dataset#score_type` and `Dataset#evaluation_type`,
pulled from the engine code. Update this file when the engine changes;
the help card (`app/views/problems/_edit_help.html.haml`) and the
dropdown labels in `app/views/datasets/_settings.html.haml` both lift
their text from here.

Sources: `app/engine/scorer.rb`, `app/models/score_math.rb`, `lib/cafe_judge/checker.rb`,
`lib/checker/relative.rb`, `lib/checker/postgres_checker.rb`.

## Score Type — how testcase scores aggregate into the final grade

| Key | Formula | Use when |
|---|---|---|
| `sum` | `Σ (testcase_score × weight) / Σ weights × 100` | Default. Weighted sum of testcase scores, normalized to 100. |
| `group_min` | Per group, take the *minimum* score in that group × the group's weight (the *minimum* weight found in the group — by convention all testcases in a group share one weight); then `Σ / total weight × 100`. | **IOI/ICPC subtask style.** A group only earns points if *every* testcase in it passes — one failure drags the whole group to its minimum. The importer warns when a package declares mixed weights inside a group. |
| `raw_sum` | `Σ testcase_score`. No weighting, no normalization. | When a custom checker emits per-testcase point values you want summed literally. **Pair with `custom_testlib_raw` evaluation_type.** |

Source: `app/models/score_math.rb` (`sum_of_all_testcases`, `group_min`, `raw_sum`).

## Testcase config — the weight & group tool

The **Testcase config** box on the dataset's Testcases tab (`weight_param` →
`DatasetsController#set_weight` → `Dataset#set_by_array` / `set_by_hash`)
assigns per-testcase `weight` (and, in CMS mode, `group`) in bulk. Input is
**JSON**, in one of these forms:

| Input | Effect |
|---|---|
| `[10, 20, 30]` | Flat: weight 10 → 1st testcase, 20 → 2nd, 30 → 3rd (positional, in display order). No grouping. |
| `[[10, 2], [20, 3]]` | **CMS mode** (triggered when the *first* element is an array). `[weight, count]`: group 1 = the next **2** testcases at weight 10; group 2 = the next **3** at weight 20. Writes both `weight` **and** an incrementing `group`. |
| `[[40, "1-.*"], [60, "2-.*"]]` | **CMS mode with a codename regexp.** `[weight, "regex"]`: group 1 = every testcase whose `code_name` matches `1-.*`, group 2 = those matching `2-.*`. The regexp is **anchored at the start** (like CMS's `re.match`), so `1-.*` matches `1-1`/`1-2` but **not** `10-1`. You can mix `[w, count]` and `[w, "regex"]` entries in one array, but don't overlap them. |
| `{"weight":[…], "group":[…], "group_name":[…]}` | Hash form: set each field independently by run-length array (`[value, count]` pairs allowed). **No** auto-grouping; counts only, no regexp. |

> ### ⚠ This looks like CMS but is **not** the same
> The `[[value, count]]` shape is deliberately CMS-compatible — you can paste a
> CMS `GroupMin` `score_type_parameters` list and it will often work — but the
> semantics diverge:
>
> - **The first number is a *weight*, not points.** cafe **normalizes**:
>   `Σ(min_score · weight) / Σ weight × 100`. CMS's number is *absolute
>   points*. They match only when the CMS values already sum to 100; otherwise
>   cafe rescales (e.g. CMS `[[30,5],[30,8]]` for a 60-point task stays 60 in
>   CMS but becomes 100 here).
> - **`T` (the second field) is a count *or* a codename regexp** — same as CMS.
>   The regexp matches `code_name`, start-anchored, mirroring CMS `re.match`.
> - **cafe stores the value per testcase**, CMS stores it once per subtask.
>   That's why cafe can drift into "mixed weights inside a group" (the editor
>   and importer both warn — see `group_min` above); CMS can't by construction.
>
> There is **no CMS package import/export** today (Italian/TPS ⇄ cafe is
> designed in `doc/problem-import-export-design-2026-07-14.md` Package 2 but not
> built). What is CMS-compatible at *runtime* is the checker protocol
> (`custom_testlib` / `custom_testlib_raw` below).

Source: `Dataset#set_by_array` / `set_by_hash`, `DatasetsController#set_weight`.

## Evaluation Type — how submission output is judged against the expected answer

| Key | Behavior | Notes |
|---|---|---|
| `default` | `diff -b -B -Z` | Ignores whitespace differences within lines, blank lines, and trailing whitespace. The right default for most problems. |
| `exact` | `diff -q` | Byte-for-byte after the standard `diff` line algorithm. No whitespace tolerance. |
| `relative` | `lib/checker/relative.rb` | Tokenizes on whitespace. Numeric tokens are compared with `EPSILON = 1e-6`; non-numeric tokens must match exactly. Use for floating-point output. |
| `postgres` | `lib/checker/postgres_checker.rb` | Strips `CREATE VIEW` / `DROP VIEW` lines, then compares as CMS-style with score on stdout. Used by the DB course. |
| `custom_cafe` | Runs the dataset's `checker` file. | Receives args: `<language> <testcase_num> <input> <output> <answer> 10`. Output is two lines: line 1 = `CORRECT` / `INCORRECT` / `COMMENT: <text>`; line 2 = score (integer or decimal). **The score is divided by 10** (`lib/cafe_judge/checker.rb`, `process_result_cafe`: `arr[1].to_d / 10`) — so a checker outputting `100` yields a score of `10`. Non-obvious legacy quirk. |
| `custom_testlib` | Runs the dataset's `checker` file as `checker <input> <user_output> <correct_answer>`. | CMS / Codeforces convention: exit 0, score on stdout, comment on stderr. The CMS framework's `translate:success` and `translate:wrong` markers on stderr are stripped automatically (`lib/cafe_judge/checker.rb`, `process_result_cms`). **Argv order note:** this is the testlib/Codeforces convention (2nd arg = the submission's output, 3rd = the correct answer). It does **not** match what CMS itself invokes; see `cms_comparator` below. Named `custom_cms` until rev 2047 (likewise `custom_cms_raw` → `custom_testlib_raw`): the old names are still accepted on assignment via `Dataset::LEGACY_EVALUATION_TYPES`, so older export packages and API clients keep working, and reads return the new names. Verified on production 2026-08-29: all ten live problems on this order (four `custom_testlib`, six `custom_testlib_raw`) were written to it and grade correctly — `doc/decisions.md` 2026-08-29. |
| `custom_testlib_raw` | Runs the dataset's `checker` file. | Stdout is a raw decimal score. **Designed to pair with `raw_sum` score_type** so the per-testcase numbers add up directly without renormalization. Same legacy `(input, user, correct)` argv order as `custom_testlib`. |
| `cms_comparator` | Runs the dataset's `checker` file as `checker <input> <correct_answer> <user_output>` — CMS's own argv order. | Same result protocol as `custom_testlib`: exit 0, score on stdout, comment on stderr (`process_result_cms`). Exists **specifically** because CMS invokes its comparator as `["./checker", input, correct_output, user_output]` (CMS 1.4.dev3, `cms/grading/steps/trusted.py:237-240`) — arguments 2 and 3 are swapped relative to `custom_testlib`. A checker binary imported unmodified from a CMS task package expects THIS order; feeding it `custom_testlib`'s order silently hands it the wrong file in the "correct answer" slot (e.g. an empty file, for checker-only tasks with zero-byte reference outputs) and every submission scores wrong. `Converters::CmsDumpConverter` maps CMS's `comparator` evaluation mode to `cms_comparator`, never to `custom_testlib`. |

There is also a `'no_check'` branch in `lib/cafe_judge/checker.rb` (`check_command` returns
`[]`, `process_result` returns a partial score of 0). It is **not in the
enum** (`Dataset#evaluation_type` values: 0=default, 1=exact, 2=relative,
3=custom_cafe, 4=custom_testlib, 5=postgres, 6=custom_testlib_raw, 7=cms_comparator),
so it's unreachable from the UI today. If you want a "skip judging" mode for
data-collection problems, surface it via the enum first.

## Compatibility cross-rules (not enforced; documented here)

- `raw_sum` + `custom_testlib_raw` is the intended pairing. Other combinations
  with `raw_sum` will produce strange totals because the score for
  non-custom evaluators is just 0 or 100 per testcase.
- `custom_*` evaluators, plus `cms_comparator`, all require a `checker` file
  attached to the dataset (`lib/cafe_judge/checker.rb` `check_for_required_file`
  checks this at run time and raises `CafeJudge::Error`, a `GraderError` on the
  legacy grader, if missing).
- `custom_cafe`'s `/10` normalization means it natively lives on a 0-10
  scale. Convert your checker's intended scale accordingly.
- A dataset's time limit is **CPU time** (seconds the program spent computing,
  all threads added up), not elapsed time. A separate, looser wall-clock limit
  of 2 × limit + 1 s stops a program that waits instead of computing. The
  rule, worked examples and what a timed-out testcase shows are in
  `doc/Execution-Time-Limits.md`.
- An uploaded checker (`custom_cafe`, `custom_testlib`, `custom_testlib_raw`,
  `cms_comparator`) runs inside the isolate sandbox, in the job's own box
  after the program's run (`CafeJudge::Checker#check_in_box`). It sees this
  testcase's input and answer (`/cj/tc/input/input.txt`, `/cj/tc/answer.txt`),
  the program's output (`/cj/out/stdout.txt`) and its own directory
  (`/cj/checker/`), all read-only, and may write only to its working
  directory, `/tmp` and `/dev/shm`, which belong to its box and go with it;
  it does not see other testcases, the dataset's data files, `/etc` (but
  `/etc/alternatives`) or the network. The argv order of each type is as
  described above, with those paths. Its stdout and stderr come back
  through isolate, the first 256 KB of each. It gets at most 64 processes,
  30 s of CPU time and of wall clock and 2,048 MB of memory
  (`limits: checker_timeout` / `checker_memory_mb` in `worker.yml`). A script finds its interpreter through `#!/usr/bin/env` on
  the grader's PATH; one installed outside `/usr` needs
  `isolate_options: checker:` (`bin/rails engine:detect`,
  `bin/rails engine:langcheck`). For one release a host can set
  `checker_sandbox: false` to run uploaded checkers on the host as before.
- Before any comparison the output must be a regular file; anything else
  is a wrong answer on that testcase ("output is not a regular file") and
  no checker is given it.
- The built-in comparisons (`default`, `exact`, `relative`, `postgres`) run
  on the judge host outside isolate with a wall-clock bound of 30 s per
  testcase (a host overrides it in `worker.yml` under
  `limits: checker_timeout`).
- Either way, a checker past its bound is killed with anything it started
  and the testcase is a grader error (`!`, comment "checker timed out after
  N s"); a sandbox that fails to start the checker is a grader error on that
  testcase too ("sandbox failed: ..."). A dataset initializer runs in a
  sandbox too (see `doc/Checker-and-Auxiliary-Files.md`, "Where the
  initializer runs") and gets 120 s (`initializer_timeout`); past it, or
  when the sandbox cannot run or start it (exit 126/127), the submission
  gets a grading error and the next job on that worker runs the initializer
  again. When a worker first prepares a PostgreSQL dataset it checks that a
  sandbox can reach PostgreSQL (127.0.0.1:5432), whatever
  `checker_sandbox` says; when it cannot, the grading error says why. A
  dataset prepared before a network gate was installed is not checked
  again: `bin/rails engine:reset_datasets TYPE=postgres CONFIRM=1` (run it when no PostgreSQL submission is being judged on the host, because the dataset is prepared again).
