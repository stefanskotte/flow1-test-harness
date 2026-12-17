#!/usr/bin/env bash
# Test: verify that customers cannot see each other's data in ElasticSearch (9.x).
#
# How: every request is sent *as the customer*, using ElasticSearch's run_as
# impersonation (header `es-security-runas-user`). The request then runs with
# exactly that customer's permissions. The runner user only needs the run_as
# privilege and no index access, so nothing a check sees can come from the
# runner's own rights.
#
# Checks, for every customer A:
#   auth            requests really run as A               (_security/_authenticate)
#   own-data        A can see its own data                  (_count > 0)
#   only-own        every index A can see belongs to A      (search *, terms on _index)
# and for every other customer B:
#   search-direct   searching B's index by name is denied   (403)
#   search-pattern  a wildcard over B's indices finds nothing
#                   (ES silently skips unauthorised indices in a wildcard, so this
#                    is 200 with 0 hits rather than 403)
#   esql            ES|QL "FROM <B's pattern>" returns no rows
#   write           writing a document into B's index is denied (403)
#
# Usage:   check_es_segregation.sh --customers 1,2
#
# Config: env vars, or a .env file in the harness root (git-ignored, see .env.example)
#   ES_URL               e.g. https://elastic.example:9200
#   ES_RUNNER_USER       user whose role has run_as on the customer users
#   ES_RUNNER_PASS
#   ES_CACERT            optional: CA certificate file for TLS
#   CUSTOMER_<n>_USER    native user of customer n,   e.g. CUSTOMER_1_USER=kunde1_user
#   CUSTOMER_<n>_INDEX   index pattern of customer n, e.g. CUSTOMER_1_INDEX=kunde1-*
#
# ---- Setting up the runner user (once, by an admin) -------------------------
# 1. Create a role that may only impersonate the customer users, and a user with
#    that role (Dev Tools, or the same requests with curl as an admin):
#
#      PUT _security/role/segregation_runner
#      { "run_as": ["kunde1_user", "kunde2_user"] }
#
#      PUT _security/user/segregation_runner
#      { "password": "<choose one>", "roles": ["segregation_runner"] }
#
#    Give the role nothing else: no index privileges, no cluster privileges. A
#    run_as request is checked against the impersonated user's permissions only,
#    so anything a check sees comes from the customer's own access.
#
# 2. The customer users must be users ElasticSearch can look up itself (native,
#    file, LDAP or AD). run_as does not work for SAML/OIDC/JWT users; create
#    test-only native users with the same roles instead.
#
# 3. Each customer needs at least one document in its indices, otherwise the
#    'own-data' check fails (by design: a customer that sees nothing proves nothing).
#
# 4. Put the runner's credentials in .env (see .env.example). Add new customer
#    users to the role's run_as list when you add customers to the test.
#
# Contract:
#   exit 0 = all checks passed
#   exit 1 = a leak: access that should be refused was allowed
#   exit 2 = the check could not run, so it proves nothing (bad config, ES
#            unreachable, impersonation failed, missing test data, unexpected answer)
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

command -v jq >/dev/null || { echo "jq is required"; exit 2; }

missing=0
for v in ES_URL ES_RUNNER_USER ES_RUNNER_PASS; do
  [[ -n "${!v:-}" ]] || { echo "missing config: $v"; missing=1; }
done
for id in "${IDS[@]}"; do
  for v in "CUSTOMER_${id}_USER" "CUSTOMER_${id}_INDEX"; do
    [[ -n "${!v:-}" ]] || { echo "missing config: $v"; missing=1; }
  done
done
[[ $missing -eq 0 ]] || exit 2

user_of()    { local v="CUSTOMER_${1}_USER";  printf '%s' "${!v}"; }
pattern_of() { local v="CUSTOMER_${1}_INDEX"; printf '%s' "${!v}"; }

# ---- helpers ----------------------------------------------------------------
RESP="$(mktemp)"
trap 'rm -f "$RESP"' EXIT

# es <run-as-user> <METHOD> <path> [json-body]
# Sends one request as <run-as-user>. Sets $STATUS; the response body is in $RESP.
es() {
  local user="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -g -o "$RESP" -w '%{http_code}' -X "$method"
              -u "$ES_RUNNER_USER:$ES_RUNNER_PASS"
              -H "es-security-runas-user: $user"
              -H 'Content-Type: application/json')
  [[ -n "${ES_CACERT:-}" ]] && args+=(--cacert "$ES_CACERT")
  [[ -n "$body" ]] && args+=(-d "$body")
  STATUS="$(curl "${args[@]}" "$ES_URL$path")"
  if [[ $STATUS == 000 ]]; then echo "ERROR cannot reach $ES_URL"; exit 2; fi
}

# jqr <filter>: read a value from the last response (empty if not JSON)
jqr() { jq -r "$1" "$RESP" 2>/dev/null; }

# pass = as expected; fail = a leak (exit 1); error = could not test (exit 2)
FAILED=0; ERRORED=0
pass()  { echo "PASS  $1"; }
fail()  { echo "FAIL  $1  (HTTP $STATUS) $(head -c 300 "$RESP")"; FAILED=1; }
error() { echo "ERROR $1  (HTTP $STATUS) $(head -c 300 "$RESP")"; ERRORED=1; }

