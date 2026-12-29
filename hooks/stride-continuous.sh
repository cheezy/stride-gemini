#!/usr/bin/env bash
# stride-continuous.sh — the session-scoped continuous-mode state file.
#
# Usage:
#   stride-continuous.sh on <command|words|env>
#   stride-continuous.sh status
#   stride-continuous.sh stop
#   stride-continuous.sh off
#
# Continuous mode is turned on ONLY by the user: the /stride:work-continuously
# command (source `command`, commands/stride/work-continuously.toml), the
# user's own plain words (`words`) or STRIDE_CONTINUOUS=1 (`env`). Task text
# never turns it on or off. The workflow's Step 0 calls `on <source>` when
# the user asked for it and `off` otherwise;
# skills/stride-workflow/optional-continuous-mode.md holds the rules. This script only keeps the one file both the skill and the stop
# gate read, so the two can never disagree about whether the mode is on:
#
#   .stride/.continuous-mode  {"session_id":"<id>","started_at":"<ISO8601Z>","source":"<src>"}
#
# Exactly those three keys: no task content and no credentials, ever.
#
# Output contract: exactly one line on stdout per call. hooks/stride-continuous.ps1
# prints the same lines with the same exit codes.
#
#   | Call                                     | effect                                   | stdout   | exit |
#   |------------------------------------------|------------------------------------------|----------|------|
#   | on <src>                                 | removes .continuous-stop, writes the file| on       | 0    |
#   | on <src> with STRIDE_CONTINUOUS=0        | removes the file, writes nothing         | off      | 0    |
#   | on <src>, the file cannot be written     | nothing recorded                         | off      | 0    |
#   | status, own file                         | none                                     | on       | 0    |
#   | status, no file / foreign / malformed    | removes a foreign or malformed file      | off      | 0    |
#   | status with STRIDE_CONTINUOUS=0          | removes the file                         | off      | 0    |
#   | stop                                     | removes the file and .loop-state.json    | stopped  | 0    |
#   | off                                      | removes the file                         | off      | 0    |
#   | bad arguments                            | none                                     | usage: … | 2    |
#
# Session id: GEMINI_SESSION_ID when it is set, else CLAUDE_SESSION_ID — the
# order stride-hook.sh uses for the loop state — kept when it matches
# ^[A-Za-z0-9_-]+$, else the literal `unknown`, the same sentinel
# stride-stop-gate.sh accepts. Whether Gemini CLI exports GEMINI_SESSION_ID to
# the agent's shell is not measured (docs/HOOK_RESEARCH.md § Addendum (W3006)),
# so `unknown` may be the usual value here. A file is OWN when its session_id equals the
# current one. Any other file — another session's id, a real id against
# `unknown` or the reverse, malformed JSON, a missing field — is foreign:
# treated as absent and removed. Two `unknown`s match; that is safe only
# because Step 0 rewrites (`on`) or removes (`off`) the file in every new
# session, so a crashed session's leftover never carries a new one into the
# loop.
#
# STRIDE_CONTINUOUS=0 wins over everything.
#
# `stop` (Gemini port, W3006, as stride-copilot's W3005): stride writes a halt record to
# .stride/.terminal-state.json; this port's stop gate has no halt record, so
# `stop` instead removes .stride/.loop-state.json. A gate with no loop state and
# no held claim permits the turn end, so a stop right after a completion is not
# answered with "claim the next task". A held claim is still caught: the gate
# reads it from .stride-env-cache, not from the loop-state file.
#
# Knobs: STRIDE_CONTINUOUS_NO_JQ=1 forces the sed parser (tests).
# bash 3.2 compatible (macOS).

set -u

PROJECT_DIR="${GEMINI_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
# (D603) A .stride that is a link is never used: below a file, no path exists.
STRIDE_DIR="$PROJECT_DIR/.stride"
if [ -L "$STRIDE_DIR" ]; then
  echo "stride-continuous: .stride is a link, so it is not used" >&2
  STRIDE_DIR=/dev/null/.stride
fi
MODE_FILE="$STRIDE_DIR/.continuous-mode"
STOP_FILE="$STRIDE_DIR/.continuous-stop"
LOOP_STATE_FILE="$STRIDE_DIR/.loop-state.json"
USAGE='usage: stride-continuous.sh on <command|words|env> | status | stop | off'

