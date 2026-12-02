# Sandbox network gate — design, 2026-12-02

Status: draft for dae's approval. Small change; ships on the legacy worker
first, then the judge worker pool spec
(`2026-10-04-judge-worker-pool-design.md`) adopts it in revision 3.

Implemented 2026-12-02, master revs 2345–2350; differences from the approved
draft are folded in below.

## 1. Why

One deployment grades problems whose submissions must talk to a service on
another host (the student's program connects out, helped by a manager file
of the problem). It works there through an uncommitted patch that adds
isolate's `--share-net` to every run. Three things are wrong with that:

1. every submission on that host gets network, not only the problems that
   need it;
2. a program with `--share-net` can reach anything the judge host can reach;
3. the decision lives in a hand edit of the engine, so the host cannot take
   a normal deploy, and the pool worker would not reproduce it.

**Terms.** *Network dataset*: a dataset whose submissions run with network.
*Address list*: the `ip:port` pairs a worker lets sandboxed programs reach.
*Gate*: the firewall rule on a worker that enforces the address list.

## 2. Goals, non-goals

Goals: (a) network is on per dataset, off by default; (b) only an admin
turns it on, and the change is in the audit log; (c) a sandboxed program
reaches only the worker's address list; (d) a worker without a proven gate
never runs a network dataset; (e) no step of grading needs root.

Non-goals: an address list per problem (approach C); host names in the
list (addresses only, no DNS from the sandbox); IPv6 (dropped for sandbox
users); network for checkers and initializers beyond what PostgreSQL
datasets already have.

Anti-goal: a dataset setting that silently does nothing on a host without
the gate, or a gate that silently is not installed.

## 3. Approaches

- **A. Switch only** — dataset setting, destinations unrestricted. Answers
  "which problems" and "who", not "which addresses".
- **B. Switch + address list on the worker** — chosen (dae, 2026-12-02).
  The rule is installed once by root; the list is per worker, so every
  network dataset on a worker can reach every listed address.
- **C. Address list per problem** — exact, but needs a root helper changing
  firewall rules on every run: a new privileged part in the grading path.

## 4. Design

### 4.1 The dataset setting
- `datasets.network_access` boolean, not null, default false; added to
  `Dataset`'s `audited only:` list.
- Only an admin may change it: the dataset form shows the checkbox to
  admins and the controller drops the parameter for anyone else (dropped,
  never forced off). A problem import by a non-admin gives a new dataset the
  flag off; an import into an existing dataset keeps that dataset's flag
  (dropped, not forced); export carries it. The API follows the same
  admin-only rule and returns the field.
- Dataset Settings tab, admins only:

  ```
  [ ] Allow network access for submissions
      Programs can make TCP/IP connections only to the addresses listed on the judge host.
  ```
  A read-only "network" badge in the Settings tab for group editors.

