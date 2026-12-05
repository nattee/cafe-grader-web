# Brakeman baseline

`bundle exec brakeman -q` reports **18 warnings** as of 2026-12-05 (it was
30 until that day's triage). This file says why each one is accepted. The
rule stays: a **new** warning is fixed, not added here; a warning listed
here whose reason stops being true is fixed too. Line numbers drift; the
file and the kind identify the warning.

How each was judged: the value that reaches the command, the SQL, the page
or the path was traced back to its source, and the question was who can
set that source and who can reach the code.

## The 18 accepted warnings

| File | Kind | Value comes from | Why accepted |
|---|---|---|---|
| `app/engine/converters/cms_dump_converter.rb` (`zip`) | Command | names inside a CMS dump given to a rake task | argument-list call, no shell; attachment names pass `SAFE_FILENAME`; only a shell operator runs it |
| `app/engine/grader.rb` (watchdog start) | Command | `grader_processes.box_id` (integer), `worker.yml` | integer column and deployment config |
| `app/engine/grader.rb` (`cleanup_judge`) | Command | `worker.yml` paths, an integer age | config and constants |
| `app/engine/isolate_runner.rb` (init) | Command | `worker.yml` isolate path, box id, a boolean | config and integers |
| `app/engine/isolate_runner.rb` (cleanup) | Command | the same | config and integers |
| `app/engine/isolate_runner.rb` (run) | Command | limits (numbers), `worker.yml` options, and the compile or run command | **open**: this one is not accepted as it stands. It is closed by the engine changes of the judge pool phase 0 (built, not yet released); remove this row when they ship and the warning is re-judged |
| `app/engine/problem_exporter.rb` (`zip`) | Command | `problem.name.parameterize` | argument-list call; name is parameterized and format-validated; admin-only action |
| `app/engine/problem_importer.rb` (`unzip`) | Command | upload temp path, `name.parameterize` | argument-list call; `validate_containment!` checks the result |
| `app/views/layouts/_header.html.haml` (check-in interval) | XSS | `Contest.check_in_interval` | a literal number in the code |
| `app/views/layouts/_header.html.haml` (contest stop) | XSS | `contest.stop.iso8601` | a datetime column, formatted |
| `app/views/layouts/_header.html.haml` (extra time) | XSS | `contests_users.extra_time_second` | an integer column |
| `app/views/sites/_form.html.haml` | XSS | `site.start_time` | a datetime column; admin-only page |
| `app/views/submissions/edit.html.haml` | XSS | `submission.submitted_at` | a datetime column set by the server |
| `app/controllers/problems_controller.rb` (`download_archive`) | File access | export path: fixed base + `problem.name.parameterize` | parameterized name; admin-only action |
| `app/controllers/comments_controller.rb` (`constantize`) | Code execution | `params[:model]` | the parameter is only a key into the provider table of `config/llm.yml`; an unknown key gets 422; the class name comes from the config |
| `app/controllers/report_controller.rb` (score type) | SQL | `Dataset.score_types[:raw_sum]` | an enum integer from the code |
| `app/controllers/report_controller.rb` (time range) | SQL | `since_datetime` / `until_datetime` | parsed digit by digit into a `Time`; only the `Time` object is put in the SQL |
| `app/models/problem_stat.rb` (bulk upsert) | SQL | ids and counts from an aggregate query, a quoted time | integers computed by the database |

## What the 2026-12-05 triage removed

- **Fixed (4):** the two problem-file actions no longer pass a name from
  the URL to the model as a method name (rev 2380); the problem-name
  partial escapes the full name and the name; the site name in the header
  goes through `sanitized_html` instead of `.html_safe`.
- **Dead code deleted (7 warnings):** `script/old_scripts/grader_script.rb`
  and `script/old_scripts/testdata_importer.rb` (nothing loaded or called
  them), `Submission.find_all_last_by_problem` (no caller), and
  `MainController#load_output` (no route).

## When the count changes

Run `bundle exec brakeman -q`, compare with the table, and update the
table and the number at the top in the same commit as the code change.
