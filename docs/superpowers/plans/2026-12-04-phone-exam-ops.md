# Running an exam from a phone — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The contest, user and admin pages fit a 390 px phone; problem order works by touch; the login agreement says why Login did nothing; "Finish open vivas" needs the contest name typed while the contest is running.

**Architecture:** Views get Bootstrap `flex-wrap` on their title/button rows and `.table-responsive` around wide tables. The contest problem DataTable gets a separate Responsive control column. A small Stimulus controller checks the agreement box. `Contest` learns its running window; the site-wide Turbo confirm dialog learns an optional "type this to confirm" field; `ContestsController#finish_open_vivas` refuses a running contest without it.

**Tech Stack:** Rails 8, HAML, Bootstrap 5.3.6, Stimulus (lazy-loaded from `app/javascript/controllers`), DataTables 2 + Responsive + RowReorder, Minitest + Capybara system tests (`HEADLESS=1`).

**Spec:** `docs/superpowers/specs/2026-12-04-phone-exam-ops-design.md`

## Global Constraints

- VCS is **hg**, not git. All commits on the `master` bookmark (`[ "$(hg log -r . --template '{activebookmark}')" = master ]`), always `hg commit <explicit files>`.
- **No task commits.** The instructor approves before/after phone screenshots first (Task 5); Task 6 then commits one slice per task, each with its own CHANGELOG bullet.
- Do not touch `app/engine/*`, `lib/tasks/engine.rake`, `config/worker.yml.SAMPLE`, `.superpowers/sdd/2026-12-03-judge-pool-phase-0/`, `tmp/replay/`, or the sibling clones `web-pool0-tmp`, `web-pool0-replay`, `web-hotfix48-tmp` (another session is using them). The dev DB `grader` is shared with that session: read it, and write only the temporary screenshot admin.
- No personal data in the repo: screenshots of the local prod copy show student names and logins — they stay outside the repo (`~/cafe-grader/shots-2026-12-04/`).
- CLAUDE.md UI rules apply: flat `data:` keys, `.mi` icons, toasts via `@toast` + `turbo_toast`, `button_to … form: {data: {turbo: true}}`.
- Desktop (≥ 992 px) must look as it does today, apart from button rows wrapping when the window is narrow.
- Phone check = the probe `/tmp/claude-1002/s/203154558625/scratchpad/mobile_probe.rb` (Chrome mobile emulation, 390 × 844; prints `page width`; supports `>>click:<css>`, `>>tap:<css>`, `>>scroll:<css>` steps). Dev server on port 3000 with pidfile `tmp/pids/shot3000.pid`; temp admin `shotadmin_tmp` / `Shot-Pass-2026` already exists (delete it in Task 6).
- The dev DB has `right.bypass_agreement` = true and no running contest, and it must not be changed. So the login page and the running-contest dialog are shot from a throwaway system test on the test DB: `/tmp/claude-1002/s/203154558625/scratchpad/phone_shots_test.rb` (inherits `ApplicationSystemTestCase`; window 390 × 844; test 1 sets the bypass off, fills `admin`/`admin`, presses Login unticked, saves `<prefix>-login.png`; test 2 adds `prob_viva` to running contest_a with one answered session, presses Finish open vivas, waits for `.modal.show`, saves `<prefix>-dialog.png`). Run `HEADLESS=1 SHOT_DIR=~/cafe-grader/shots-2026-12-04 SHOT_PREFIX=before bin/rails test /tmp/claude-1002/s/203154558625/scratchpad/phone_shots_test.rb` **before Task 3**, and with `SHOT_PREFIX=after` after Task 4.

## Review Focus