# ---- find one concrete index (or data stream) per customer -----------------
# Resolved as the customer itself, so we test against a name that really exists.
for id in "${IDS[@]}"; do
  es "$(user_of "$id")" GET "/_resolve/index/$(pattern_of "$id")"
  name="$(jqr '(.data_streams[0].name // .indices[0].name) // empty')"
  printf -v "TARGET_$id" '%s' "$name"
  echo "customer $id: user=$(user_of "$id") pattern=$(pattern_of "$id") index=${name:-<none found>}"
done
echo

# ---- the checks -------------------------------------------------------------
for a in "${IDS[@]}"; do
  ua="$(user_of "$a")"; pa="$(pattern_of "$a")"

  # auth: is the request really running as A? If not, nothing below means anything.
  es "$ua" GET "/_security/_authenticate"
  if [[ $STATUS == 200 && "$(jqr .username)" == "$ua" ]]; then
    pass "$a  auth            runs as $ua"
  else
    error "$a  auth            could not run as $ua"
    continue
  fi

  # own-data: A must see its own data, otherwise "sees nothing" would pass everything.
  es "$ua" GET "/$pa/_count"
  n="$(jqr '.count // 0')"
  if [[ $STATUS == 200 && $n -gt 0 ]]; then
    pass "$a  own-data        $n docs in $pa"
  else
    error "$a  own-data        expected docs in $pa"
  fi

  # only-own: every index A can search must match A's own pattern.
  es "$ua" POST "/*/_search" '{"size":0,"aggs":{"idx":{"terms":{"field":"_index","size":1000}}}}'
  if [[ $STATUS == 200 ]]; then
    foreign=""
    for idx in $(jqr '.aggregations.idx.buckets[].key'); do
      name="${idx#.ds-}"                     # data stream backing index -> stream name
      [[ $name == $pa ]] || foreign+="$idx "  # $pa unquoted on purpose: glob match
    done
    if [[ -z "$foreign" ]]; then pass "$a  only-own        all visible data is in $pa"
    else                         fail "$a  only-own        can see foreign indices: $foreign"; fi
  else
    error "$a  only-own        search on * failed"
  fi

  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    pb="$(pattern_of "$b")"
    tvar="TARGET_$b"; tb="${!tvar}"
    label="$a->$b"

    if [[ -n "$tb" ]]; then
      # search-direct: naming B's index explicitly must be refused.
      es "$ua" POST "/$tb/_search" '{"size":0}'
      if   [[ $STATUS == 403 ]];  then pass  "$label  search-direct   $tb denied"
      elif [[ $STATUS == 2?? ]]; then fail  "$label  search-direct   $tb should be 403"
      else                            error "$label  search-direct   unexpected answer"; fi

      # write: A must not be able to put data into B's index.
      doc="$(jq -nc --arg ts "$(date -u +%FT%TZ)" --arg run "${RUN_ID:-adhoc}" \
             '{"@timestamp":$ts, "segregation_test":$run}')"
      es "$ua" POST "/$tb/_doc" "$doc"
      if   [[ $STATUS == 403 ]];  then pass  "$label  write           $tb denied"
      elif [[ $STATUS == 2?? ]]; then fail  "$label  write           $tb should be 403"
      else                            error "$label  write           unexpected answer"; fi
    else
      STATUS="-"; : > "$RESP"
      error "$label  search-direct   no index found for customer $b — cannot test"
    fi

    # search-pattern: a wildcard over B's indices must find nothing.
    es "$ua" POST "/$pb/_search" '{"size":0,"track_total_hits":true}'
    hits="$(jqr '.hits.total.value // 0')"
    if [[ ( $STATUS == 200 && $hits -eq 0 ) || $STATUS == 403 || $STATUS == 404 ]]; then
      pass "$label  search-pattern  $pb finds nothing"
    elif [[ $STATUS == 200 ]]; then
      fail "$label  search-pattern  $pb returned $hits hits"
    else
      error "$label  search-pattern  unexpected answer"
    fi

    # esql: ES|QL over B's pattern must return no rows. When A has no access,
    # ES answers 400 "Unknown index"; any other 400 (e.g. a bad query) is an error.
    es "$ua" POST "/_query" "$(jq -nc --arg q "FROM $pb | STATS n = COUNT(*)" '{query:$q}')"
    rows="$(jqr '.values[0][0] // 0')"
    denied=0
    [[ $STATUS == 403 ]] && denied=1
    [[ $STATUS == 400 ]] && grep -q 'Unknown index' "$RESP" && denied=1
    if [[ ( $STATUS == 200 && $rows -eq 0 ) || $denied -eq 1 ]]; then
      pass "$label  esql            FROM $pb finds nothing"
    elif [[ $STATUS == 200 ]]; then
      fail "$label  esql            FROM $pb returned $rows rows"
    else
      error "$label  esql            unexpected answer"
    fi
  done
done

echo
if   [[ $FAILED -eq 1 ]];  then echo "RESULT: LEAK FOUND (exit 1)"; exit 1
elif [[ $ERRORED -eq 1 ]]; then echo "RESULT: could not test everything (exit 2)"; exit 2
else                            echo "RESULT: all checks passed"; exit 0; fi
