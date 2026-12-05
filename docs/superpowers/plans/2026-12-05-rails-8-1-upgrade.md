# Rails 8.1 Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move cafe-grader web from Rails 8.0.5.1 to Rails 8.1.4.1 with no change in behavior, because Rails 8.0 stopped receiving security fixes on 2026-11-07.

**Architecture:** The work is done in a throwaway clone, `~/cafe-grader/web-rails81-tmp`, never in the main working copy. First the suite is made free of deprecation warnings on 8.0 (everything 8.0 warns about is what 8.1 removes), then the gem is bumped, then the full check runs on `master` and on a trial merge into `chula_cp`. The commits are pulled into the main repo's `master` at the end, unpushed.

**Tech Stack:** Ruby 3.4.13, Rails 8.0.5.1 → 8.1.4.1, MySQL 8, minitest + RSpec/rswag, Capybara system tests, Mercurial.

**Spec:** none. The sources are the Rails 8.1 release notes and upgrade guide (`https://guides.rubyonrails.org/8_1_release_notes.html`, `https://guides.rubyonrails.org/upgrading_ruby_on_rails.html`) and the facts below, measured on 2026-12-05.

## Measured facts (2026-12-05, main repo master rev 2371)

- `Gemfile` has `gem "rails", "~>8.0.0"`; the lock file has 8.0.5.1. `config/application.rb` has `config.load_defaults 8.0` (`CLAUDE.md` says 7.0; that line is out of date). The files `config/initializers/new_framework_defaults_*.rb` have no active line.
- A trial `bundle lock --update rails` with `"~>8.1.0"` resolves with **no** change to any gem named in the Gemfile other than `rails`. Shared dependencies that move: `rack` 3.1.22 → 3.2.9, `minitest` 5.25.5 → 6.1.0, `connection_pool` 2.5.3 → 3.0.3, `bigdecimal` 3.2.2 → 4.1.3, `erb` 5.0.1 → 6.0.7, `rdoc` 6 → 8, `zeitwerk` 2.7.3 → 2.8.3, `nokogiri` 1.19.4 → 1.19.7, `globalid`, `i18n`, `irb`, `net-imap`, `timeout`, `uri`, `websocket-driver`; new: `action_text-trix`, `rbs`; no longer listed: `benchmark`, `psych`, `stringio`.
- Unchanged by the resolve: `solid_queue` 1.1.5, `solid_cache` 1.0.7, `solid_cable` 3.0.8, `puma` 6.6.0, `haml` 6.3.0, `turbo-rails` 2.0.16, `propshaft` 1.1.0, `rspec-rails` 8.0.4, `rswag-*` 2.17.0, `simple_form` 5.3.1, `mysql2` 0.5.6.
- Last known suite size (release 4.8.0): 1659 minitest tests, 151 RSpec examples. Brakeman baseline: 30 warnings.

## Global Constraints

- Work only in `~/cafe-grader/web-rails81-tmp`. The main working copy is touched once, in Task 6, by `hg pull`.
- Every commit is on the `master` bookmark, with explicit file names: `[ "$(hg log -r . --template '{activebookmark}')" = master ] && hg commit <files> -m …`. Never commit on `chula_cp`. No push.
- `config.load_defaults` stays `8.0`. No 8.1 default is switched on in this plan.
- No gem named in the Gemfile is updated except `rails`. If the suite cannot pass without updating or pinning another gem, that is a ruling: write the gem, the version and the failing test in the ledger and the commit message.
- A test is never weakened, skipped or deleted to make the upgrade pass. A test that fails is fixed in the app code, or reported.
- No user data in any file, commit message or ledger row (public repo). The local `grader` database is a copy of production: nothing is written to it; tests use the test database only.
- The main repo and the clone share the test database, so never run tests in both at once.
- Target version is exactly the newest 8.1.x on the day of the bump (8.1.4.1 on 2026-12-05); write the version reached in the ledger.

## Review Focus

Conditions no automated test here exercises, most likely first. Each has a hand check in Task 5 or a line in the handover (Task 6).