### 4.2 The worker's address list
`worker.yml` (the pool agent's `agent.yml` takes the same block, replacing
the spec's `allow_share_net`):

```yaml
sandbox_network:
  allow:
    - 192.0.2.10:443        # ip:port, TCP
```

Absent or empty = this worker runs no network dataset. The block also has
the optional `postgres: true`, which adds 127.0.0.1:5432 to the rule; it is
opt-in because the judge host's local PostgreSQL holds the testcase tables,
so always opening it would let every network program reach them. It does not
make a gate proven by itself.

### 4.3 The gate
- One nftables table (`inet cafe_sandbox`, output hook): packets whose
  sending user id is an isolate box user (`first_uid` … `first_uid +
  num_boxes − 1` from isolate's config; 60000–60999 by default) are
  accepted to the listed `ip:port` pairs and rejected otherwise. Verified
  2026-12-02: a program run with `--share-net` on isolate 2.1 runs as user
  id 60000 + box id. That the rule matches it is proven by the self-test
  below, not assumed.
- `bin/rails engine:netgate` prints the ruleset built from `worker.yml` and
  the two commands that install it and make it survive a reboot. An
  operator runs those with sudo once, and again after changing the list.
  The app never runs as root.
- **Self-test** (the module `SandboxNetwork`; run at grader start, before a
  network evaluation, by `engine:netgate CHECK=1`, and by
  `engine:langcheck`): the grader listens on a random loopback port that is
  not on the list, and a program in a spare box with `--share-net` tries to
  connect. "Proven" means the sandboxed program exits 1 with isolate's
  "Exited with error status" and bash's "Connection refused" (`LC_ALL=C`)
  and nothing was accepted; anything else is "could not test", never
  proven. A connection made = gate missing. A proven result is reused for at
  most 60 s; any other result is never reused, so a rule that vanishes
  later (an `nftables.service` restart) is noticed within a minute.
- `engine:netgate` writes two files under `tmp/netgate/` (the rule and a
  systemd unit, ordered after and part of `nftables.service`) and prints six
  commands (two `install`, `daemon-reload`, `enable --now`, `restart`, and
  `CHECK=1`).
- **What the gate does not cover.** `--share-net` shares the host's network
  namespace. The rule filters TCP/IP only: abstract-namespace Unix sockets
  of host daemons stay reachable and `/proc/net` and netlink show the host's
  connection tables (already true for PostgreSQL datasets). The operator
  checks `sudo ss -xlp | grep -F ' @'` once. A `--share-net` in
  `worker.yml` `isolate_options:` bypasses the gate; a warning is logged.
- **Every host needs it.** The legacy job queue does not route by host, so
  every judge host serving a database with network datasets needs the gate,
  or those submissions get the grader error there (until the pool worker's
  `requires: net`).
- A box started without `--share-net` has no network at all, as today; the
  gate only matters for boxes started with it.

### 4.4 Running a submission
- Run phase of a network dataset: `--share-net` is added to the isolate
  run options. Never at compile. `--share-net` is a run-only isolate option:
  nothing is needed at `--init`.
- Legacy worker, network dataset, list empty or gate not proven: grader
  error on the submission, the shape of the no-compiler error of rev 2283.
  The operator text is "This judge host does not allow network access for
  submissions: worker.yml has no usable `sandbox_network: allow:` list or the
  firewall rule is not installed (bin/rails engine:netgate)"; the student
  sees "The grader is not set up for problems that need network access.
  Please tell the staff."
- PostgreSQL language keeps its built-in `--share-net` whatever the dataset
  setting says, as today. Once a host installs the gate its connection
  (127.0.0.1:5432) is accepted only on a host that sets the opt-in
  `sandbox_network: postgres: true`; `engine:netgate` says which case it is.
  A host with no gate runs PostgreSQL datasets exactly as today.

### 4.5 Pool spec, revision 3
- §6.3: `requires` gains `net` exactly when `dataset.network_access`.
- §9.6: a worker reports `net` only when its list is non-empty and the
  self-test passed at start; `cafe-judge check` runs the self-test.
  (Revision 3 of the pool spec goes further: the agent tests again before
  a network run, within 60 s as the legacy evaluator does, and a failure
  there drops the capability instead of pausing the worker.)
- §9.7: `sandbox_network.allow` replaces `allow_share_net`.
- §10: checkers and initializers stay without network (PostgreSQL
  initializer excepted, through the same gate).

## 5. Tests
- Model/controller: non-admin cannot set the flag; audit row written;
  import/export round trip.
- Engine: run options contain `--share-net` only for a network dataset at
  run phase; the refusal error when the gate is not proven.
- Ruleset generator: golden text for a list of two addresses.
- On a real host (manual, needs sudo once): self-test passes; a program
  reaches a listed address and is refused on an unlisted one.

## 6. Rollout
Legacy worker first, as one release on `master`. Then the patched host
drops its hand edit: upgrade, install the gate, set the flag on its network
datasets, regrade a sample of past submissions and compare.

## 7. Left to the builder
Exact nftables syntax and persistence mechanism per distro; badge wording.
