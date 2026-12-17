#!/usr/bin/env bash
#
# E2E test harness — runner
# -------------------------
# Runs one or more test scenarios. Each scenario is a manifest in manifests/
# (scenario1.txt, scenario2.txt, ...) listing its steps in three phases:
#   reset -> setup -> test
#
# Contract with each step script:
#   exit 0 = success,  1 (or other non-zero) = failure,  2 = error (bad config,
#   missing tool, can't run the check).
# A step passes when the outcome matches the manifest's optional `expect`
# column: true (default) = must succeed, false = must fail (negative test).
# Exit 2 is never a pass, not even with expect=false: a script that could not
# run proves nothing.
# Detailed output belongs in the script's own log under $LOG_DIR.
# Exported to every script: SCENARIO, RUN_ID, LOG_DIR.
#
# Not using `set -e`: we inspect each step's exit code ourselves.

set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST_DIR="$HERE/manifests"
SCRIPTS_DIR="$HERE/scripts"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
RUN_LOG_ROOT="$HERE/logs/$RUN_ID"

# ---- options ----------------------------------------------------------------
SCENARIOS=""
DO_RESET=1
KEEP_GOING=0
ONLY=""
LIST_ONLY=0

help() {
  cat <<'EOF'
Usage:
  ./run.sh                     run all scenarios (reset -> setup -> test each)
  ./run.sh --scenario 2        run one scenario
  ./run.sh --scenario 1,3      run selected scenarios, in the order given
  ./run.sh --no-reset          skip the reset phase
  ./run.sh --only PHASE        run one phase only (reset | setup | test)
  ./run.sh --keep-going        continue a scenario even if reset/setup fails
  ./run.sh --list              print the planned steps and exit
  ./run.sh -h | --help         this help

Exit code: 0 if every step passed, 1 if any step failed.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario)   SCENARIOS="${2:-}"; shift ;;
    --no-reset)   DO_RESET=0 ;;
    --keep-going) KEEP_GOING=1 ;;
    --only)       ONLY="${2:-}"; shift ;;
    --list)       LIST_ONLY=1 ;;
    -h|--help)    help; exit 0 ;;
    *) echo "unknown option: $1" >&2; help; exit 2 ;;
  esac
  shift
done

# Default: every manifests/scenarioN.txt, in numeric order.
if [[ -z "$SCENARIOS" ]]; then
  SCENARIOS="$(ls "$MANIFEST_DIR"/scenario*.txt 2>/dev/null \
    | sed -E 's/.*scenario([0-9]+)\.txt/\1/' | sort -n | paste -sd, -)"