1. **Apache + Passenger on the hosts with `rack` 3.2.** Development and tests use Puma. Expected: the app boots and serves under Passenger exactly as before. Checked on the staging host (handover).
2. **Production-mode boot with eager loading.** Tests load lazily. Expected: `RAILS_ENV=production` boots with every class loaded and no error (Task 5).
3. **The grader process and Solid Queue under 8.1.** Both boot the whole app outside a web request. Expected: a real submission is graded to the same result, and a Solid Queue job and a recurring task run (Task 5).
4. **A session cookie made on 8.0 read on 8.1.** Users are logged in during a deploy. Expected: they stay logged in (Task 5).
5. **`db/schema.rb` written by 8.1.** Rails 8.1 writes table columns in alphabetical order. Expected: one deliberate re-dump commit now, so later migrations give small diffs, and `test/schema_collation_test.rb` still passes (Task 3).

## Ledger

`docs/superpowers/plans/2026-12-05-rails-8-1-upgrade-ledger.md`, created in Task 1. Sections: `## Baseline on 8.0`, `## Deprecations found`, `## Rulings`, `## Result on 8.1`, `## Hand checks`, `## Not proven here`. Every task appends to it and commits it with its own files.

---

### Task 1: Clone and baseline on Rails 8.0

**Files:**
- Create: `docs/superpowers/plans/2026-12-05-rails-8-1-upgrade-ledger.md`

- [ ] **Step 1: Make the clone**

```bash
cd ~/cafe-grader && hg clone web web-rails81-tmp -u master
cd web-rails81-tmp
cp ../web/config/{database.yml,master.key,credentials.yml.enc,worker.yml} config/
bundle install && bin/rails dartsass:build
```

Expected: `hg log -r . --template '{rev} {activebookmark}\n'` prints the main repo's master rev and `master`.

- [ ] **Step 2: Run the baseline, keeping stderr**

```bash
bin/rails check                > tmp/base-check.log  2>&1; echo "exit $?"
HEADLESS=1 bin/rails test:system > tmp/base-system.log 2>&1; echo "exit $?"
bundle exec brakeman -q        > tmp/base-brakeman.log 2>&1
bundle exec rubocop            > tmp/base-rubocop.log  2>&1
```

Expected: both exits 0. If a test fails on 8.0, stop and report: the baseline must be green before anything changes.

- [ ] **Step 3: List every deprecation warning**

```bash
/usr/bin/grep -h -o 'DEPRECATION WARNING: [^(]*' tmp/base-*.log | sort | uniq -c | sort -rn
```

- [ ] **Step 4: Write the ledger**

`## Baseline on 8.0`: test, assertion, failure and skip counts for minitest, RSpec and system tests; brakeman warning count; rubocop offense count. `## Deprecations found`: one row per distinct warning with its count and the file that triggers it, or the sentence "none".

- [ ] **Step 5: Commit**

```bash
hg add docs/superpowers/plans/2026-12-05-rails-8-1-upgrade-ledger.md
hg commit docs/superpowers/plans/2026-12-05-rails-8-1-upgrade-ledger.md -m "Rails 8.1 upgrade: ledger with the 8.0 baseline"
```

### Task 2: Remove every deprecation warning while still on 8.0

Skip this task, with a ledger line saying so, if Task 1 found none.

**Files:**
- Modify: whichever files the ledger's `## Deprecations found` rows name.

- [ ] **Step 1: Fix one warning** the way its own message says. The fix must be valid on 8.0, because this commit may ship before the bump.
- [ ] **Step 2: Run the tests of the files touched**, then repeat Steps 1–2 for each row.
- [ ] **Step 3: Re-run Task 1 Steps 2–3.** Expected: the grep prints nothing, and the counts equal the baseline.
- [ ] **Step 4: Commit**, one commit per warning kind, message `"<what was deprecated>: <replacement> (Rails 8.1 removes the old form)"`, and mark each ledger row with its rev.

### Task 3: Bump to Rails 8.1 and settle the generated files

**Files:**
- Modify: `Gemfile` (line `gem "rails", "~>8.0.0"`), `Gemfile.lock`
- Modify: `db/schema.rb`, `db/queue_schema.rb` (re-dump only)
- Create: `config/initializers/new_framework_defaults_8_1.rb` (as generated, every line commented)

