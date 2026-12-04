# Sandbox Network Gate Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A dataset can be marked "network" by an admin; its submissions run with isolate `--share-net` only on a judge host whose firewall rule (the gate) is proven to limit sandbox users to that host's address list.

**Architecture:** One boolean on `datasets`; one new engine module `SandboxNetwork` that reads the address list from `worker.yml`, builds the nftables ruleset, and proves the gate with a self-test; `Evaluator` asks it before adding `--share-net`. Root is needed once, by an operator, to install the ruleset that `engine:netgate` writes.

**Tech Stack:** Rails 8, minitest, isolate 2.1, nftables, systemd.

**Spec:** `docs/superpowers/specs/2026-12-02-sandbox-network-gate-design.md` (master rev 2343)

## Global Constraints

- Local VCS is Mercurial. Commit on `master` only, naming files explicitly: `hg commit <files> -m …`. Check `[ "$(hg log -r . --template '{activebookmark}')" = master ]` first.
- Order inside each task: implement, see it work, then write the tests (project preference; not test-first).
- No real host address in any file: examples use `192.0.2.10:443` and `192.0.2.11:8080`.
- Address list entries are IPv4 `ip:port`, TCP. A host name, an IPv6 address or a missing port is an error naming the entry.
- Default off everywhere: `network_access` false, list absent = no network dataset runs.
- The app never runs anything as root.
- User-facing change ⇒ `CHANGELOG.md` bullet under `[Unreleased]` in the same commit, citing the rev.
- After each task: `bin/rails test test/engine test/models test/controllers` passes; `bundle exec rubocop` clean on touched files.

## Review Focus

1. **A group editor saves other dataset settings on a network dataset** → the flag stays on (the parameter is dropped, never forced to false). Test in Task 1.
2. **A malformed list entry** (`db.example.org:5432`, `192.0.2.10`, `[2001:db8::1]:443`) → `engine:netgate` stops with a message naming the entry; a grader treats the gate as not proven and keeps grading other problems. Tests in Task 2 and Task 3.
3. **The self-test itself cannot run** (isolate fails, no `bash` in the box) → gate not proven, never "proven by default". Test in Task 3.
4. **A copy of a dataset or problem made by a non-admin** (clone, import of an export) → the copy has the flag off. Test in Task 1; the builder greps for every place a `Dataset` is duplicated (`.dup`, `deep_clone`, `ProblemImporter`).
5. **`worker.yml` list edited but the ruleset not reinstalled** → the self-test cannot see this (it only proves an unlisted address is refused); the symptom is refused connections in student runs. No code can check it without root: `engine:netgate` ends with a line saying the rule must be reinstalled after every list change, and Task 5's host check covers it once.

---

### Task 1: The dataset setting

**Files:**
- Create: `db/migrate/<timestamp>_add_network_access_to_datasets.rb`
- Modify: `app/models/dataset.rb` (the `audited only:` list), `app/controllers/datasets_controller.rb:236-240` (`dataset_params`), `app/views/datasets/_settings.html.haml`, `app/engine/option_const.rb` (`YAML_KEY`), `app/engine/problem_exporter.rb`, `app/engine/problem_importer.rb`, `CHANGELOG.md`
- Test: `test/controllers/datasets_controller_test.rb`, `test/engine/problem_round_trip_test.rb`

**Interfaces:**
- Produces: `Dataset#network_access` / `#network_access?` (boolean, default false). `OptionConst::YAML_KEY[:network_access] = :network_access`. `ProblemImporter` takes `allow_network_access:` (default false).

- [ ] **Step 1:** Migration: `add_column :datasets, :network_access, :boolean, null: false, default: false`. Run `bin/rails db:migrate`; `db/schema.rb` shows the column.
- [ ] **Step 2:** Add `network_access` to `Dataset`'s `audited only:` list.
- [ ] **Step 3:** `dataset_params`: build the permit list as today, and add `:network_access` only when `current_user.admin?`.
- [ ] **Step 4:** `_settings.html.haml`, after `initializer_filename`: for an admin, a checkbox `f.input :network_access` with label "Allow network access for submissions" and hint "Programs can reach only the addresses listed on the judge host."; for anyone else, when the flag is on, a read-only badge `%span.badge.text-bg-warning` with `<span class="mi">lan</span> network`. Load the page as admin and as a group editor and look at both.
- [ ] **Step 5:** Export writes `network_access: true` in the dataset options only when the flag is on. Import sets the flag from that key only when `allow_network_access:` is true; every caller of `ProblemImporter` that has a user passes `current_user.admin?`, callers without a user (rake, console) pass nothing.
- [ ] **Step 6:** Tests:
  - controller: admin `PATCH` with `network_access: '1'` → `dataset.reload.network_access?` true and one `AuditLog` row whose `object_changes` has `network_access`;
  - controller: group editor `PATCH` with `network_access: '1'` and a new `name` → name changed, flag still false;
  - controller: flag on, group editor `PATCH` with only `memory_limit` → flag still true (Review Focus 1);
  - round trip: export a network dataset, import with `allow_network_access: false` → false; with `true` → true (Review Focus 4).
