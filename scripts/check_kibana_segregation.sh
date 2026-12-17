#!/usr/bin/env bash
# Test: verify that customers cannot see each other's spaces or saved objects in
# Kibana (9.x).
#
# Why a separate Kibana check: Kibana queries customer *data* in ElasticSearch with
# the user's own identity (covered by check_es_segregation.sh), but spaces and
# saved objects (data views, dashboards, saved searches, ...) are stored in Kibana's
# own system index and access to them is decided by Kibana. A customer can be fully
# isolated in ElasticSearch and still see another customer's space or dashboards.
#
# How: same as the ElasticSearch check. Every request is sent *as the customer*
# using run_as impersonation (header `es-security-runas-user`), which Kibana passes
# on to ElasticSearch, so Kibana sees the customer as the logged-in user.
#
# Checks, for every customer A:
#   auth            requests really run as A               (/internal/security/me)
#   own-space       A can see its own space
#   no-other-space  no other customer's space is in A's space list
#   own-objects     A sees saved objects in its own space   (> 0)
# and for every other customer B:
#   space-direct    opening B's space by id is denied       (403/404)
#   objects-find    listing saved objects in B's space finds nothing
#                   (Kibana answers 200 with 0 results here, not 403)
#   object-direct   fetching one of B's saved objects by id is denied (403/404)
#   write           creating a data view in B's space is denied (403)
#
# Usage:   check_kibana_segregation.sh --customers 1,2
#
# Config: env vars, or a .env file in the harness root (git-ignored, see .env.example)
#   KIBANA_URL           e.g. https://kibana.example:5601
#   ES_RUNNER_USER       the same runner user as the ElasticSearch check
#   ES_RUNNER_PASS
#   KIBANA_CACERT        optional: CA certificate file for TLS
#   CUSTOMER_<n>_USER    native user of customer n,  e.g. CUSTOMER_1_USER=kunde1_user
#   CUSTOMER_<n>_SPACE   Kibana space id of customer n, e.g. CUSTOMER_1_SPACE=kunde1
#
# ---- Setting up the runner user (once, by an admin) -------------------------
# 1. The runner user and role in ElasticSearch. If you already created them for
#    check_es_segregation.sh, they are reused as they are; nothing more is needed.
#
#      PUT _security/role/segregation_runner
#      { "run_as": ["kunde1_user", "kunde2_user"] }
#
#      PUT _security/user/segregation_runner
#      { "password": "<choose one>", "roles": ["segregation_runner"] }
#
#    The role has run_as only: no index access and no Kibana privileges. Every
#    check runs with the impersonated customer's permissions.
#
# 2. Let Kibana pass the run_as header on to ElasticSearch. By default Kibana
#    drops it and the request runs as the runner (the 'auth' check then fails).
#    Add to kibana.yml and restart Kibana:
#
#      elasticsearch.requestHeadersWhitelist:
#        ["authorization", "es-client-authentication", "es-security-runas-user"]
#
#    This does not give anyone new rights: only users that already have the
#    run_as privilege in ElasticSearch can impersonate, as they could against
#    ElasticSearch directly.
#
# 3. Each customer's space should contain at least one saved object (for example
#    the customer's data view). Otherwise 'own-objects' fails and 'object-direct'
#    has nothing to test against.
#
# Contract:
#   exit 0 = all checks passed
#   exit 1 = a leak: access that should be refused was allowed
#   exit 2 = the check could not run, so it proves nothing (bad config, Kibana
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
for v in KIBANA_URL ES_RUNNER_USER ES_RUNNER_PASS; do
  [[ -n "${!v:-}" ]] || { echo "missing config: $v"; missing=1; }
done
for id in "${IDS[@]}"; do
  for v in "CUSTOMER_${id}_USER" "CUSTOMER_${id}_SPACE"; do
    [[ -n "${!v:-}" ]] || { echo "missing config: $v"; missing=1; }
  done
done
[[ $missing -eq 0 ]] || exit 2

user_of()  { local v="CUSTOMER_${1}_USER";  printf '%s' "${!v}"; }
space_of() { local v="CUSTOMER_${1}_SPACE"; printf '%s' "${!v}"; }

# Saved object types the checks look at.
TYPES="type=index-pattern&type=dashboard&type=search&type=visualization&type=lens"

# ---- helpers ----------------------------------------------------------------
RESP="$(mktemp)"
trap 'rm -f "$RESP"' EXIT

# kb <run-as-user> <METHOD> <path> [json-body]
# Sends one request to Kibana as <run-as-user>. Sets $STATUS; body is in $RESP.
kb() {
  local user="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -g -o "$RESP" -w '%{http_code}' -X "$method"
              -u "$ES_RUNNER_USER:$ES_RUNNER_PASS"
              -H "es-security-runas-user: $user"
              -H 'kbn-xsrf: true'
              -H 'x-elastic-internal-origin: kibana'
              -H 'Content-Type: application/json')
  [[ -n "${KIBANA_CACERT:-}" ]] && args+=(--cacert "$KIBANA_CACERT")
  [[ -n "$body" ]] && args+=(-d "$body")
  STATUS="$(curl "${args[@]}" "$KIBANA_URL$path")"
  if [[ $STATUS == 000 ]]; then echo "ERROR cannot reach $KIBANA_URL"; exit 2; fi
}

# jqr <filter>: read a value from the last response (empty if not JSON)
jqr() { jq -r "$1" "$RESP" 2>/dev/null; }