fi
IFS=',' read -r -a SCENARIO_LIST <<< "$SCENARIOS"
if [[ ${#SCENARIO_LIST[@]} -eq 0 ]]; then
  echo "no scenarios found in $MANIFEST_DIR" >&2; exit 2
fi
for s in "${SCENARIO_LIST[@]}"; do
  [[ -f "$MANIFEST_DIR/scenario$s.txt" ]] || { echo "no manifest: manifests/scenario$s.txt" >&2; exit 2; }
done

# ---- helpers ----------------------------------------------------------------
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Load one manifest into the parallel arrays PHASES/SYSTEMS/NAMES/SCRIPTS/ARGS/EXPECTS.
# The 6th column (expect) is optional: empty or missing means true.
load_manifest() {
  PHASES=(); SYSTEMS=(); NAMES=(); SCRIPTS=(); ARGS=(); EXPECTS=()
  local c_phase c_system c_name c_script c_args c_expect lineno=0 exp
  while IFS='|' read -r c_phase c_system c_name c_script c_args c_expect; do
    lineno=$((lineno + 1))
    [[ "$c_phase" =~ ^[[:space:]]*# ]] && continue
    [[ -z "$(trim "$c_phase")" ]]      && continue
    exp="$(trim "${c_expect:-}")"
    exp="$(printf '%s' "$exp" | tr '[:upper:]' '[:lower:]')"   # not ${exp,,}: Bash 3.2 (macOS) lacks it
    case "$exp" in
      ""|true) exp=true ;;
      false)   exp=false ;;
      *) echo "$(basename "$1"):$lineno: expect must be true or false, got '$exp'" >&2; exit 2 ;;
    esac
    PHASES+=("$(trim "$c_phase")")
    SYSTEMS+=("$(trim "$c_system")")
    NAMES+=("$(trim "$c_name")")
    SCRIPTS+=("$(trim "$c_script")")
    ARGS+=("$(trim "${c_args:-}")")
    EXPECTS+=("$exp")
  done < "$1"
}

if [[ -t 1 ]]; then
  C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_DIM=$'\033[2m'; C_HEAD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_OK=""; C_BAD=""; C_DIM=""; C_HEAD=""; C_RST=""
fi

# ---- --list -----------------------------------------------------------------
if [[ $LIST_ONLY -eq 1 ]]; then
  for s in "${SCENARIO_LIST[@]}"; do
    load_manifest "$MANIFEST_DIR/scenario$s.txt"
    printf "\nScenario %s\n" "$s"
    printf "  %-6s %-12s %-36s %-6s %s\n" "PHASE" "SYS" "NAME" "EXPECT" "SCRIPT [args]"
    for i in "${!PHASES[@]}"; do
      printf "  %-6s %-12s %-36s %-6s %s %s\n" \
        "${PHASES[$i]}" "${SYSTEMS[$i]}" "${NAMES[$i]}" "${EXPECTS[$i]}" "${SCRIPTS[$i]}" "${ARGS[$i]}"
    done
  done
  exit 0
fi

# ---- run one step -----------------------------------------------------------
run_one() {
  local idx="$1" scenario="$2" log_dir="$3"
  local system="${SYSTEMS[$idx]}" name="${NAMES[$idx]}"
  local script="${SCRIPTS[$idx]}" args="${ARGS[$idx]}" expect="${EXPECTS[$idx]}"
  local path="$SCRIPTS_DIR/$script"
  local label; printf -v label "%-12s %-36s" "$system" "$name"

  if [[ ! -f "$path" ]]; then
    printf "  %s[FAIL]%s %s  %smissing script: %s%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$script" "$C_RST"
    return 1
  fi
  [[ -x "$path" ]] || chmod +x "$path"

  local aa=()
  [[ -n "$args" ]] && read -r -a aa <<< "$args"

  SCENARIO="$scenario" LOG_DIR="$log_dir" RUN_ID="$RUN_ID" \
    "$path" "${aa[@]}" > "$log_dir/${name}.out" 2>&1
  local rc=$?
  local logref="logs/$RUN_ID/scenario$scenario/$name.out"

  if [[ "$expect" == true ]]; then
    if [[ $rc -eq 0 ]]; then
      printf "  %s[PASS]%s %s\n" "$C_OK" "$C_RST" "$label"
      return 0
    fi
    printf "  %s[FAIL]%s %s  %src=%d, see %s%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$rc" "$logref" "$C_RST"
    return 1
  fi

  # expect=false: a negative test passes only if the script fails.
  # Exit 2 means the script could not run the check at all, so it is not a pass.
  if [[ $rc -eq 2 ]]; then
    printf "  %s[FAIL]%s %s  %sexpected failure, but script errored (rc=2), see %s%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$logref" "$C_RST"
    return 1
  fi
  if [[ $rc -ne 0 ]]; then
    printf "  %s[PASS]%s %s  %sexpected failure, rc=%d%s\n" \
      "$C_OK" "$C_RST" "$label" "$C_DIM" "$rc" "$C_RST"
    return 0
  fi
  printf "  %s[FAIL]%s %s  %sexpected failure but script succeeded, see %s%s\n" \
    "$C_BAD" "$C_RST" "$label" "$C_DIM" "$logref" "$C_RST"
  return 1
}

# ---- main -------------------------------------------------------------------
total=0; passed=0; failed=0
FAILED_STEPS=()
SUMMARY=()

for s in "${SCENARIO_LIST[@]}"; do
  load_manifest "$MANIFEST_DIR/scenario$s.txt"
  log_dir="$RUN_LOG_ROOT/scenario$s"
  mkdir -p "$log_dir"
  s_pass=0; s_fail=0; aborted=""

  printf "\n%s######## Scenario %s ########%s\n" "$C_HEAD" "$s" "$C_RST"

  for phase in reset setup test; do
    [[ "$DO_RESET" -eq 0 && "$phase" == "reset" ]] && continue
    [[ -n "$ONLY" && "$ONLY" != "$phase" ]]        && continue

    has=0
    for i in "${!PHASES[@]}"; do [[ "${PHASES[$i]}" == "$phase" ]] && { has=1; break; }; done
    [[ $has -eq 0 ]] && continue

    printf "%s== %s ==%s\n" "$C_DIM" "$phase" "$C_RST"
    phase_failed=0
    for i in "${!PHASES[@]}"; do
      [[ "${PHASES[$i]}" == "$phase" ]] || continue
      total=$((total + 1))
      if run_one "$i" "$s" "$log_dir"; then
        passed=$((passed + 1)); s_pass=$((s_pass + 1))
      else
        failed=$((failed + 1)); s_fail=$((s_fail + 1)); phase_failed=1
        FAILED_STEPS+=("scenario$s/${NAMES[$i]}")
      fi
    done

    # A broken reset/setup makes this scenario's test results meaningless:
    # skip the rest of this scenario and move on to the next one.
    if [[ $phase_failed -eq 1 && "$phase" != "test" && $KEEP_GOING -eq 0 ]]; then
      printf "%s%s failed — skipping rest of scenario %s (use --keep-going to override).%s\n" \
        "$C_BAD" "$phase" "$s" "$C_RST"
      aborted=" (aborted in $phase)"
      break
    fi
  done

  if [[ $s_fail -eq 0 ]]; then
    SUMMARY+=("$(printf "  scenario %s: %sPASS%s  (%d steps)" "$s" "$C_OK" "$C_RST" "$s_pass")")
  else
    SUMMARY+=("$(printf "  scenario %s: %sFAIL%s  (%d passed, %d failed)%s" "$s" "$C_BAD" "$C_RST" "$s_pass" "$s_fail" "$aborted")")
  fi
done

# ---- summary ----------------------------------------------------------------
printf "\n%s----------------------------------------%s\n" "$C_DIM" "$C_RST"
printf "%s\n" "${SUMMARY[@]}"
printf "steps: %d   %spassed: %d%s   %sfailed: %d%s\n" \
  "$total" "$C_OK" "$passed" "$C_RST" "$C_BAD" "$failed" "$C_RST"
printf "logs:  logs/%s/\n" "$RUN_ID"
if [[ $failed -gt 0 ]]; then
  printf "failed steps: %s\n" "${FAILED_STEPS[*]}"
  exit 1
fi
exit 0
