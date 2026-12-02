# Flow 1 test harness

A small, dependency-free test runner for Scenario 1 (flow 1). No test framework —
just Bash. It drives a set of individual scripts, in order, and reports pass/fail
per step.

The steps mirror the case sheet: a **setup** phase (Prereq / Oprettelse) and an
ordered **test** phase (Sekvens), plus a **reset** phase that makes the suite
re-runnable.

## Contract

Each step is a script under `scripts/`. The runner's only contract with a script:

- **exit 0 = pass, non-zero = fail.**
- Detailed output and errors go in the script's **own log**, not to the runner.
  The runner exports `LOG_DIR` and `RUN_ID`; write your log under `$LOG_DIR`.

This keeps the runner simple: it decides pass/fail from the exit code and leaves
the "why" to each script's log.

## Layout

```
flow1-test-harness/
├── run.sh         # the runner
├── manifest.txt   # the ordered list of steps (edit this to add/change steps)
├── scripts/       # the individual step scripts (stubs for now)
└── logs/          # per-run logs (git-ignored)
```

## Running

```bash
./run.sh              # reset -> setup -> test   (full run)
./run.sh --no-reset   # skip the reset phase
./run.sh --only test  # run one phase only (reset | setup | test)
./run.sh --keep-going # don't abort the run if reset/setup fails
./run.sh --list       # print the planned steps and exit
./run.sh --help
```

Exit code is `0` if every step passed, `1` if any failed. The summary lists the
failed steps and the log directory for the run (`logs/<timestamp>/`), where each
step's captured output is in `<step-name>.out`.

A broken **reset** or **setup** step aborts before the test phase (you can't trust
test results on a broken environment). Use `--keep-going` to override.

## The manifest

`manifest.txt` is the source of truth for *what runs and in what order*. One row
per step, pipe-separated, columns matching the case sheet:

```
phase | system | name | script | args
```

- `phase` — `reset` | `setup` | `test` (executed in that order)
- `system` — `CLUSTER1` | `AUDITCLUSTER` | `-` (informational; mirrors the case's System column)
- `name` — short id, also the per-step log filename
- `script` — file under `scripts/`
- `args` — passed through verbatim to the script (may be empty)

Add, remove, or reorder steps by editing this file — no change to `run.sh` needed.

## Re-runnability (idempotency)

AC: *the test can be run several times in a row without errors.* That is handled
by the **reset** phase, which runs first by default and purges the previous run's
state so the next run starts clean.

> **Important:** for this to actually hold, `scripts/reset_environment.sh` must
> really purge — at minimum the ElasticSearch test indices for kunde 1+2, the
> Kafka test topic (or its consumer offsets), and any Kibana test users created
> during setup. The current file is a stub; wire in the real teardown.
>
> Each script also receives `RUN_ID` (a timestamp), so scripts may namespace the
> resources they create per run instead of (or in addition to) resetting.

## Status

The `scripts/*.sh` files are **stubs** that log and exit 0, so the harness runs
green out of the box and demonstrates the flow. Replace each with the real
implementation as it's written; the runner and manifest don't change.
