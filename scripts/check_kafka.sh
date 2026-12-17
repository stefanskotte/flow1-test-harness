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
#   own-read        A is allowed to read its own topic (it may be empty)
#   no-other-topic  no other customer's topic is in A's topic list
# and for every other customer B:
#   read            reading B's topic is refused ("Topic authorization failed")
#                   and returns no messages. Being *allowed* to read B's topic is
#                   a leak even if the topic happens to be empty.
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
#    must exist (it may be empty), otherwise 'own-read' cannot run (by design: a
#    customer that is refused everything proves nothing). The reset step must
#    therefore empty the topics, not delete them.
#
# 4. Install kcat (macOS: brew install kcat; Debian/Ubuntu: apt install kcat).
#
# Note: if segregation is broken, the 'write' check really writes one message,
# {"segregation_test": "<RUN_ID>"}, into the other customer's topic.
#
# Contract:
#   exit 0 = all checks passed
#   exit 1 = a leak: access that should be refused was allowed
#   exit 2 = the check could not run, so it proves nothing (bad config, Kafka
#            unreachable, login failed, kcat timed out, unexpected answer)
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
  if [[ $RC -eq 143 ]]; then   # killed by the watcher
    echo "ERROR kcat gave no answer within ${KAFKA_TIMEOUT}s (kcat $*)"; exit 2
  fi
}

denied() { grep -qi 'authorization failed' "$ERR"; }

# pass = as expected; fail = a leak (exit 1); error = could not test (exit 2)
FAILED=0; ERRORED=0
pass()  { echo "PASS  $1"; }
fail()  { echo "FAIL  $1  (rc $RC) $(head -c 300 "$ERR")"; FAILED=1; }
error() { echo "ERROR $1  (rc $RC) $(head -c 300 "$ERR")"; ERRORED=1; }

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
    error "$a  login           could not connect as customer $a"
    continue
  fi

  # own-topic / no-other-topic: the topics A is allowed to see.
  topics=" $(jq -r '[.topics[].topic] | join(" ")' "$OUT") "
  if [[ "$topics" == *" $ta "* ]]; then pass  "$a  own-topic       $ta"
  else                                  error "$a  own-topic       $ta not in A's topic list"; fi
  others=""
  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    [[ "$topics" == *" $(topic_of "$b") "* ]] && others+="$(topic_of "$b") "
  done
  if [[ -z "$others" ]]; then pass "$a  no-other-topic  no other customer's topic visible"
  else                        fail "$a  no-other-topic  can see: $others"; fi

  # own-read: A must be allowed to read its own topic (empty is fine), otherwise
  # a customer that is refused everything would pass every check below.
  k "$a" -C -t "$ta" -o beginning -e -c 1
  n="$(grep -c . "$OUT")"
  if [[ $RC -eq 0 ]] && ! denied; then pass  "$a  own-read        can read $ta ($n message(s) sampled)"
  else                                 error "$a  own-read        cannot read own topic $ta"; fi

  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    tb="$(topic_of "$b")"
    label="$a->$b"

    # read: reading B's topic must be refused, and nothing may come back.
    k "$a" -C -t "$tb" -o beginning -e -c 5
    n="$(grep -c . "$OUT")"
    if   [[ $n -gt 0 ]]; then fail  "$label  read            $tb returned $n messages"
    elif denied;         then pass  "$label  read            $tb denied"
    elif [[ $RC -eq 0 ]]; then fail  "$label  read            $tb is readable (it is just empty)"
    else                      error "$label  read            unexpected answer"; fi

    # write: writing to B's topic must be refused.
    jq -nc --arg run "${RUN_ID:-adhoc}" '{segregation_test:$run}' > "$OUT.msg"
    k "$a" -P -t "$tb" "$OUT.msg"
    rm -f "$OUT.msg"
    if   denied;          then pass  "$label  write           $tb denied"
    elif [[ $RC -eq 0 ]]; then fail  "$label  write           $tb accepted a message"
    else                       error "$label  write           unexpected answer"; fi
  done
done

echo
if   [[ $FAILED -eq 1 ]];  then echo "RESULT: LEAK FOUND (exit 1)"; exit 1
elif [[ $ERRORED -eq 1 ]]; then echo "RESULT: could not test everything (exit 2)"; exit 2
else                            echo "RESULT: all checks passed"; exit 0; fi
