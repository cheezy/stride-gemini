#!/usr/bin/env bash
# test-stride-continuous.sh — tests for stride-continuous.sh
#
# Each case runs the script in a fresh temp project and asserts its single
# stdout line, its exit code and what it left in .stride/. The whole suite
# runs twice: once with jq and once with STRIDE_CONTINUOUS_NO_JQ=1, so the
# sed fallback is held to the same contract.
#
# Run: bash hooks/test-stride-continuous.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONT="$SCRIPT_DIR/stride-continuous.sh"

if [ ! -x "$CONT" ]; then
  echo "FATAL: $CONT is not executable" >&2
  exit 1
fi

# Hermetic: nothing inherited may steer the script under test.
unset STRIDE_CONTINUOUS STRIDE_CONTINUOUS_NO_JQ CLAUDE_SESSION_ID CLAUDE_PROJECT_DIR \
  GEMINI_SESSION_ID GEMINI_PROJECT_DIR

PASS=0
FAIL=0
RED=$(printf '\033[31m')
GREEN=$(printf '\033[32m')
RESET=$(printf '\033[0m')

pass() { echo "${GREEN}PASS${RESET} $1"; PASS=$((PASS+1)); }
fail() { echo "${RED}FAIL${RESET} $1"; FAIL=$((FAIL+1)); }

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    pass "$label ($actual)"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_true() {
  local label="$1"; shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-continuous.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  MODE="$PROJ/.stride/.continuous-mode"
  STOPF="$PROJ/.stride/.continuous-stop"
  HALT="$PROJ/.stride/.terminal-state.json"
  LOOPF="$PROJ/.stride/.loop-state.json"
}

# run_cont <session-id|-> <STRIDE_CONTINUOUS|-> <args...> — sets OUT, RC, LINES.
run_cont() {
  local sid="$1" sc="$2"; shift 2
  local envs=(GEMINI_PROJECT_DIR="$PROJ")
  [ "$sid" = "-" ] || envs+=(GEMINI_SESSION_ID="$sid")
  [ "$sc" = "-" ] || envs+=(STRIDE_CONTINUOUS="$sc")
  [ -n "${NO_JQ:-}" ] && envs+=(STRIDE_CONTINUOUS_NO_JQ=1)
  OUT=$(env "${envs[@]}" bash "$CONT" "$@" 2>/dev/null)
  RC=$?
  LINES=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
}

keys_of() { jq -r 'keys_unsorted | join(",")' "$1" 2>/dev/null; }
field_of() { jq -r --arg k "$2" '.[$k] | tostring' "$1" 2>/dev/null; }

USAGE='usage: stride-continuous.sh on <command|words|env> | status | stop | off'