- [ ] **Step 7:** `CHANGELOG.md` `### Added`: per-dataset "Allow network access" setting (admin only, audited); commit the files above.

### Task 2: Address list and ruleset

**Files:**
- Create: `app/engine/sandbox_network.rb`
- Modify: `config/worker.yml.SAMPLE`
- Test: `test/engine/sandbox_network_test.rb`

**Interfaces:**
- Produces (all module functions of `SandboxNetwork`):
  - `allow_list(conf = Rails.configuration.worker) -> Array<[String ip, Integer port]>` — from `conf.dig(:sandbox_network, :allow)`; `[]` when absent; raises `SandboxNetwork::BadEntry` (an `ArgumentError`) with the entry in the message. Validate the ip with `IPAddr` (`ipv4?`), port 1–65535.
  - `uid_range(config_path = '/usr/local/etc/isolate') -> Range` — `first_uid … first_uid + num_boxes − 1`; `60000..60999` when the file or a key is missing.
  - `ruleset(allow:, uids:) -> String` — exactly the text below for `allow: [['192.0.2.10', 443], ['192.0.2.11', 8080]], uids: 60000..60999`.

```
table inet cafe_sandbox
delete table inet cafe_sandbox
table inet cafe_sandbox {
  chain output {
    type filter hook output priority 0; policy accept;
    meta skuid 60000-60999 ip daddr 192.0.2.10 tcp dport 443 accept
    meta skuid 60000-60999 ip daddr 192.0.2.11 tcp dport 8080 accept
    meta skuid 60000-60999 reject
  }
}
```

- [ ] **Step 1:** Write the module.
- [ ] **Step 2:** `worker.yml.SAMPLE`: a commented block under `shared:` after `compiler_options`, in the file's own comment style, saying what the list is, that an absent list means no network dataset runs, and that `bin/rails engine:netgate` must be rerun and reinstalled after every change:
  ```yaml
  # sandbox_network:
  #   allow:
  #     - 192.0.2.10:443
  ```
- [ ] **Step 3:** Tests: the golden ruleset above, character for character; an empty list still yields the table with only the `reject` line; `allow_list` on an absent key → `[]`; each of `db.example.org:5432`, `192.0.2.10`, `[2001:db8::1]:443`, `192.0.2.10:70000` raises `BadEntry` whose message includes the entry (Review Focus 2); `uid_range` on a fixture file with `first_uid = 50000`, `num_boxes = 10` → `50000..50009`, on a missing path → `60000..60999`.
- [ ] **Step 4:** Commit (no CHANGELOG bullet yet; nothing user-visible).

### Task 3: The self-test and the run

**Files:**
- Modify: `app/engine/sandbox_network.rb`, `app/engine/evaluator.rb:47` and `:78-86`, `app/engine/grader.rb` (the start-up log lines near `:37`), `app/engine/lang_check.rb` (its call of `run_isolate_args` must keep working)
- Test: `test/engine/sandbox_network_test.rb`, `test/engine/isolate_options_test.rb`, `test/engine/evaluator_checker_flow_test.rb`

**Interfaces:**
- Consumes: Task 1 `Dataset#network_access?`; Task 2 `allow_list`.
- Produces:
  - `SandboxNetwork.probe(box_id:, isolate_cmd: Rails.configuration.worker[:isolate_path]) -> :refused | :connected | :error` — opens `TCPServer.new('127.0.0.1', 0)`, then in the given box runs `isolate --run -b <box> --share-net -w 5 -- /bin/bash -c 'exec 3<>/dev/tcp/127.0.0.1/<port>'` through `JudgeBase`-style `run_bounded` semantics (10 s bound). `:connected` when bash exits 0 **or** the server accepted a connection; `:refused` when bash exits non-zero with isolate status `RE` and nothing was accepted; `:error` for anything else (isolate failure, timeout, bash missing). The caller owns `--init`/`--cleanup` of the box.
  - `SandboxNetwork.gate_proven?(box_id:) -> Boolean` — false when `allow_list` is empty or raises `BadEntry`; otherwise `probe == :refused`. Memoized per process; `SandboxNetwork.reset!` clears it (tests).
  - `Evaluator#run_isolate_args(language_name, network: false)` — adds `--share-net` when `network` and the language's options do not already contain it.