1. A phone keyboard capitalises the first letter or adds a trailing space to the typed contest name → a correct name must still be accepted (trim both sides, `autocapitalize=off`); a wrong case (`Contest_a`) must not. Tests in Task 4.
2. The Manage page was loaded before the contest started and Finish is pressed during it → the plain dialog shows, the server refuses with a warning toast and nothing changes. Test in Task 4.
3. The "⋯" drop-downs in the contest Users and Problems tables still open fully, on desktop and phone (those tables are not wrapped in a scroll box). Checked by screenshot in Task 5.
4. A contest with no start or no stop time → `running_for_anyone?` is false and the Manage page renders. Test in Task 4.
5. With `right.bypass_agreement` on (the fixture default) there is no checkbox and Login submits normally. The existing system tests' `login` helpers pin this; Task 3 runs them.

---

### Task 1: Title/button rows wrap and wide tables scroll inside their card

**Files:**
- Modify (title/button rows: add `.flex-wrap.gap-2` to the outer `.d-flex.justify-content-between…` row and `.flex-wrap` to the inner button group): `app/views/contests/show.html.haml:26,36`, `app/views/contests/view.html.haml:3,10`, `app/views/contests/viva_check.html.haml:3,8`, `app/views/problems/edit.html.haml:3` (+ its inner `.d-flex.gap-2.align-items-center` icon group), `app/views/graders/index.html.haml:7` (+ inner group)
- Modify (wrap each `%table` in a `.table-responsive` div unless it already sits in one): `app/views/user_admin/index.html.haml:17`, `app/views/user_admin/edit.html.haml:33,63`, `app/views/problems/index.html.haml:23`, `app/views/groups/index.html.haml:14`, `app/views/announcements/index.html.haml:15`, `app/views/audit_logs/index.html.haml:23`, `app/views/graders/index.html.haml:109,152,186,232,265`, `app/views/report/submission.html.haml:23`, `app/views/report/_score_table.html.haml:26`
- Test: `test/integration/phone_layout_test.rb` (new)

**Interfaces:** none consumed or produced.

Do **not** wrap the contest Users / Problems tables (`contests/show`): they use DataTables Responsive and hold drop-downs a scroll box would clip. DataTables builds its container where the table sits, so a `.table-responsive` around a DataTables `%table` scrolls the whole table block; that is intended.

- [ ] **Step 1: Edit the views listed above.**
- [ ] **Step 2: Phone check.** From `/tmp/claude-1002/s/203154558625/scratchpad/shots`: `bundle exec --gemfile=/home/dae/cafe-grader/web/Gemfile ruby ../mobile_probe.rb after1 "contest=/contests/50" "watch=/contests/50/view" "vivacheck=/contests/50/viva_check" "users=/user_admin" "useredit=/user_admin/234/edit" "problems=/problems" "probedit=/problems/740/edit" "groups=/groups" "maxscore=/report/max_score" "subreport=/report/submission" "graders=/grader_processes" "announce=/announcements" "audit=/audit_logs"`. Expected: every page prints `page width 390`. Look at `after1-contest.png` and `after1-watch.png`: buttons sit under the title, labels intact.
- [ ] **Step 3: Write `test/integration/phone_layout_test.rb`** (admin via `sign_in_as("admin", "admin")`):
  - `test "contest Manage, Watch and Viva check title rows wrap on narrow screens"` — for `contest_path`, `view_contest_path`, `viva_check_contest_path` of `contests(:contest_a)`: `assert_select ".d-flex.flex-wrap.justify-content-between", minimum: 1`.
  - `test "wide admin tables sit in a horizontal scroll box"` — `user_admin_index_path` → `assert_select ".table-responsive table#main-table"`; `problems_path` → `".table-responsive table#main_table"`; `groups_path` → `".table-responsive table#group-table"`; `announcements_path`, `audit_logs_path` → `".table-responsive table"`; `view_contest_path(contests(:contest_a))` → `".table-responsive table#table"`.
  - `test "contest Users and Problems tables are not wrapped, so their drop-downs are not clipped"` — `contest_path(contests(:contest_a))` → `assert_select ".table-responsive table#user_table", 0` and same for `#problem_table`.
