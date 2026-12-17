#!/usr/bin/env bash
# Test: send kundedata directly to Elasticsearch (no Kafka) for the given --customers
#
# Contract: exit 0 = pass, non-zero = fail.
# Write ALL detailed output and errors to $LOG below — the runner only reads
# your exit code. Env provided by the runner: LOG_DIR, RUN_ID.
set -o pipefail

LOG="${LOG_DIR:-./logs}/$(basename "${0%.sh}").log"
mkdir -p "$(dirname "$LOG")"

{
  echo "=== $(date +%FT%T) :: $(basename "$0") :: run ${RUN_ID:-adhoc} ==="
  echo "args: $*"
  echo "STUB — replace with the real implementation."
} >> "$LOG" 2>&1

# TODO: real check here. Exit non-zero on failure.
exit 0
