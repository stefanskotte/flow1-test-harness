#!/usr/bin/env bash
#
# E2E test harness — runner
# -------------------------
# Runs the steps listed in manifest.txt, in three phases:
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
# Exported to every script: RUN_ID, LOG_DIR.
#
# Not using `set -e`: we inspect each step's exit code ourselves.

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
  ./run.sh --keep-going    don't stop if reset/setup fails
  ./run.sh --list          print the planned steps and exit
  ./run.sh -h | --help     this help

Exit code: 0 if every step passed, 1 if any step failed, 2 for bad input.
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

case "$ONLY" in
  ""|reset|setup|test) ;;
  *) echo "--only must be reset, setup or test, got '$ONLY'" >&2; exit 2 ;;
esac
[[ -f "$MANIFEST" ]] || { echo "no manifest: $MANIFEST" >&2; exit 2; }

# ---- load the manifest ------------------------------------------------------
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Parallel arrays PHASES/SYSTEMS/NAMES/SCRIPTS/ARGS/EXPECTS, one entry per step.
# The 6th column (expect) is optional: empty or missing means true.
PHASES=(); SYSTEMS=(); NAMES=(); SCRIPTS=(); ARGS=(); EXPECTS=()
lineno=0
while IFS='|' read -r c_phase c_system c_name c_script c_args c_expect; do
  lineno=$((lineno + 1))
  [[ "$c_phase" =~ ^[[:space:]]*# ]] && continue
  [[ -z "$(trim "$c_phase")" ]]      && continue
  exp="$(trim "${c_expect:-}")"
  exp="$(printf '%s' "$exp" | tr '[:upper:]' '[:lower:]')"   # not ${exp,,}: Bash 3.2 (macOS) lacks it
  case "$exp" in
    ""|true) exp=true ;;
    false)   exp=false ;;
    *) echo "manifest.txt:$lineno: expect must be true or false, got '$exp'" >&2; exit 2 ;;
  esac
  name="$(trim "$c_name")"
  for n in "${NAMES[@]}"; do   # names are log file names, so they must be unique
    [[ "$n" == "$name" ]] && { echo "manifest.txt:$lineno: duplicate step name '$name'" >&2; exit 2; }
  done
  PHASES+=("$(trim "$c_phase")")
  SYSTEMS+=("$(trim "$c_system")")
  NAMES+=("$name")
  SCRIPTS+=("$(trim "$c_script")")
  ARGS+=("$(trim "${c_args:-}")")
  EXPECTS+=("$exp")
done < "$MANIFEST"

if [[ $LIST_ONLY -eq 1 ]]; then
  printf "%-6s %-12s %-36s %-6s %s\n" "PHASE" "SYS" "NAME" "EXPECT" "SCRIPT [args]"
  for i in "${!PHASES[@]}"; do
    printf "%-6s %-12s %-36s %-6s %s %s\n" \
      "${PHASES[$i]}" "${SYSTEMS[$i]}" "${NAMES[$i]}" "${EXPECTS[$i]}" "${SCRIPTS[$i]}" "${ARGS[$i]}"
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
  local script="${SCRIPTS[$idx]}" args="${ARGS[$idx]}" expect="${EXPECTS[$idx]}"
  local logref="logs/$RUN_ID/$name.out"
  local label; printf -v label "%-12s %-36s" "$system" "$name"

  # A bare name is a file in scripts/. Anything with a / is used as given:
  # absolute (e.g. /usr/bin/false) or relative to the harness folder.
  local path
  case "$script" in
    /*)  path="$script" ;;
    */*) path="$HERE/$script" ;;
    *)   path="$SCRIPTS_DIR/$script" ;;
  esac

  if [[ ! -f "$path" ]]; then
    printf "  %s[FAIL]%s %s  %smissing script: %s%s\n" \
      "$C_BAD" "$C_RST" "$label" "$C_DIM" "$path" "$C_RST"
    return 1
  fi
  # Make our own step scripts executable; never touch files outside scripts/.
  if [[ ! -x "$path" && "$path" == "$SCRIPTS_DIR/"* ]]; then chmod +x "$path"; fi

  local aa=()
  [[ -n "$args" ]] && read -r -a aa <<< "$args"

  LOG_DIR="$RUN_LOG_DIR" RUN_ID="$RUN_ID" \
    "$path" "${aa[@]}" > "$RUN_LOG_DIR/${name}.out" 2>&1
  local rc=$?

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

# ---- main: walk phases in fixed order --------------------------------------
mkdir -p "$RUN_LOG_DIR"
total=0; passed=0; failed=0
FAILED_STEPS=()

for phase in reset setup test; do
  [[ "$DO_RESET" -eq 0 && "$phase" == "reset" ]] && continue
  [[ -n "$ONLY" && "$ONLY" != "$phase" ]]        && continue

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
      failed=$((failed + 1)); phase_failed=1; FAILED_STEPS+=("${NAMES[$i]}")
    fi
  done

  # A broken reset or setup means the test results can't be trusted — stop.
  if [[ $phase_failed -eq 1 && "$phase" != "test" && $KEEP_GOING -eq 0 ]]; then
    printf "\n%s%s phase failed — stopping (use --keep-going to override).%s\n" \
      "$C_BAD" "$phase" "$C_RST"
    break
  fi
done

# ---- summary ---------------------------------------------------------------
printf "\n%s----------------------------------------%s\n" "$C_DIM" "$C_RST"
printf "steps: %d   %spassed: %d%s   %sfailed: %d%s\n" \
  "$total" "$C_OK" "$passed" "$C_RST" "$C_BAD" "$failed" "$C_RST"
printf "logs:  logs/%s/\n" "$RUN_ID"
if [[ $failed -gt 0 ]]; then
  printf "failed steps: %s\n" "${FAILED_STEPS[*]}"
  exit 1
fi
exit 0