- [ ] **Step 1: Bump**

Change the Gemfile line to `gem "rails", "~>8.1.0"`, then:

```bash
bundle update rails
bin/rails runner 'puts Rails.version'      # expected: 8.1.4.1 or newer 8.1.x
bin/rails zeitwerk:check                    # expected: "All is good!"
hg diff Gemfile.lock | /usr/bin/grep -E '^[+-]    [a-z]'
```

Expected: the diff matches "Measured facts" above. A gem named in the Gemfile that moved, other than `rails`, is a ruling (Global Constraints).

- [ ] **Step 2: Commit the bump alone**

```bash
hg commit Gemfile Gemfile.lock -m "Rails 8.1: gem bump from 8.0.5.1"
```

- [ ] **Step 3: Run `bin/rails app:update` and answer every overwrite prompt with `n`,** then look at each file it offered with `d` (diff) before answering. Rules: keep our version of every existing file under `config/` and `bin/`; accept only brand-new files, and of those keep `config/initializers/new_framework_defaults_8_1.rb` and delete the rest (`bin/ci`, `config/ci.rb`, Kamal or Docker files, and any migration it installs for Active Storage or Action Text that changes no table we use). List in the ledger under `## Rulings` every file offered and what was done with it, and any difference in an existing file that looks like a real setting we should adopt later.
- [ ] **Step 4: Re-dump the schema files**

```bash
RAILS_ENV=test bin/rails db:drop db:create db:schema:load   # test database only
RAILS_ENV=test bin/rails db:schema:dump
hg diff --stat db/
bin/rails test test/schema_collation_test.rb
```

Expected: `db/schema.rb` and `db/queue_schema.rb` differ from 8.0 only in the order of columns and the version comment; no table, column, index, type, default or collation is added, removed or changed. Check by sorting: `diff <(hg cat -r . db/schema.rb | sort) <(sort db/schema.rb)` prints only the version line. Anything else is a finding: stop and report.

- [ ] **Step 5: Commit**

```bash
hg add config/initializers/new_framework_defaults_8_1.rb
hg commit config/initializers/new_framework_defaults_8_1.rb db/schema.rb db/queue_schema.rb docs/superpowers/plans/2026-12-05-rails-8-1-upgrade-ledger.md \
  -m "Rails 8.1: schema files re-dumped in the 8.1 column order; 8.1 defaults file, all off"
```

### Task 4: Full check on 8.1

**Files:**
- Modify: only what a failing test proves is needed.

- [ ] **Step 1: Run everything**

```bash
bin/rails check                  > tmp/r81-check.log  2>&1; echo "exit $?"
HEADLESS=1 bin/rails test:system > tmp/r81-system.log 2>&1; echo "exit $?"
bundle exec brakeman -q          > tmp/r81-brakeman.log 2>&1
bundle exec rubocop              > tmp/r81-rubocop.log  2>&1
/usr/bin/grep -h -o 'DEPRECATION WARNING: [^(]*' tmp/r81-*.log | sort | uniq -c
```

Expected: both exits 0; test and example counts equal the baseline (same skips); brakeman count ≤ baseline; rubocop count equal; `swagger/v1/swagger.yaml` unchanged (`hg status swagger/` empty).

- [ ] **Step 2: For each failure,** find the cause with the systematic-debugging skill before changing anything, fix it in app code, re-run that test file, and commit it alone with the cause in the message. Known places to look first:
  - `minitest` 6 with `minitest-reporters` 1.7.1. If the runner itself breaks, the ruling is to add `gem "minitest", "~> 5.25"` to the `:test` group rather than change tests.
  - `connection_pool` 3 with `solid_cache` 1.0.7 / `solid_queue` 1.1.5.
  - `erb` 6 with `haml` 6.3.0.
- [ ] **Step 3: New 8.1 deprecation warnings** (things 8.2 will remove) are listed in the ledger and fixed only where the fix is one line; the rest go to `doc/backlog.md` in Task 6.
- [ ] **Step 4: Re-run Step 1 in full after the last fix.** Write `## Result on 8.1` in the ledger with the same counts as the baseline table, side by side, and commit the ledger.