- [ ] **Step 4: Run** `bin/rails test test/integration/phone_layout_test.rb` → all pass.

### Task 2: Problem order — ▶ gets its own cell, ⠿ only drags

**Files:**
- Modify: `app/javascript/controllers/datatables/configs.js:159-224` (`contestManageProblem`)
- Modify: `app/views/contests/show.html.haml:316-326` (problem table `%thead`)
- Test: `test/system/contest_problem_order_phone_test.rb` (new)

**Interfaces:** the `problems-reordered` event, `rowReorder` selector `td.reorder-handle` and `dataSrc: 'position'` stay as they are.

- [ ] **Step 1: Config.** Insert a control column right after `position`: `{ data: null, className: 'dtr-control', orderable: false, defaultContent: '' }`; set `responsive: { details: { type: 'column', target: 1 } }`; give the handle and `name` columns `className` including `all` (always shown). Shift `columnDefs` (`visible: false` stays `[0]`; `orderable: false` becomes `[1, 2, 3, 4, 5, 6, 7, 8]`). In the view add `%th{'aria-label': 'Show details'}` after `%th Number`.
- [ ] **Step 2: Phone check.** `… mobile_probe.rb after2 "probs=/contests/50>>click:button[data-bs-target='#tab-contest-problem']>>scroll:#tab-contest-problem>>tap:#problem_table tbody tr:first-child td.dtr-control"`. Expected: `after2-probs.png` shows ▶ and ⠿ in separate cells and an expanded child row with the Enable / Allow LLM switches and the ↑↓ arrows. Also load `/contests/50` at desktop width (probe with `W=1400`): no ▶ column, drag handle first.
- [ ] **Step 3: Write `test/system/contest_problem_order_phone_test.rb`**, `test "on a phone-width window the expand control opens the row instead of starting a drag"`: admin login (copy `login` from `test/system/contests_test.rb`), `page.current_window.resize_to(390, 844)`, visit `contest_path(contests(:contest_a))`, click the Problems tab, `find("#problem_table tbody tr:first-child td.dtr-control", wait: 10).click`, then `assert_selector "#problem_table tr.child", wait: 5` and `assert_selector "#problem_table tbody tr:first-child td.reorder-handle"`.
- [ ] **Step 4: Run** `HEADLESS=1 bin/rails test test/system/contest_problem_order_phone_test.rb test/system/contests_test.rb` → pass.

### Task 3: Login — the page itself says the agreement box is unticked

**Files:**
- Create: `app/javascript/controllers/login_agreement_controller.js`
- Modify: `app/views/main/_login_box.html.haml:15-26` (the live form only; leave the commented-out legacy form below line 42 alone)
- Test: `test/system/login_agreement_test.rb` (new)

**Interfaces:** Stimulus identifier `login-agreement`; target `checkbox`; actions `check(event)` (submit) and `clear()` (change).

