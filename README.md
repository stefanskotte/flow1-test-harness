# E2E test harness

A small, dependency-free Bash test runner for the logging platform's end-to-end
test. It runs the steps listed in `manifest.txt` in order and reports pass/fail
per step and overall.

The test sends customer data for customer 1+2 to CLUSTER1, both via Kafka ->
Logstash and directly to Elasticsearch, and checks the data and the
segregation between the customers in Kafka, Elasticsearch and Kibana. Audit
data goes to AUDITCLUSTER and is checked there.

## Contract

Each step is a script under `scripts/`. The runner's only contract with a script:

- **exit 0 = success, 1 = failure, 2 = error** (bad config, missing tool,
  the check could not run).
- Whether that counts as a pass depends on the step's `expect` column
  (see The manifest): by default a step must succeed.
- Detailed output goes in the script's own log under `$LOG_DIR`.

The runner exports to every script:

- `RUN_ID` — timestamp of the run (use it to tag test data)
- `LOG_DIR` — the log directory for this run

## Layout

```
.
├── run.sh            # the runner
├── manifest.txt      # the ordered list of steps
├── scripts/          # the step scripts
├── .env.example      # config template; copy to .env (git-ignored)
├── secrets/          # per-customer Kafka logins etc. (git-ignored)
└── logs/             # per-run logs (git-ignored)
```

## Configuration

Copy `.env.example` to `.env` and fill it in. The scripts read it from the
harness root; it holds the Elasticsearch/Kibana URLs, the runner user, and per
customer the user, index pattern, Kibana space, Kafka login file and topic.
Each check script documents its own setup (runner role, run_as, Kafka
properties files) in its header.

Tools needed on the machine that runs the harness: `bash`, `curl`, `jq`, and
`kcat` for the Kafka check.

## Running

```bash
./run.sh                   # reset -> setup -> test   (full run)
./run.sh --no-reset        # skip the reset phase
./run.sh --only test       # run one phase only (reset | setup | test)
./run.sh --keep-going      # don't stop if reset/setup fails
./run.sh --list            # print the planned steps and exit
./run.sh --help
```

Exit code is `0` if every step passed, `1` if any failed, `2` for bad input
(e.g. a broken manifest). The summary lists the failed steps and the log
directory: `logs/<timestamp>/<step>.out`.

If a **reset** or **setup** step fails, the run stops before the test phase
(test results on a broken environment can't be trusted). Use `--keep-going`
to override.

## The manifest

`manifest.txt` lists the steps, one per row, pipe-separated:

```
phase | system | name | script | args | expect
```

- `phase` — `reset` | `setup` | `test` (executed in that order)
- `system` — `CLUSTER1` | `AUDITCLUSTER` | `-` (informational; mirrors the case sheet)
- `name` — short unique id, also the per-step log filename
- `script` — a file name means a file in `scripts/`; anything with a `/` is used
  as given: absolute (e.g. `/usr/bin/false`) or relative to the harness folder
- `args` — passed through verbatim (may be empty)
- `expect` — optional. `true` (default) = the script must succeed.
  `false` = negative test: the script must fail (non-zero exit) for the step
  to pass, e.g. checking that customer 1 *cannot* read customer 2's data. If
  the script succeeds instead, the step fails. Leave the column out for normal
  steps. Any value other than true/false stops the run with exit code 2.
  Exit 2 from a script is never a pass, not even with `false`: a check that
  could not run proves nothing.

Only use `false` with a script whose exit 1 means exactly the thing you expect
to fail, and which exits 2 for everything else (system unreachable, login
failed, missing data). Otherwise an outage would show up as a passing negative
test. Example, with a hypothetical script that exits 1 only when the broker
refuses the write:

```
test | CLUSTER1 | kunde1-cannot-write-kunde2 | write_topic.sh | --as 1 --topic kunde2-data | false
```

Do **not** use `false` with the `check_*_segregation.sh` / `check_kafka.sh`
scripts: they already pass when access is refused, and their exit 1 means
"a leak was found".

Steps are added, removed or reordered by editing the manifest; `run.sh`
doesn't change. Step names must be unique (the runner stops if one repeats).

## Re-runnability

The test must be runnable several times in a row without errors. The run
starts with a **reset** step that cleans up the previous run.

> For this to hold, `scripts/reset_environment.sh` must really purge — the
> ES test indices for the test customers, Kafka test data and any Kibana
> users / index patterns created during setup.
>
> Empty the customers' Kafka topics rather than deleting them: `check_kafka.sh`
> needs each topic to exist (empty is fine). Also remove what the segregation
> checks leave behind when they find a leak: ES documents and Kibana data views
> marked `segregation_test`.

## Status

Implemented: `check_es_segregation.sh`, `check_kibana_segregation.sh` and
`check_kafka.sh`. Each tests both directions for every pair of customers
(customer A sees its own data, and is refused customer B's), so they run with
`expect` left at true. They exit 0 when segregation holds, 1 when they find a
leak, and 2 when they could not test (bad config, system unreachable, login
failed, missing test data).

The other `scripts/*.sh` files are still **stubs** that log and exit 0.
Replace each with the real implementation; the runner and manifests don't
change unless a script's arguments do.
