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

## Result on 8.1

## Hand checks

## Not proven here