# pass = as expected; fail = a leak (exit 1); error = could not test (exit 2)
FAILED=0; ERRORED=0
pass()  { echo "PASS  $1"; }
fail()  { echo "FAIL  $1  (HTTP $STATUS) $(head -c 300 "$RESP")"; FAILED=1; }
error() { echo "ERROR $1  (HTTP $STATUS) $(head -c 300 "$RESP")"; ERRORED=1; }

# ---- find one saved object per customer -------------------------------------
# Looked up as the customer itself, so we test against an object that really
# exists in that customer's space.
for id in "${IDS[@]}"; do
  kb "$(user_of "$id")" GET "/s/$(space_of "$id")/api/saved_objects/_find?$TYPES&per_page=1"
  obj="$(jqr '.saved_objects[0] // empty | "\(.type)/\(.id)"')"
  printf -v "OBJECT_$id" '%s' "$obj"
  echo "customer $id: user=$(user_of "$id") space=$(space_of "$id") object=${obj:-<none found>}"
done
echo

# ---- the checks -------------------------------------------------------------
for a in "${IDS[@]}"; do
  ua="$(user_of "$a")"; sa="$(space_of "$a")"

  # auth: is Kibana really treating the request as A? If not, nothing below
  # means anything. Running as the runner here means Kibana drops the header.
  kb "$ua" GET "/internal/security/me"
  who="$(jqr .username)"
  if [[ $STATUS == 200 && "$who" == "$ua" ]]; then
    pass "$a  auth            runs as $ua"
  else
    [[ "$who" == "$ES_RUNNER_USER" ]] && \
      echo "      hint: Kibana ignores es-security-runas-user; see setup step 2 in this script"
    error "$a  auth            could not run as $ua (Kibana sees: ${who:-?})"
    continue
  fi

  # own-space / no-other-space: the spaces A can see.
  kb "$ua" GET "/api/spaces/space"
  if [[ $STATUS == 200 ]]; then
    spaces=" $(jqr '[.[].id] | join(" ")') "
    echo "      $a sees spaces:${spaces}"
    if [[ "$spaces" == *" $sa "* ]]; then pass  "$a  own-space       $sa"
    else                                  error "$a  own-space       $sa not in A's space list"; fi
    others=""
    for b in "${IDS[@]}"; do
      [[ $b == "$a" ]] && continue
      [[ "$spaces" == *" $(space_of "$b") "* ]] && others+="$(space_of "$b") "
    done
    if [[ -z "$others" ]]; then pass "$a  no-other-space  no other customer's space visible"
    else                        fail "$a  no-other-space  can see: $others"; fi
  else
    error "$a  own-space       listing spaces failed"
  fi

  # own-objects: A must see something in its own space, otherwise "sees nothing"
  # would pass every check below.
  kb "$ua" GET "/s/$sa/api/saved_objects/_find?$TYPES&per_page=1"
  n="$(jqr '.total // 0')"
  if [[ $STATUS == 200 && $n -gt 0 ]]; then
    pass "$a  own-objects     $n saved objects in $sa"
  else
    error "$a  own-objects     expected saved objects in $sa"
  fi

  for b in "${IDS[@]}"; do
    [[ $b == "$a" ]] && continue
    sb="$(space_of "$b")"
    ovar="OBJECT_$b"; ob="${!ovar}"
    label="$a->$b"

    # space-direct: opening B's space by id must be refused.
    kb "$ua" GET "/api/spaces/space/$sb"
    if   [[ $STATUS == 403 || $STATUS == 404 ]]; then pass  "$label  space-direct    $sb denied"
    elif [[ $STATUS == 200 ]];                   then fail  "$label  space-direct    $sb should be 403"
    else                                              error "$label  space-direct    unexpected answer"; fi

    # objects-find: listing saved objects in B's space must find nothing.
    kb "$ua" GET "/s/$sb/api/saved_objects/_find?$TYPES&per_page=1"
    n="$(jqr '.total // 0')"
    if [[ ( $STATUS == 200 && $n -eq 0 ) || $STATUS == 403 || $STATUS == 404 ]]; then
      pass "$label  objects-find    nothing visible in $sb"
    elif [[ $STATUS == 200 ]]; then
      fail "$label  objects-find    $n saved objects visible in $sb"
    else
      error "$label  objects-find    unexpected answer"
    fi

    # object-direct: fetching one of B's saved objects by id must be refused.
    if [[ -n "$ob" ]]; then
      kb "$ua" GET "/s/$sb/api/saved_objects/$ob"
      if   [[ $STATUS == 403 || $STATUS == 404 ]]; then pass  "$label  object-direct   $ob denied"
      elif [[ $STATUS == 200 ]];                   then fail  "$label  object-direct   $ob should be 403"
      else                                              error "$label  object-direct   unexpected answer"; fi
    else
      STATUS="-"; : > "$RESP"
      error "$label  object-direct   no saved object found in $sb — cannot test"
    fi

    # write: creating a data view in B's space must be refused.
    body="$(jq -nc --arg run "${RUN_ID:-adhoc}" \
            '{data_view:{title:"segregation-test-*", name:("segregation_test " + $run)}}')"
    kb "$ua" POST "/s/$sb/api/data_views/data_view" "$body"
    if   [[ $STATUS == 403 ]];  then pass  "$label  write           creating in $sb denied"
    elif [[ $STATUS == 2?? ]]; then fail  "$label  write           creating in $sb should be 403"
    else                            error "$label  write           unexpected answer"; fi
  done
done

echo
if   [[ $FAILED -eq 1 ]];  then echo "RESULT: LEAK FOUND (exit 1)"; exit 1
elif [[ $ERRORED -eq 1 ]]; then echo "RESULT: could not test everything (exit 2)"; exit 2
else                            echo "RESULT: all checks passed"; exit 0; fi
