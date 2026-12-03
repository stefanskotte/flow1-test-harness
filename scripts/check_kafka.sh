#!/usr/bin/env bash
# Test: verify that customers cannot read or write each other's Kafka topics.
#
# How: Kafka has no impersonation (no run_as like ElasticSearch), and access is
# decided by ACLs on the principal that logs in. So this check logs in *as each
# customer's own principal*, with that customer's credentials, and tries what the
# customer could try. It uses kcat (https://github.com/edenhill/kcat).
#
# Checks, for every customer A (logged in as A):
#   login           A can connect and fetch metadata
#   own-topic       A's topic is in A's topic list
#   own-data        A can read at least one message from its own topic
#   no-other-topic  no other customer's topic is in A's topic list
# and for every other customer B:
#   read            reading B's topic is refused ("Topic authorization failed")
#                   and returns no messages
#   write           writing to B's topic is refused ("Topic authorization failed")
#
# Usage:   check_kafka.sh --customers 1,2
#
# Config: env vars, or a .env file in the harness root (git-ignored, see .env.example)
#   KAFKA_BROKERS             e.g. kafka1.example:9093,kafka2.example:9093
#   CUSTOMER_<n>_KAFKA_CONFIG librdkafka properties file with customer n's login
#                             (relative paths are relative to the harness root)
#   CUSTOMER_<n>_TOPIC        customer n's topic, e.g. CUSTOMER_1_TOPIC=kunde1-data
#   KCAT                      optional: kcat command (default: kcat)
#   KAFKA_TIMEOUT             optional: seconds before a kcat call is abandoned (default 30)
#
# ---- Setting up the logins (once) -------------------------------------------
# There is no runner user for Kafka. Instead:
#
# 1. Use each customer's *real* principal: the same user / certificate the
#    customer's producers and consumers use, so the test checks the ACLs that
#    actually apply. A separate test principal would only test a copy of them.
#
# 2. Write one librdkafka properties file per customer under secrets/ (git-ignored),
#    and point CUSTOMER_<n>_KAFKA_CONFIG at it. Examples:
#
#      # SASL/SCRAM over TLS               # mutual TLS (client certificate)
#      security.protocol=SASL_SSL          security.protocol=SSL
#      sasl.mechanisms=SCRAM-SHA-512       ssl.ca.location=secrets/ca.crt
#      sasl.username=kunde1                ssl.certificate.location=secrets/kunde1.crt
#      sasl.password=...                   ssl.key.location=secrets/kunde1.key
#      ssl.ca.location=secrets/ca.crt
#
# 3. Each customer's principal needs Describe + Read on its own topic, and the topic
#    must hold at least one message, otherwise 'own-data' fails (by design: a
#    customer that can read nothing proves nothing). The mock/send steps provide it.
#
# 4. Install kcat (macOS: brew install kcat; Debian/Ubuntu: apt install kcat).
#
# Note: if segregation is broken, the 'write' check really writes one message,
# {"segregation_test": "<RUN_ID>"}, into the other customer's topic.
#
# Contract: exit 0 = all checks passed, 1 = a check failed, 2 = bad config.
set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$HERE/.env" ]]; then set -a; source "$HERE/.env"; set +a; fi

LOG="${LOG_DIR:-$HERE/logs}/$(basename "${0%.sh}").log"
mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1
echo "=== $(date +%FT%T) :: $(basename "$0") :: run ${RUN_ID:-adhoc} :: args: $* ==="

# ---- arguments and config ---------------------------------------------------
CUSTOMERS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --customers) CUSTOMERS="${2:-}"; shift ;;
    *) echo "unknown option: $1"; exit 2 ;;
  esac
  shift
