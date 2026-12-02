#!/usr/bin/env bash
#
# Flow 1 test harness — runner
# -----------------------------
# Drives the per-step scripts listed in manifest.txt, in order, across phases.
#
# Contract with each script:  exit 0 = pass,  non-zero = fail.
# The runner only records pass/fail. Detailed output and errors belong in each
# script's own log (the runner exports LOG_DIR; stubs write there).
#
# Re-runnable by design: the 'reset' phase purges previous state, so a second
# run starts clean. For that to actually hold, reset_environment.sh must really
# purge (test indices, Kafka topic, created Kibana users).
#
# Deliberately NOT using `set -e`: we run each step and inspect its exit code,
# so an early non-zero must not kill the runner.

set -o pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="$HERE/manifest.txt"
SCRIPTS_DIR="$HERE/scripts"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
RUN_LOG_DIR="$HERE/logs/$RUN_ID"

# ---- options ----------------------------------------------------------------
DO_RESET=1
KEEP_GOING=0
ONLY=""
LIST_ONLY=0

help() {
  cat <<'EOF'
Usage:
  ./run.sh                 reset -> setup -> test   (full run)
  ./run.sh --no-reset      skip the reset phase
  ./run.sh --only PHASE    run one phase only (reset | setup | test)
  ./run.sh --keep-going    don't abort the run if reset/setup fails
  ./run.sh --list          print the planned steps and exit
  ./run.sh -h | --help     this help

Exit code: 0 if every step passed, 1 if any step failed.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-reset)   DO_RESET=0 ;;
    --keep-going) KEEP_GOING=1 ;;
    --only)       ONLY="${2:-}"; shift ;;
    --list)       LIST_ONLY=1 ;;
    -h|--help)    help; exit 0 ;;
    *) echo "unknown option: $1" >&2; help; exit 2 ;;
  esac
  shift
done

# ---- load manifest into parallel arrays ------------------------------------
trim() {  # strip leading / trailing whitespace from $1
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

PHASES=(); SYSTEMS=(); NAMES=(); SCRIPTS=(); ARGS=()
while IFS='|' read -r c_phase c_system c_name c_script c_args; do
  [[ "$c_phase" =~ ^[[:space:]]*# ]] && continue   # comment
  [[ -z "$(trim "$c_phase")" ]]      && continue   # blank
  PHASES+=("$(trim "$c_phase")")
  SYSTEMS+=("$(trim "$c_system")")
  NAMES+=("$(trim "$c_name")")
  SCRIPTS+=("$(trim "$c_script")")
  ARGS+=("$(trim "${c_args:-}")")
done < "$MANIFEST"

if [[ $LIST_ONLY -eq 1 ]]; then
  printf "%-6s %-4s %-28s %s\n" "PHASE" "SYS" "NAME" "SCRIPT [args]"
  for i in "${!PHASES[@]}"; do
    printf "%-6s %-4s %-28s %s %s\n" \
      "${PHASES[$i]}" "${SYSTEMS[$i]}" "${NAMES[$i]}" "${SCRIPTS[$i]}" "${ARGS[$i]}"
  done
  exit 0
fi

# ---- colours (only on a terminal) ------------------------------------------
if [[ -t 1 ]]; then
  C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_OK=""; C_BAD=""; C_DIM=""; C_RST=""
fi

# ---- run one step by its manifest index ------------------------------------
run_one() {
  local idx="$1"
  local system="${SYSTEMS[$idx]}" name="${NAMES[$idx]}"
  local script="${SCRIPTS[$idx]}" args="${ARGS[$idx]}"
  local path="$SCRIPTS_DIR/$script"
  local label; printf -v label "%-4s %-28s" "$system" "$name"

  if [[ ! -f "$path" ]]; then
    printf "  %s[FAIL]%s %s  %smissing script: %s%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$script" "$C_RST"
    return 1
  fi
  [[ -x "$path" ]] || chmod +x "$path"

  local aa=()
  [[ -n "$args" ]] && read -r -a aa <<< "$args"

  # Each script's combined stdout/stderr is captured here; the script may also
  # (preferably) write its own detailed log under $LOG_DIR.
  LOG_DIR="$RUN_LOG_DIR" RUN_ID="$RUN_ID" \
    "$path" "${aa[@]}" > "$RUN_LOG_DIR/${name}.out" 2>&1
  local rc=$?

  if [[ $rc -eq 0 ]]; then
    printf "  %s[PASS]%s %s\n" "$C_OK" "$C_RST" "$label"
  else
    printf "  %s[FAIL]%s %s  %src=%d, see logs/%s/%s.out%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$rc" "$RUN_ID" "$name" "$C_RST"
  fi
  return $rc
}

# ---- main: walk phases in fixed order --------------------------------------
mkdir -p "$RUN_LOG_DIR"
total=0; passed=0; failed=0
FAILED_NAMES=()

for phase in reset setup test; do
  [[ "$DO_RESET" -eq 0 && "$phase" == "reset" ]] && continue
  [[ -n "$ONLY" && "$ONLY" != "$phase" ]]        && continue

  # does this phase have any steps?
  has=0
  for i in "${!PHASES[@]}"; do [[ "${PHASES[$i]}" == "$phase" ]] && { has=1; break; }; done
  [[ $has -eq 0 ]] && continue

  printf "\n%s== %s ==%s\n" "$C_DIM" "$phase" "$C_RST"
  phase_failed=0
  for i in "${!PHASES[@]}"; do
    [[ "${PHASES[$i]}" == "$phase" ]] || continue
    total=$((total + 1))
    if run_one "$i"; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1)); phase_failed=1; FAILED_NAMES+=("${NAMES[$i]}")
    fi
  done

  # A broken reset or setup means the test results can't be trusted — stop.
  if [[ $phase_failed -eq 1 && "$phase" != "test" && $KEEP_GOING -eq 0 ]]; then
    printf "\n%s%s phase failed — aborting (use --keep-going to override).%s\n" \
      "$C_BAD" "$phase" "$C_RST"
    break
  fi
done

# ---- summary ---------------------------------------------------------------
printf "\n%s----------------------------------------%s\n" "$C_DIM" "$C_RST"
printf "steps: %d   %spassed: %d%s   %sfailed: %d%s\n" \
  "$total" "$C_OK" "$passed" "$C_RST" "${C_BAD}" "$failed" "$C_RST"
printf "logs:  logs/%s/\n" "$RUN_ID"
if [[ $failed -gt 0 ]]; then
  printf "failed steps: %s\n" "${FAILED_NAMES[*]}"
  exit 1
fi
exit 0
