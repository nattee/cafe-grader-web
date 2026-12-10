# Execution time limits — how a run is timed

This page explains what a dataset's **time limit** means, when a testcase is
marked *time limit exceeded* (`T`), and what number is shown next to it. It is
for problem setters, for students who wonder why a run timed out, and for
anyone running their own cafe-grader.

Applies from the version after 4.8.0. What was different before is at the
[end of the page](#what-changed-and-when).

## The short version

- The time limit is **CPU time**: the seconds your program spent computing.
- A second, much looser limit on **real elapsed time** exists only to stop a
  program that is waiting instead of computing.
- If your program just computes, only the first one matters to you.

## Two clocks

Every testcase is measured with two clocks at once.

| Clock | What it counts | When it stands still |
|---|---|---|
| **CPU time** | Seconds the program was actually running on a processor, **added up over all its threads** | While the program sleeps, waits for input, or waits its turn because the judge host is busy |
| **Wall clock** | Real elapsed seconds, like a stopwatch on the wall | Never |

For an ordinary single-threaded program that reads its input and computes,
the two are almost equal. They drift apart in three cases:

- **The host is busy** → wall clock is larger. Not the program's fault.
- **The program waits** (`sleep`, reading input that never comes) → wall
  clock is larger, CPU time barely moves.
- **The program uses several threads** → CPU time is larger: four threads
  computing for 0.4 s each is 1.6 s of CPU time in 0.4 s of wall clock.

## The rule

For a dataset with time limit **L** seconds, a testcase is *time limit
exceeded* when **either** of these happens:

| | Condition | Purpose | Who meets it |
|---|---|---|---|
| **1. CPU limit** | CPU time goes past **L** | The actual time limit of the problem | Any program that computes too long |
| **2. Wall-clock backstop** | Wall clock goes past **2 × L + 1** | Stops a program that would otherwise never end | Only a program that waits instead of computing |

A program that computes always meets condition 1 first, because the backstop
is more than twice as far away. So for almost every submission the time limit
is simply: *CPU time ≤ L*.

**When the run is stopped.** The judge does not stop a program at exactly L of
CPU time; it lets it go on for another 0.2 s and then kills it. This does not
change the verdict — a program that finishes by itself at L + 0.1 is still
*time limit exceeded*. The 0.2 s only makes the stored time show that the run
went over.

| Time limit L | CPU time is over the limit at | Program is killed at (CPU) | Wall-clock backstop |
|---|---|---|---|
| 0.5 s | 0.5 s | 0.7 s | 2 s |
| 1 s | 1 s | 1.2 s | 3 s |
| 2 s | 2 s | 2.2 s | 5 s |
| 5 s | 5 s | 5.2 s | 11 s |

## Worked examples (time limit 1 s)

These six programs were run in the real sandbox. "Shown" is the time a student
sees next to the testcase.

| # | What the program does | CPU time | Wall clock | Result | Shown | Why |
|---|---|---|---|---|---|---|
| 1 | Computes for 0.3 s and ends | 0.30 | 0.32 | runs to the end, output is checked | 0.30 s | Under the limit |
| 2 | Computes for 1.1 s and ends | 1.10 | 1.15 | `T` time limit exceeded | 1.10 s | CPU time passed 1 s, even though it ended by itself with a correct answer |
| 3 | Endless loop | 1.26 | 1.30 | `T`, killed | 1.26 s | Killed 0.2 s past the limit (the judge looks every 0.1 s, so the number lands a little above 1.2) |
| 4 | Computes 0.4 s, waits 1.2 s, computes 0.4 s | 0.80 | 2.03 | runs to the end, output is checked | 0.80 s | Only 0.8 s of CPU; the waiting does not count, and 2.03 s is under the 3 s backstop. A busy host looks like this to the judge |
| 5 | `sleep 10` | 0.00 | 3.10 | `T`, killed, with the note "wall clock" | 3.10 s | Never used CPU, so only the backstop could stop it. The shown time is the wall clock here, because "0.00 s, time limit exceeded" would look like a judge bug |
| 6 | Four threads, each computing 0.4 s | 1.45 | 0.40 | `T`, killed | 1.45 s | Threads add up: 1.6 s of CPU was on its way in 0.4 s of real time. Finishing fast on the wall clock does not help |

## What the shown time means

- **Testcase that ran to the end** (correct, wrong, partial): CPU time.
- **Time limit exceeded by the CPU limit** (the usual case): CPU time. It is
  at most about 0.3 s above the limit, because the run is killed there — it
  does *not* tell how long the program would have needed.
- **Time limit exceeded by the wall-clock backstop**: wall-clock time, and the
  testcase carries the note "wall clock limit reached".

The result letter is `T` in both timeout cases, and scoring treats them the
same.

## Threads and languages

CPU time is the sum over all threads, so a multithreaded program gets no extra
time — it spends its limit faster.

- **C, C++, Pascal** and most other languages may not start a second thread or
  process at all.
- **Python, Java, Go, Haskell, Rust** may, because their runtimes need it.
  Whatever threads they start are all counted.
- **Python with numpy:** numpy's math library would start one thread per
  processor core of the judge host just by being imported, which cost over a
  second of CPU time on a 20-core host. The judge therefore runs Python with
  `OPENBLAS_NUM_THREADS=1` and `OMP_NUM_THREADS=1`, so numpy uses one thread
  and the result does not depend on how many cores the host has.
- **Java and Go** runtimes also use somewhat more CPU time on a host with more
  cores (garbage-collector threads). This is not compensated yet; see
  `doc/backlog.md`, "Execution time — what is still open".

## Things the time limit does not include

- **Compiling.** A compile has its own CPU limit (10 s; 30 s for Go), bounded
  by the same two-clock rule.
- **The checker** that compares the output. It has bounds of its own (30 s
  by default; an uploaded checker runs in a sandbox of its own after the
  program's); see `doc/dataset-scoring-and-evaluation.md`.
- **Machine speed.** One second means one second on the host that judged the
  run. A faster host lets slower solutions pass; nothing scales the limit.

## For problem setters

- Set the limit from the CPU time of your reference solutions, as shown on
  their submission pages — a common practice is 2× the slowest solution that
  must pass, and a check that the solution that must fail takes clearly more.
- You do not need a safety margin for a busy judge host: waiting for a
  processor is not CPU time.
- A problem imported from CMS keeps its meaning: CMS uses the same CPU limit
  and the same 2 × L + 1 wall-clock backstop. Only the machine speed differs.

## For people running their own cafe-grader

- The rule lives in `app/engine/isolate_runner.rb` (`EXTRA_TIME`,
  `wall_limit_for`, `kill_point_for`); what is stored for a timed-out testcase
  is decided in `CafeJudge::Evaluator#evaluate` (`lib/cafe_judge/evaluator.rb`).
- It is passed to [isolate](https://github.com/ioi/isolate) as
  `--time=L --extra-time=L+0.2 --wall-time=2L+1`. Note that isolate counts
  `--extra-time` from zero, not from the limit: it kills once CPU time is past
  both values (measured on isolate 2.1), although its manual reads as if the
  extra time were added.
- Python, Java and Go run with isolate's `--cg` (control groups), which makes
  the CPU time cover every thread and every child process. The other
  languages are timed per process, which also includes all its threads.
- Per-language sandbox options, including the numpy thread variables, are in
  `JudgeBase#builtin_isolate_options`; a host adds its own in `worker.yml`
  under `isolate_options:`.
- For a precise CPU clock, give each judge process a core of its own and avoid
  running more judges than cores.

## How other judges do it

| | cafe-grader | CMS | DOMjudge | PC² 9 (sandbox on) |
|---|---|---|---|---|
| Timed out when CPU time passes | L | L | L | L |
| Timed out when wall clock passes | 2 × L + 1 s | 2 × L + 1 s | L | L + 1 s |
| Program killed at (CPU) | L + 0.2 s | L | L + max(1 s, 10 %) | next whole second |
| Time shown on a timeout | CPU | CPU | CPU | wall clock |

Read from each project's source in 2026-11 (CMS 1.5, DOMjudge `runguard`,
PC² `pc2sandbox.sh`). DOMjudge's wall-clock limit equals its CPU limit, so a
busy host can decide a verdict there; its manual advises one judge per machine
for that reason. DOMjudge additionally multiplies L by a per-language factor.

## What changed, and when

Up to and including **4.8.0**:

| | 4.8.0 and earlier | Now |
|---|---|---|
| Timed out when CPU time passes | L | L (unchanged) |
| Timed out when wall clock passes | **L + 0.5 s** | 2 × L + 1 s |
| Program killed at (CPU) | L + 0.5 s | L + 0.2 s |
| Time shown on a timeout | **wall clock, always** | CPU; wall clock only for a wall-clock timeout |
| Python/numpy threads | one per core of the host | one |

The same six examples under the old rule: examples 1, 2, 3, 5 and 6 get the
same result (the endless loop and the `sleep` ran until 1.6 s). **Example 4
differs: it was time limit exceeded** — stopped by the wall clock at 1.6 s
with only 0.4 s of CPU used. That is the case the change fixes: a run under
its limit timing out because the host was busy.

Times of timed-out testcases stored before the change are wall-clock times and
are not comparable with later ones. Design rationale: `doc/decisions.md`,
2026-11-25.