run_suite() {
  local tag="$1"

  # 1. state file helper writes session_id, started_at and source
  for src in command words env; do
    new_project
    run_cont sess-A - on "$src"
    assert_eq "[$tag] on $src: stdout" "on" "$OUT"
    assert_eq "[$tag] on $src: exit" "0" "$RC"
    assert_eq "[$tag] on $src: one stdout line" "1" "$LINES"
    assert_eq "[$tag] on $src: exactly three keys" "session_id,started_at,source" "$(keys_of "$MODE")"
    assert_eq "[$tag] on $src: session_id" "sess-A" "$(field_of "$MODE" session_id)"
    assert_eq "[$tag] on $src: source" "$src" "$(field_of "$MODE" source)"
    assert_true "[$tag] on $src: started_at is ISO-8601 UTC" \
      grep -Eq '"started_at":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"' "$MODE"
  done

  # 2. a stop file present when the mode starts is cleared
  new_project; mkdir -p "$PROJ/.stride"; : > "$STOPF"
  run_cont sess-A - on command
  assert_eq "[$tag] on clears a stale .continuous-stop: stdout" "on" "$OUT"
  assert_true "[$tag] on clears a stale .continuous-stop: file gone" test ! -e "$STOPF"

  # 2b. a mode the file cannot record is not on
  if [ "$(id -u)" != "0" ]; then
    new_project; mkdir -p "$PROJ/.stride"; chmod 555 "$PROJ/.stride"
    run_cont sess-A - on command
    chmod 755 "$PROJ/.stride"
    assert_eq "[$tag] unwritable .stride: on prints off" "off" "$OUT"
    assert_eq "[$tag] unwritable .stride: exit" "0" "$RC"
    assert_true "[$tag] unwritable .stride: no file, no temp left" test -z "$(ls -A "$PROJ/.stride")"
  fi

  # 3. STRIDE_CONTINUOUS=0 wins over STRIDE_CONTINUOUS=1 and over the command
  for src in command words env; do
    new_project
    run_cont sess-A 0 on "$src"
    assert_eq "[$tag] STRIDE_CONTINUOUS=0 beats on $src: stdout" "off" "$OUT"
    assert_eq "[$tag] STRIDE_CONTINUOUS=0 beats on $src: exit" "0" "$RC"
    assert_true "[$tag] STRIDE_CONTINUOUS=0 beats on $src: no file" test ! -e "$MODE"
  done
  new_project
  run_cont sess-A - on command
  run_cont sess-A 0 on env
  assert_eq "[$tag] STRIDE_CONTINUOUS=0 removes an own file on 'on'" "off" "$OUT"
  assert_true "[$tag] STRIDE_CONTINUOUS=0 removes an own file on 'on': file gone" test ! -e "$MODE"
  new_project
  run_cont sess-A - on command
  run_cont sess-A 0 status
  assert_eq "[$tag] STRIDE_CONTINUOUS=0 makes status off" "off" "$OUT"
  assert_true "[$tag] STRIDE_CONTINUOUS=0 status removes the file" test ! -e "$MODE"
  new_project
  run_cont sess-A 1 on env
  assert_eq "[$tag] STRIDE_CONTINUOUS=1 does not block on" "on" "$OUT"

  # 4. own file
  new_project
  run_cont sess-A - on words
  run_cont sess-A - status
  assert_eq "[$tag] status, own file" "on" "$OUT"
  assert_true "[$tag] status, own file: kept" test -f "$MODE"

  # 5. a state file from another session id is treated as absent and removed
  new_project
  run_cont sess-A - on command
  run_cont sess-B - status
  assert_eq "[$tag] status, foreign session" "off" "$OUT"
  assert_true "[$tag] status, foreign session: removed" test ! -e "$MODE"

  new_project
  run_cont - - on command
  run_cont sess-B - status
  assert_eq "[$tag] status, unknown file vs real id" "off" "$OUT"
  assert_true "[$tag] status, unknown file vs real id: removed" test ! -e "$MODE"

  new_project
  run_cont sess-A - on command
  run_cont - - status
  assert_eq "[$tag] status, real-id file vs unknown" "off" "$OUT"
  assert_true "[$tag] status, real-id file vs unknown: removed" test ! -e "$MODE"

  new_project
  run_cont - - on command
  assert_eq "[$tag] unset session id is stored as unknown" "unknown" "$(field_of "$MODE" session_id)"
  run_cont - - status
  assert_eq "[$tag] status, unknown vs unknown" "on" "$OUT"
  run_cont - - off
  assert_eq "[$tag] off: stdout" "off" "$OUT"
  assert_true "[$tag] off removes the file" test ! -e "$MODE"
  assert_true "[$tag] off writes no halt record" test ! -e "$HALT"

  # 6. malformed or incomplete files are foreign
  for body in 'not json' '{"started_at":"x","source":"command"}' '["sess-A"]' '{"session_id":42}'; do
    new_project; mkdir -p "$PROJ/.stride"; printf '%s\n' "$body" > "$MODE"
    run_cont sess-A - status
    assert_eq "[$tag] status, malformed file <$body>" "off" "$OUT"
    assert_true "[$tag] status, malformed file <$body>: removed" test ! -e "$MODE"
  done

  # 7. a session id that is not an identifier is stored as unknown
  for bad in 'a"b' "$(printf 'a\nb')" '../x' 'a b'; do
    new_project
    run_cont "$bad" - on command
    assert_eq "[$tag] odd session id stored as unknown" "unknown" "$(field_of "$MODE" session_id)"
  done

  # 8. stop removes the file and the loop state; no halt record (Gemini port, as stride-copilot)
  new_project
  run_cont sess-A - on command
  printf '%s\n' '{"needs_review":false}' > "$LOOPF"
  run_cont sess-A - stop
  assert_eq "[$tag] stop: stdout" "stopped" "$OUT"
  assert_eq "[$tag] stop: exit" "0" "$RC"
  assert_true "[$tag] stop removes the mode file" test ! -e "$MODE"
  assert_true "[$tag] stop removes the loop state" test ! -e "$LOOPF"
  assert_true "[$tag] stop writes no halt record" test ! -e "$HALT"
  new_project
  run_cont sess-A - stop
  assert_eq "[$tag] stop with nothing to remove" "stopped|0" "$OUT|$RC"

  # 9. bad arguments
  new_project
  for argv in "" "on" "on loop" "on task" "status x" "stop x" "off x" "start"; do
    # shellcheck disable=SC2086
    run_cont sess-A - $argv
    assert_eq "[$tag] bad args <$argv>: stdout" "$USAGE" "$OUT"
    assert_eq "[$tag] bad args <$argv>: exit" "2" "$RC"
  done
  assert_true "[$tag] bad args write nothing" test ! -e "$MODE"

  # 10. Gemini port: session-id and project-dir precedence (W3006)
  new_project
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=gem-1 CLAUDE_SESSION_ID=cl-1 bash "$CONT" on words 2>/dev/null)
  assert_eq "[$tag] GEMINI_SESSION_ID wins over CLAUDE_SESSION_ID" "gem-1" "$(field_of "$MODE" session_id)"
  new_project
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" CLAUDE_SESSION_ID=cl-1 bash "$CONT" on words 2>/dev/null)
  assert_eq "[$tag] CLAUDE_SESSION_ID is the fallback" "cl-1" "$(field_of "$MODE" session_id)"
  new_project
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID='a b' CLAUDE_SESSION_ID=cl-1 bash "$CONT" on words 2>/dev/null)
  assert_eq "[$tag] an invalid GEMINI_SESSION_ID is unknown, not the CLAUDE id" "unknown" "$(field_of "$MODE" session_id)"
  new_project
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" bash "$CONT" on words 2>/dev/null)
  assert_eq "[$tag] no session id at all is unknown" "unknown" "$(field_of "$MODE" session_id)"
  new_project
  OUT=$(env CLAUDE_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=gem-1 bash "$CONT" on env 2>/dev/null)
  assert_eq "[$tag] CLAUDE_PROJECT_DIR is the project-dir fallback" "on|gem-1" "$OUT|$(field_of "$MODE" session_id)"
  new_project
  local other; other=$(mktemp -d)
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" CLAUDE_PROJECT_DIR="$other" GEMINI_SESSION_ID=gem-1 bash "$CONT" on env 2>/dev/null)
  assert_true "[$tag] GEMINI_PROJECT_DIR wins over CLAUDE_PROJECT_DIR" test -f "$MODE" -a ! -e "$other/.stride/.continuous-mode"
  rm -rf "$other"
}

NO_JQ="" run_suite jq
NO_JQ=1 run_suite sed

echo
echo "test-stride-continuous.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