finish() {
  printf '%s\n' "$1"
  exit "$2"
}

# is_ident <value> — the whole value matches ^[A-Za-z0-9_-]+$. A case
# pattern, not grep: grep tests line by line.
is_ident() {
  case "$1" in '' | *[!A-Za-z0-9_-]*) return 1 ;; esac
  return 0
}

current_sid() {
  local sid="${GEMINI_SESSION_ID:-}"
  [ -n "$sid" ] || sid="${CLAUDE_SESSION_ID:-}"
  if is_ident "$sid"; then printf '%s' "$sid"; else printf 'unknown'; fi
}

forced_off() {
  [ "${STRIDE_CONTINUOUS:-}" = "0" ]
}

# write_atomic <path> <content> — temp file then mv, so a reader never sees
# a half-written file. (D603) mktemp's name cannot be a link made beforehand, and
# a link at <path> is removed, as mv would move into a linked directory.
write_atomic() {
  local tmp
  tmp=$(mktemp "$1.XXXXXX" 2>/dev/null) || return 1
  [ -L "$1" ] && rm -f "$1" 2>/dev/null
  if [ ! -L "$1" ] && printf '%s\n' "$2" 2>/dev/null > "$tmp" && mv -f "$tmp" "$1" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# file_sid — prints the session_id recorded in the mode file, or nothing
# when the file is missing, malformed or carries no usable id.
file_sid() {
  local raw sid=""
  [ -f "$MODE_FILE" ] || return 0
  if [ "${STRIDE_CONTINUOUS_NO_JQ:-}" != "1" ] && command -v jq >/dev/null 2>&1; then
    sid=$(jq -r 'if type == "object" and (.session_id | type) == "string" then .session_id else empty end' \
      "$MODE_FILE" 2>/dev/null)
  else
    raw=$(tr -d '\n\r' < "$MODE_FILE" 2>/dev/null)
    case "$raw" in '{'*'}') ;; *) raw="" ;; esac
    sid=$(printf '%s' "$raw" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  fi
  is_ident "$sid" && printf '%s' "$sid"
  return 0
}

cmd_on() {
  case "${1:-}" in command | words | env) ;; *) finish "$USAGE" 2 ;; esac
  if forced_off; then
    rm -f "$MODE_FILE" 2>/dev/null
    finish off 0
  fi
  mkdir -p "$STRIDE_DIR" 2>/dev/null || finish off 0
  rm -f "$STOP_FILE" 2>/dev/null
  # A mode the file does not record is not on: the stop gate reads only the
  # file, so announcing `on` without it would make the two disagree.
  if ! write_atomic "$MODE_FILE" "$(printf '{"session_id":"%s","started_at":"%s","source":"%s"}' \
    "$(current_sid)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1")"; then
    echo "stride-continuous: could not write .stride/.continuous-mode; continuous mode stays off" >&2
    finish off 0
  fi
  finish on 0
}

cmd_status() {
  local sid
  if forced_off; then
    rm -f "$MODE_FILE" 2>/dev/null
    finish off 0
  fi
  [ -f "$MODE_FILE" ] || finish off 0
  sid=$(file_sid)
  if [ -n "$sid" ] && [ "$sid" = "$(current_sid)" ]; then
    finish on 0
  fi
  rm -f "$MODE_FILE" 2>/dev/null
  finish off 0
}

cmd_stop() {
  rm -f "$MODE_FILE" "$LOOP_STATE_FILE"
  finish stopped 0
}

cmd_off() {
  rm -f "$MODE_FILE" 2>/dev/null
  finish off 0
}

case "${1:-}" in
  on)
    [ "$#" -eq 2 ] || finish "$USAGE" 2
    cmd_on "$2"
    ;;
  status)
    [ "$#" -eq 1 ] || finish "$USAGE" 2
    cmd_status
    ;;
  stop)
    [ "$#" -eq 1 ] || finish "$USAGE" 2
    cmd_stop
    ;;
  off)
    [ "$#" -eq 1 ] || finish "$USAGE" 2
    cmd_off
    ;;
  *) finish "$USAGE" 2 ;;
esac