- [ ] **Step 1:** Write `probe`, `gate_proven?`, `reset!`.
- [ ] **Step 2:** `Evaluator#execute`: `network =` the `network_access?` of the dataset the testcase belongs to. When `network` and not `SandboxNetwork.gate_proven?(box_id: @box_id)`, raise

  ```ruby
  GraderError.new("This judge host does not allow network access for submissions: " \
                  "worker.yml has no usable `sandbox_network: allow:` list or the firewall rule is not installed " \
                  "(bin/rails engine:netgate)",
                  submission_id: @sub.id,
                  message_for_user: "The grader is not set up for problems that need network access. Please tell the staff.")
  ```
  Otherwise pass `network:` to `run_isolate_args`. The compile step is untouched. Check whether `isolate --init` accepts or needs `--share-net` on isolate 2.1 (`isolate --help`); if it is a run-only option, add nothing to `setup_isolate` and say so in the commit message.
- [ ] **Step 3:** `Grader#initialize`: after the isolate-options log line, one more: `Sandbox network: <n> address(es) allowed, gate <proven|NOT proven|not configured>` (not configured = empty list, no probe run).
- [ ] **Step 4:** Try it on the dev machine with no gate installed: a dataset with the flag on gives the grader error above; a normal dataset grades as before; `bin/rails engine:langcheck ONLY=cpp,python` still passes.
- [ ] **Step 5:** Tests (stub `SandboxNetwork.probe`; no real isolate in the suite):
  - `gate_proven?` → false for an empty list without calling `probe`; false for `:connected`; false for `:error` (Review Focus 3); true for `:refused`; false when the list has a bad entry (Review Focus 2); the second call does not probe again;
  - `run_isolate_args('cpp')` has no `--share-net`; `run_isolate_args('cpp', network: true)` has it once; `run_isolate_args('postgres', network: true)` has it once;
  - evaluator flow: network dataset + gate not proven → `GraderError` with the user message above and no isolate run; network dataset + gate proven → the isolate args passed to `run_isolate` include `--share-net`; ordinary dataset → they do not, and `gate_proven?` is never asked.
- [ ] **Step 6:** `CHANGELOG.md` `### Added`: submissions of a network dataset run with network only on a judge host with a proven gate, otherwise a grader error that says so. Commit.

### Task 4: `engine:netgate`, langcheck line, docs

**Files:**
- Modify: `lib/tasks/engine.rake`, `app/engine/lang_check.rb`, `app/engine/sandbox_network.rb`, `doc/judge-worker-handoff-2026-10-04.md` (§7), `doc/decisions.md`, `CHANGELOG.md`
- Test: `test/engine/sandbox_network_test.rb`

**Interfaces:**
- Consumes: Task 2 `ruleset`, `uid_range`, `allow_list`; Task 3 `probe`.
- Produces: `SandboxNetwork.unit_file -> String` (below); `SandboxNetwork.postgres_endpoint -> [ip, port] | nil` from the connection settings `app/engine/compiler/postgres.rb` uses (nil when PostgreSQL is not configured or connects through a socket).

```
[Unit]
Description=cafe-grader sandbox network gate
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/cafe-sandbox.nft

[Install]
WantedBy=multi-user.target
```

- [ ] **Step 1:** `bin/rails engine:netgate` (desc: "Write the firewall rule that limits sandboxed programs to worker.yml `sandbox_network: allow:`. CHECK=1 tests the installed rule [BOX=99]"):
  - without `CHECK`: on `BadEntry`, print the message and `exit 1`. Otherwise write `tmp/netgate/cafe-sandbox.nft` (ruleset for `allow_list` plus `postgres_endpoint` when present, saying on stdout that it added it) and `tmp/netgate/cafe-sandbox-netgate.service`, print the ruleset, then print exactly these commands and the line "Rerun this task and these commands after every change of the list.":
    ```
    sudo install -m 644 tmp/netgate/cafe-sandbox.nft /etc/cafe-sandbox.nft
    sudo install -m 644 tmp/netgate/cafe-sandbox-netgate.service /etc/systemd/system/cafe-sandbox-netgate.service
    sudo systemctl daemon-reload
    sudo systemctl enable --now cafe-sandbox-netgate.service
    sudo systemctl restart cafe-sandbox-netgate.service
    bin/rails engine:netgate CHECK=1
    ```
  - with `CHECK=1`: init box `BOX` (default 99), `probe`, cleanup; print `gate proven`, `gate MISSING: a sandboxed program reached an address that is not on the list`, or `could not test: <reason>`; exit 0 only for proven.