done
IFS=',' read -r -a IDS <<< "$CUSTOMERS"
if [[ ${#IDS[@]} -lt 2 ]]; then
  echo "need at least two customers, e.g. --customers 1,2"; exit 2
fi

KCAT="${KCAT:-kcat}"
KAFKA_TIMEOUT="${KAFKA_TIMEOUT:-30}"
command -v "$KCAT" >/dev/null || { echo "kcat is required (or set KCAT)"; exit 2; }
command -v jq      >/dev/null || { echo "jq is required"; exit 2; }

missing=0
[[ -n "${KAFKA_BROKERS:-}" ]] || { echo "missing config: KAFKA_BROKERS"; missing=1; }
for id in "${IDS[@]}"; do
  for v in "CUSTOMER_${id}_KAFKA_CONFIG" "CUSTOMER_${id}_TOPIC"; do
    [[ -n "${!v:-}" ]] || { echo "missing config: $v"; missing=1; }
  done
done
[[ $missing -eq 0 ]] || exit 2

topic_of()  { local v="CUSTOMER_${1}_TOPIC"; printf '%s' "${!v}"; }
config_of() {
  local v="CUSTOMER_${1}_KAFKA_CONFIG" f
  f="${!v}"; [[ "$f" == /* ]] || f="$HERE/$f"
  printf '%s' "$f"
}
for id in "${IDS[@]}"; do
  [[ -f "$(config_of "$id")" ]] || { echo "config file not found: $(config_of "$id")"; exit 2; }
done

# ---- helpers ----------------------------------------------------------------
OUT="$(mktemp)"; ERR="$(mktemp)"
trap 'rm -f "$OUT" "$ERR" "$OUT.msg"' EXIT

# k <customer> [kcat args...]
# Runs kcat logged in as <customer>, with a time limit. Sets $RC; stdout (messages,
# metadata) is in $OUT and stderr (errors) in $ERR.
k() {
  local id="$1"; shift
  "$KCAT" -b "$KAFKA_BROKERS" -F "$(config_of "$id")" "$@" > "$OUT" 2> "$ERR" &
  local pid=$!
  ( sleep "$KAFKA_TIMEOUT"; kill "$pid" 2>/dev/null ) &
  local watcher=$!
  wait "$pid"; RC=$?
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
}

denied() { grep -qi 'authorization failed' "$ERR"; }

FAILED=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1  (rc $RC) $(head -c 300 "$ERR")"; FAILED=1; }

for id in "${IDS[@]}"; do
  echo "customer $id: topic=$(topic_of "$id") config=$(config_of "$id")"
done
echo

# ---- the checks -------------------------------------------------------------
for a in "${IDS[@]}"; do
  ta="$(topic_of "$a")"

  # login: A can connect and fetch metadata. If not, nothing below means anything.
  k "$a" -L -J
  if [[ $RC -eq 0 ]] && jq -e .topics "$OUT" >/dev/null 2>&1; then
    pass "$a  login           connected"
  else
    fail "$a  login           could not connect as customer $a"
    continue
  fi

  # own-topic / no-other-topic: the topics A is allowed to see.
  topics=" $(jq -r '[.topics[].topic] | join(" ")' "$OUT") "
  if [[ "$topics" == *" $ta "* ]]; then pass "$a  own-topic       $ta"
  else                                  fail "$a  own-topic       $ta not in A's topic list"; fi
  others=""
  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    [[ "$topics" == *" $(topic_of "$b") "* ]] && others+="$(topic_of "$b") "
  done
  if [[ -z "$others" ]]; then pass "$a  no-other-topic  no other customer's topic visible"
  else                        fail "$a  no-other-topic  can see: $others"; fi

  # own-data: A must be able to read its own topic, otherwise "reads nothing"
  # would pass every check below.
  k "$a" -C -t "$ta" -o beginning -e -c 1
  n="$(grep -c . "$OUT")"
  if [[ $RC -eq 0 && $n -gt 0 ]]; then pass "$a  own-data        read a message from $ta"
  else                                 fail "$a  own-data        expected a message in $ta"; fi

  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    tb="$(topic_of "$b")"
    label="$a->$b"

    # read: reading B's topic must be refused, and nothing may come back.
    k "$a" -C -t "$tb" -o beginning -e -c 5
    n="$(grep -c . "$OUT")"
    if [[ $n -eq 0 ]] && denied; then pass "$label  read            $tb denied"
    else                              fail "$label  read            $tb returned $n messages"; fi

    # write: writing to B's topic must be refused.
    jq -nc --arg run "${RUN_ID:-adhoc}" '{segregation_test:$run}' > "$OUT.msg"
    k "$a" -P -t "$tb" "$OUT.msg"
    rm -f "$OUT.msg"
    if denied; then pass "$label  write           $tb denied"
    else            fail "$label  write           $tb accepted a message"; fi
  done
done

echo
if [[ $FAILED -eq 0 ]]; then echo "RESULT: all checks passed"; else echo "RESULT: one or more checks FAILED"; fi
exit $FAILED