### Task 5: Hand checks in the running app

Everything here uses the development database read-only except the one submission in Step 3, which is made by a temporary user that is deleted afterwards. Record each check in the ledger's `## Hand checks` as: check, what was seen, pass or fail.

- [ ] **Step 1: Production-mode boot.** `RAILS_ENV=production SECRET_KEY_BASE_DUMMY=1 bin/rails runner 'Rails.application.eager_load!; puts Rails.version'`. Expected: prints the 8.1 version, no error and no warning. If production needs a setting the development machine lacks, write what was missing under `## Not proven here` instead of forcing it.
- [ ] **Step 2: Cookie from 8.0.** In the **main repo** (still 8.0) start `bin/rails server -p 3080`, log in with curl keeping the cookie jar, stop it. Start the clone's server on the same port and request `/main/list` with that jar. Expected: 200 with the logged-in page, not a redirect to login.
- [ ] **Step 3: Pages and one graded submission,** clone server on port 3081, through a throwaway system test in the scratchpad (recipe: memory note `cafe-grader-system-test-recipes`), with screenshots: login, the main list, a problem's edit page (its turbo frames load), a report page, `/api-docs`, the audit log page, a viva session page. Then `bin/rails engine:smoke SUB=<a local submission id> BOX=99`. Expected: every page renders with no error in `log/development.log`; smoke prints an identical verdict.
- [ ] **Step 4: Solid Queue.** Start `bin/rails solid_queue:start` in the clone, enqueue one cheap job from the console, and confirm one recurring task from `config/recurring.yml` is registered (`SolidQueue::RecurringTask.count` equals the number of tasks in the file for the environment, or the boot log lists them). Expected: the job finishes; no error in the worker output. Stop the worker.
- [ ] **Step 5: Commit the ledger.**

### Task 6: `chula_cp` trial merge, docs, landing

**Files:**
- Modify: `CHANGELOG.md`, `CLAUDE.md:44`, `README.md:21`
- Modify: `doc/backlog.md` (only if Task 4 Step 3 left items)

- [ ] **Step 1: Trial merge, never committed**

```bash
hg update chula_cp && hg merge master
bundle install
bin/rails check > tmp/r81-chula.log 2>&1; echo "exit $?"
hg update -C master && hg status -mard    # expected: empty
```

Expected: the merge has no conflict and the check exits 0. Write the counts in the ledger. A conflict or failure is reported, not resolved on `chula_cp`.

- [ ] **Step 2: Docs.** `CHANGELOG.md` under `[Unreleased]`, a `### Security` bullet: Rails 8.1.4.1 replaces 8.0.5.1 because 8.0 no longer gets security fixes; no migration; the deploy's `bundle install` builds new native gems (`bigdecimal`), so the first deploy per host takes longer; restart the web server, Solid Queue and the graders; cite the bump rev. `CLAUDE.md` line 44 becomes `- **Ruby 3.4.13, Rails 8.1** (with \`load_defaults 8.0\`)`. `README.md` line 21 becomes `- Ruby 3.4.13, Rails 8.1`.
- [ ] **Step 3: Commit** the three files (and `doc/backlog.md`, and the ledger with a closing `## Not proven here` section: Passenger on a host, a real Solid Queue night, a real grader fleet).
- [ ] **Step 4: Land in the main repo, no push**

```bash
cd ~/cafe-grader/web && hg status -mard          # expected: empty
hg pull ../web-rails81-tmp -r master && hg update master
hg log -r 'ancestors(master) and not ancestors(v4.9.1)' --template '{rev} {desc|firstline}\n'
bundle install && bin/rails test test/models/user_test.rb
```

Expected: `master` is a straight line on top of the plan commit; the clone is kept until dae says the release is out.

- [ ] **Step 5: Handover to dae** (nothing here is done by the implementer): the review commands; the push; a day on the staging host with this checklist — app serves under Passenger, `passenger-status` shows the pool, a submission is graded, a viva turn completes, the 02:00 recurring clean-up ran, `log/production.log` has no new error class; then the release (it also carries the Ruby pin, rev 2371). Phase 0 of the judge pool is rebased onto the released master afterwards and replayed once.