- [ ] **Step 1: View.** The form gets `html: {novalidate: true, data: {controller: 'login-agreement', action: 'submit->login-agreement#check'}}`. The checkbox keeps `required` and gets `data: {login_agreement_target: 'checkbox', action: 'change->login-agreement#clear'}`. After its label add `.invalid-feedback` with exactly: `กรุณาติ๊กยอมรับข้อตกลงการใช้งานก่อนเข้าสู่ระบบ`.
- [ ] **Step 2: Controller.** `check(event)`: if `hasCheckboxTarget` and it is unchecked → `event.preventDefault()`, add `is-invalid` to the checkbox, `scrollIntoView({block: 'center'})` and focus it. `clear()`: remove `is-invalid` when checked. No checkbox (bypass on) → do nothing.
- [ ] **Step 3: Phone check** comes from `phone_shots_test.rb` (Global Constraints) after Task 4; the system tests below pin the behaviour.
- [ ] **Step 4: Write `test/system/login_agreement_test.rb`** (`set_grader_config("right.bypass_agreement", "false")` then `reset_grader_config_cache` in setup — check the helper's signature in `test/test_helper.rb:28`):
  - `test "login without ticking the agreement shows a message and stays on the login page"` — fill Login/Password with `admin`/`admin`, `click_on "Login"`, `assert_selector ".invalid-feedback", text: "กรุณาติ๊กยอมรับข้อตกลงการใช้งานก่อนเข้าสู่ระบบ", visible: true, wait: 5`, `assert_current_path login_main_path` (allow a query string).
  - `test "ticking the agreement clears the message and logs in"` — same, then `check "accept-agree"`, `assert_no_selector ".invalid-feedback", visible: true`, `click_on "Login"`, `assert_current_path list_main_path, wait: 5`.
- [ ] **Step 5: Run** `HEADLESS=1 bin/rails test test/system/login_agreement_test.rb test/system/contests_test.rb test/system/comment_page_test.rb` → pass (the last two log in with the agreement bypassed: Review Focus 5).

### Task 4: "Finish open vivas" needs the contest name while the contest is running

**Files:**
- Modify: `app/models/contest.rb` (new methods next to `outside_login_block_ends_at`, line 32)
- Modify: `app/helpers/contests_helper.rb`
- Modify: `app/views/contests/show.html.haml:40-45`
- Modify: `app/controllers/contests_controller.rb:101-130`
- Modify: `app/javascript/controllers/initialize_controller.js:12-120` (`setupTurboConfirm`)
- Modify: `doc/Viva-History.md` (new top entry under `## Entries`), `doc/Viva-Exam.md:276` (the Finish-open-vivas sentence)
- Test: `test/models/contest_test.rb`, `test/integration/contests_controller_test.rb:362-450`, `test/system/finish_open_vivas_confirm_test.rb` (new)

**Interfaces:**
- Produces `Contest#window_starts_at -> Time|nil` (start − longest `start_offset_second` over all `contests_users` rows, disabled rows included), `Contest#window_ends_at -> Time|nil` (stop + longest `extra_time_second`, same rows; `outside_login_block_ends_at` now returns this), `Contest#running_for_anyone?(now = Time.zone.now) -> Boolean` (false when start or stop is nil), `Contest#students_in_their_window(now = Time.zone.now) -> Integer` (enabled `role: :user` rows whose own `start − offset ≤ now ≤ stop + extra`; compute in Ruby over `pluck(:start_offset_second, :extra_time_second)` — no MySQL interval arithmetic, see the ADDTIME bug in `test/models/contest_user_window_test.rb`).
- Produces `ContestsHelper#finish_open_vivas_confirm(contest, open_count, now: Time.zone.now) -> String` — the `turbo-confirm` value.
- Produces the confirm-dialog contract: a JSON message `{title:, body:, confirm_text:}`; with `confirm_text` the dialog shows an input and, on accept, writes the typed text into the form's `input[name="confirm_text"]`.
- Request param: `confirm_text`.

- [ ] **Step 1: Model methods** as above.
- [ ] **Step 2: Helper.** Not running → today's string, unchanged: `"Finish #{pluralize(open_count, 'open viva session')}? Answered sessions are sent to grading; greeting-only sessions are archived."` Running → `{title: "Contest #{contest.name} is still running", body:, confirm_text: contest.name}.to_json`, body HTML (contest name through `ERB::Util.html_escape`; time `%H:%M`, prefixed with `%-d %b ` when `window_ends_at` is not today):
  ```html
  <p><strong>N students are still in their exam time</strong> (until HH:MM, extra time included).</p>
  <p>Finishing now ends their interviews mid-way: answered sessions are graded as they stand, and a student cannot start again unless you click <em>Allow another attempt</em> for them.</p>
  <p>Safer: end the contest first — set its stop time on the Edit page — then finish.</p>
  <p>To finish anyway, type the contest name <code>NAME</code>:</p>
  ```
  (`N students` via `pluralize`.)
- [ ] **Step 3: View.** The `button_to` gets `params: {confirm_text: ''}` and `'turbo-confirm': finish_open_vivas_confirm(@contest, open_vivas)`.
- [ ] **Step 4: Controller.** At the top of `finish_open_vivas`: `running = @contest.running_for_anyone?`; if `running && params[:confirm_text].to_s.strip != @contest.name` → toast `{title: "Contest #{@contest.name}", body: 'The contest is still running, so nothing was finished. Reload the page and type the contest name to confirm.', type: :warning}`, render only the toast turbo_stream, return. When `running`, the audit row's `object_changes` also carries `'while_running' => [nil, true]`.
- [ ] **Step 5: Dialog.** In `setupTurboConfirm` accept an optional `confirm_text` in the parsed JSON. When present: title in `text-danger`; append to the body a `<input type="text" class="form-control font-monospace mt-2">` with `autocomplete=off autocapitalize=off autocorrect=off spellcheck=false`, placeholder set through the property (never innerHTML); Confirm becomes `btn-danger`, label `Finish now`, `disabled` until `input.value.trim() === confirm_text`; Enter in the input accepts only when it matches; focus the input on `shown.bs.modal`; on accept, if the form (`element`) has `input[name="confirm_text"]`, set its value to the trimmed text. Messages without `confirm_text` behave exactly as today.
- [ ] **Step 6: Phone check.** Run `phone_shots_test.rb` with `SHOT_PREFIX=after` (Global Constraints); `after-dialog.png` must show the red title, the count line, the input and a disabled Finish now button inside 390 px; `after-login.png` the red Thai line. On the dev server, `/contests/50` (not running) must still show today's plain dialog.
- [ ] **Step 7: Model tests** in `test/models/contest_test.rb`:
  - `test "running_for_anyone? spans the earliest start offset to the longest extra time"` — contest_a `update_columns(start: 1.hour.from_now, stop: 3.hours.from_now)`, james row `start_offset_second: 7200` → true now; all offsets 0 → false; `start: 3.hours.ago, stop: 10.minutes.ago` with jack `extra_time_second: 1200` → true; extra 0 → false.
  - `test "running_for_anyone? is false without a start or a stop"` — `update_columns(stop: nil)` → false; `start: nil` → false.
  - `test "students_in_their_window counts enabled students whose own window contains now"` — `start: 3.hours.ago, stop: 10.minutes.ago`; james extra 1200, jack extra 0 → 1; the disabled fixture row with extra 1200 → still 1; mary (editor) extra 1200 → still 1.
- [ ] **Step 8: Integration tests** in `test/integration/contests_controller_test.rb`. Change `open_viva_in_contest_a` to `submitted_at: 30.minutes.ago`; add `def end_contest_a = contests(:contest_a).update_columns(start: 3.hours.ago, stop: 1.minute.ago)`; call it first in the existing page test, the "grades answered…" test and the "nothing open" test (they describe the after-the-bell button, whose text and behaviour are unchanged). New tests (contest_a fixture is running):
  - `test "while the contest runs the Finish dialog asks for the contest name"` — viva added, one open session; `get contest_path` → body matches `/is still running/` and `/&quot;confirm_text&quot;:&quot;contest_a&quot;/` and `assert_select "form[action='#{finish_open_vivas_contest_path(contests(:contest_a))}'] input[name=confirm_text]", 1`.
  - `test "finish_open_vivas refuses a running contest without the typed name and changes nothing"` — post without `confirm_text` → toast matches `/still running, so nothing was finished/`, session still `submitted?`, no audit row, no job enqueued. Same with `confirm_text: "Contest_A"`.
  - `test "finish_open_vivas runs on a running contest with the typed name and audits it"` — `params: {confirm_text: " contest_a "}` → `/Sent 1 session to grading/`, audit `object_changes['while_running'] == [nil, true]`.
- [ ] **Step 9: System test** `test/system/finish_open_vivas_confirm_test.rb`, `test "the running-contest dialog enables Finish only for the exact contest name"`: viva added + one answered session (copy the helpers), admin login, visit the Manage page, `click_on "Finish open vivas"`, `assert_selector ".modal.show", wait: 5`, `sleep 0.7`; inside the modal: Confirm (`[data-behavior=confirm-accept]`) `disabled`; `fill_in` the input with `Contest_a` → still disabled; with `contest_a ` → enabled; click it with `page.execute_script` (see `cafe-grader-system-test-recipes`); `assert_text "Sent 1 session to grading", wait: 10`. Save a screenshot of the open dialog for Task 5.
- [ ] **Step 10: Docs.** `doc/Viva-History.md` new top entry dated 2026-12-04, shape *Problem observed → Change → Outcome / status*, refs = this plan, the spec and the tests; status "in master, not yet merged to chula_cp or deployed". `doc/Viva-Exam.md:276`: after "Staff click it after the bell; nothing fires on its own." add that while the contest is still running for any student the button asks for the contest name and suggests ending the contest first (2026-12-04).
- [ ] **Step 11: Run** `bin/rails test test/models/contest_test.rb test/integration/contests_controller_test.rb` and `HEADLESS=1 bin/rails test test/system/finish_open_vivas_confirm_test.rb` → pass.

### Task 5: Before/after review page for the instructor

**Files:** none in the repo. Output in `~/cafe-grader/shots-2026-12-04/`.

- [ ] **Step 1:** Copy the before shots from `/tmp/claude-1002/s/203154558625/scratchpad/shots/` (`before-*`, `sweep-*`) and the after shots there.
- [ ] **Step 2:** Desktop regression shots at `W=1400` of `/contests/50`, `/contests/50/view`, `/user_admin`, `/problems`, `/grader_processes`; open the contest Users and Problems "⋯" menus in one shot each (Review Focus 3).
- [ ] **Step 3:** Build `review.html` from `~/cafe-grader/shot-tools/review-template.html`: one before/after pair per item (1 page width, 2 buttons, 3 problem order, 4 login, 5 dialog), plus the desktop row. Open it with `"/mnt/c/Program Files/Mozilla Firefox/firefox.exe" "$(wslpath -w ~/cafe-grader/shots-2026-12-04/review.html)"`.
- [ ] **Step 4:** Stop; wait for the instructor's approval or changes.

### Task 6: Full check and commits (after approval)

- [ ] **Step 1: Run** `bin/rails test` and `HEADLESS=1 bin/rails test test/system/` → all pass (rerun once if the shared test DB schema looks wrong).
- [ ] **Step 2: Commit in four slices** on master, explicit files, each adding its own `CHANGELOG.md` bullet under `[Unreleased]` right before its commit (cite the rev it will get: `hg log -r tip --template '{rev}'` + 1):
  1. Task 1 files — `### Changed`: contest, user and admin pages fit a phone screen; button rows wrap, wide tables scroll inside their card.
  2. Task 2 files — `### Fixed`: contest problem order on a phone: the expand control no longer starts a drag.
  3. Task 3 files — `### Fixed`: the login page says when the agreement box is unticked (phones showed nothing).
  4. Task 4 files + `doc/Viva-History.md` + `doc/Viva-Exam.md` — `### Changed`: "Finish open vivas" asks for the contest name while any student is still in their exam time.
- [ ] **Step 3: Clean up.** `kill $(cat tmp/pids/shot3000.pid)`; `bin/rails runner 'User.find_by(login: "shotadmin_tmp")&.destroy!'`.
- [ ] **Step 4:** Give the instructor the hg review commands (`hg log -r 'last(master, 6)'`, `hg diff -r <spec-commit>^ -r master --stat`).
