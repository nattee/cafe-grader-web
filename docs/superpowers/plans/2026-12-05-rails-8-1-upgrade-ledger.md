# Rails 8.1 upgrade: ledger

Plan: `2026-12-05-rails-8-1-upgrade.md` (same directory). Work clone:
`~/cafe-grader/web-rails81-tmp`. Rev numbers are the clone's.

## Baseline on 8.0

Rails 8.0.5.1, Ruby 3.4.13, 2026-12-05, at rev 2373.

| Suite | Tests | Assertions | Failures | Errors | Skips |
|---|---|---|---|---|---|
| minitest (`bin/rails check`) | 1743 | — | 0 | 0 | 5 |
| RSpec API specs | 154 | — | 0 | — | — |
| system tests | 71 | 320 | 0 | 0 | 0 |

Swagger file up to date. Brakeman: 30 warnings. Rubocop: 688 offenses in
639 files (the standing count; not part of this work).

The first baseline run (rev 2372: 1742 minitest tests) had one system-test
error, `ProblemsManageTest#test_add_tags_to_problem`. Cause: bulk "Add
tags" appended tag ids, so a problem that already had the tag failed
validation and the request ended in an error. The test had always passed
without testing anything, because its problem already had the tag and the
development error page swallowed the failure; on Ruby 3.4.13 the error
page itself fails on that source line (`x.y += …`), which let the error
reach the test. Fixed in rev 2373 with a controller test; not related to
Rails 8.1.

## Deprecations found

No Rails deprecation warning in any baseline log. Task 2 is skipped.

Not Rails, left alone: Dart Sass warnings (`@import`, `if()`, global
built-ins, `red()`/`green()`) from the stylesheets, and Ruby's "literal
string will be frozen" warning from the `marcel` gem and from
`app/models/user.rb:343`.

## Rulings

- **Version reached:** Rails 8.1.4.1 (rev 2375). No gem named in the
  Gemfile moved except `rails`; the shared dependencies moved as the plan's
  "Measured facts" lists.
- **`bin/rails app:update`** (every overwrite declined). Our versions kept:
  `config/application.rb`, `config/puma.rb`, the three
  `config/environments/*.rb`, `config/initializers/content_security_policy.rb`,
  `bin/dev`, `bin/setup`, `public/404.html`, `public/422.html`,
  `public/500.html`. New files offered and deleted: `bin/brakeman`,
  `bin/ci`, `bin/rubocop`, `bin/thrust`, `config/ci.rb`, `public/400.html`,
  `public/406-unsupported-browser.html`, `public/icon.png`,
  `public/icon.svg`. Kept: `config/initializers/new_framework_defaults_8_1.rb`,
  all six settings off. It installed no migration.
- **The six 8.1 defaults, all left off** (`load_defaults` stays 8.0): JSON
  responses stop escaping `<`, `>`, `&` and the two Unicode line separators
  (two settings); `first`/`last` without an order raise; a path-relative
  redirect raises; a Ruby-parser template dependency tracker; hidden form
  fields lose `autocomplete="off"`. Switching any of them on is separate
  work; the JSON escaping one touches the XSS rules in `CLAUDE.md` and
  should stay off until someone checks every inline JSON.
- **Schema files:** Rails 8.1.4.1 writes the columns in the same order as
  8.0 here; the only change in `db/schema.rb` and `db/queue_schema.rb` is
  the version in `ActiveRecord::Schema[8.1]` (checked with a sorted diff).
  The plan's Review Focus point 5 expected a reorder; there is none.
- **minitest held on 5.x** (rev 2377, `gem "minitest", "~> 5.25"`, now
  5.27.0). The bump brought minitest 6.1.0, which has no `minitest/mock`;
  `test/test_helper.rb` requires it, so no test started. No test changed.
- **`config.active_storage.variant_processor = :disabled`** (rev 2378).
  Rails 8.1 logs "Generating image variants require the image_processing
  gem" at every production boot; no view uses an image variant.

## Result on 8.1

Rails 8.1.4.1, Ruby 3.4.13, 2026-12-05, at rev 2377.

| Suite | 8.0 baseline | 8.1 |
|---|---|---|
| minitest | 1743 tests, 0 failures, 0 errors, 5 skips | the same |
| RSpec API specs | 154 examples, 0 failures | the same |
| system tests | 71 tests, 320 assertions, 0 failures | the same |
| swagger file | up to date | up to date |
| brakeman | 30 warnings | 30 warnings |

No Rails deprecation warning in any 8.1 log, so nothing goes to the
backlog for 8.2.

## Hand checks

All on the development machine, Rails 8.1.4.1, 2026-12-05.

| Check | What was seen | Result |
|---|---|---|
| Production-mode boot with every class loaded | prints 8.1.4.1, no error | pass |
| Session cookie and signed cookie written by 8.0.5.1, read by 8.1.4.1 | both read back unchanged | pass |
| 17 pages as an admin against the development database (main list, problem edit, Manage problems, problems, a report, audit log, API docs and swagger file, grader processes, users, contests, a contest, its Viva check, a viva session, a submission, configuration, groups) | all 200, no error in the log | pass |
| `engine:smoke BOX=99` on one stored submission each of C++, Python, C, Java, Haskell and Ruby | "verdict identical to the stored grade" six times | pass |
| Solid Queue: one job on a queue of its own, worker started with that queue only | the job ran; `SolidQueue::Configuration` valid | pass |

Found on the way, not caused by 8.1 and left alone: `config/routes.rb`
has `get`/`post 'login_stat'` under `report`, but `ReportController` has
no such action (404).

## chula_cp trial merge

`hg merge master` into `chula_cp` in the clone at master rev 2378, not
committed and discarded afterwards: no conflict left for a person
(`app/controllers/problems_controller.rb` and `db/schema.rb` merged by the
tool). `bin/rails check` on the merge: 1754 tests, 0 failures, 0 errors,
6 skips; 154 API examples, 0 failures; swagger file up to date.

## Not proven here

- Apache with Passenger and `rack` 3.2 on a real host.
- The recurring tasks. They were not started here: the development task
  changes viva rows, and the local queue database holds old waiting jobs
  that a normal worker would run. Only the configuration was checked
  (valid; seven production tasks in the file).
- A night of the real grader fleet and the 02:00 clean-up.
