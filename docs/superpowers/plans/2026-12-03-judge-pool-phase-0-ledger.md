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

| language | datasets | submissions | not covered here | why |
|---|---|---|---|---|

Per evaluation type (`baseline-checkers.json`):

| evaluation type | datasets | submissions | not covered here | why |
|---|---|---|---|---|

## Noise floor

Benign count of the baseline compared with itself on the same machine:

## Replay after each task

| task | rev | exact | benign | mismatch | structural | errored |
|---|---|---|---|---|---|---|