- [ ] **Step 2:** `engine:langcheck` prints one closing line with the same three-way result when the list is non-empty, and `sandbox network: not configured` when it is empty; it does not change langcheck's exit code.
- [ ] **Step 3:** Docs: a `doc/decisions.md` entry dated 2026-12-02 (why per-worker list, why addresses only, why PostgreSQL keeps its built-in network), pointing to the spec; in the handoff §7 round-2 verification message, add "and fold `docs/superpowers/specs/2026-12-02-sandbox-network-gate-design.md` §4.5 into revision 3".
- [ ] **Step 4:** Tests: `unit_file` golden text; the rake task's file-writing logic through a `SandboxNetwork.write_install_files(dir) -> [paths]` helper on a tmp dir (two files, ruleset equals `ruleset(...)`); `postgres_endpoint` nil when unconfigured.
- [ ] **Step 5:** `CHANGELOG.md` `### Added`: `engine:netgate` and the `sandbox_network:` block of `worker.yml` (operator-facing setup). Commit.

### Task 5: Proof on a real host (manual, one sudo session)

No code. Run on the dev machine (WSL2 has `nft`), with the operator at the keyboard for the sudo commands; record the output in the commit message of the last task or a ledger line in the plan file.

- [ ] **Step 1:** Put `192.0.2.10:443` and the address and port of a small listener you control (for example `python3 -m http.server 8099` on `127.0.0.1`) in `worker.yml`; run `bin/rails engine:netgate`; run the printed sudo commands.
- [ ] **Step 2:** `bin/rails engine:netgate CHECK=1` → `gate proven`.
- [ ] **Step 3:** In a spare box with `--share-net`: a connection to the listed listener succeeds; a connection to an unlisted port on `127.0.0.1` is refused; an outside address (`1.1.1.1:443`) is refused.
- [ ] **Step 4:** Grade one submission of a dataset with the flag on whose program fetches from the listed listener → passes; remove the listener's entry, rerun `engine:netgate` and its sudo commands, restart the grader, rejudge → the run fails on connect (Review Focus 5).
- [ ] **Step 5:** `sudo systemctl disable --now cafe-sandbox-netgate.service && sudo nft delete table inet cafe_sandbox`, then `CHECK=1` → `gate MISSING`, and the same submission → the grader error of Task 3.
- [ ] **Step 6:** `nft -f` accepts the file; `sudo nft list table inet cafe_sandbox` shows the rules; a second `systemctl restart` replaces the table; a deliberately broken file fails and leaves the old table.
- [ ] **Step 7:** From a `--share-net` box: an unlisted 127.0.0.1 port gives exactly bash's "Connection refused" plus isolate's "Exited with error status 1"; IPv6 (`::1` listener) is refused; a UDP DNS query is refused.
- [ ] **Step 8:** `CHECK=1` with `BOX` near the top of the uid range.
- [ ] **Step 9:** After a reboot the unit loads before graders start.
- [ ] **Step 10:** If `nftables.service`, firewalld, ufw or docker is present: restart it; does `inet cafe_sandbox` survive? (With `PartOf=` ours restarts with nftables.service.)
- [ ] **Step 11:** `sudo ss -xlp | grep -F ' @'` — judge whether any listed abstract socket is sensitive.
- [ ] **Step 12:** Does `isolate --init` on a box in use by another process fail or clobber it?
- [ ] **Step 13:** With `postgres: true` a PostgreSQL submission grades; without it, it fails as the notice says.
- [ ] **Step 14:** `num_boxes` > 1184 would overlap systemd's DynamicUser range (61184–65519) — check isolate's config.

## Out of this plan

Upgrading the patched host (spec §6) and writing pool-spec revision 3 are separate pieces of work; this plan only leaves the pointer in the handoff.

## Rulings during execution

- `DATASET_OPTION_FIELDS` carries the flag for export and import, instead of a `YAML_KEY` entry.
- `:refused` needs bash's "Connection refused" as well as isolate's exit 1; other failures are "could not test".
- PostgreSQL's 127.0.0.1:5432 is an opt-in (`sandbox_network: postgres: true`), not added automatically.
- A proven result is reused for 60 s (`:refused` only) instead of once per process.
- The unit file gains `After=` and `PartOf=nftables.service`.
- API parity added: the dataset API returns `network_access` and accepts it from an admin only.
- The smoke picker (`engine:smoke SUB=auto`) skips submissions whose dataset has network access.
