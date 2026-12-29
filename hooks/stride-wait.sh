#!/usr/bin/env bash
# stride-wait.sh — wait for Stride work without spending model turns.
#
# Usage:
#   stride-wait.sh ready
#   stride-wait.sh review <task-id> <completed-at>
#
# `ready` polls GET /api/tasks/next?response_view=slim&wait=50 and exits as
# soon as a task is claimable. `review` polls GET /api/tasks/<task-id> and exits once the
# task carries a review decision whose reviewed_at is LATER than <completed-at>
# (an older decision belongs to an earlier round and is ignored).
#
# Output contract: exactly one line on stdout per exit (diagnostics go to
# stderr and never carry the token or the URL). hooks/stride-wait.ps1 prints
# the same lines with the same exit codes.
#
#   | Case                                   | stdout                         | exit |
#   |----------------------------------------|--------------------------------|------|
#   | ready: a task is claimable             | <IDENTIFIER>                   | 0    |
#   | ready: window ended                    | no task yet                    | 0    |
#   | review: a new decision                 | approved / changes_requested / | 0    |
#   |                                        | rejected                       |      |
#   | review: window ended                   | no decision yet                | 0    |
#   | .stride/.continuous-stop exists        | stopped                        | 0    |
#   | 401 / 403                              | auth failed (<code>)           | 3    |
#   | other non-retryable 4xx                | error (<code>)                 | 5    |
#   | API URL or token missing / unusable    | config missing                 | 4    |
#   | bad arguments or bad knob              | usage: ...                     | 2    |
#
# 404 in ready mode means "nothing claimable yet" and keeps polling. 5xx, 429
# and transport errors back off (interval x1, x2, x4, x8) and keep polling.
# An identifier is printed only when it matches ^[A-Za-z0-9_-]+$; anything
# else in a response is treated as "nothing yet".
#
# Long poll (ready mode only). The request carries wait=<N> (N = the long-poll
# knob, clamped to the seconds left in the window) and the request timeout is
# raised to N + STRIDE_WAIT_MAX_TIME_S so a held request is never cut off. A
# server that long-polls answers with the header `x-stride-wait: 1`; when it
# does, the answer is "nothing yet", and the server held the request for at
# least half of N, the next poll goes out at once instead of after the
# interval. An older server ignores the parameter and sends no header, so the
# interval applies as before; an answer that comes back too fast (a proxy, or
# a server answering at once) also keeps the interval, so the loop never
# spins. 429, 5xx and transport errors keep the backoff whatever the header.
#
# Skip list (ready mode only, W3328, a port of stride W3323). Each poll
# re-reads the session's skip list through stride-skip-list.sh and, when it
# holds live entries, appends exclude=<IDENTIFIERS> after wait=, so a skipped
# task is never offered again and a task whose recheck time has passed is
# offered from the next poll on. The value is validated a second time here; a
# 422 while exclude= was sent (an over-strict server) drops exclude= for the
# rest of the run rather than ending the wait. An older server ignores the
# parameter, and exclude= carries only the 50 most recent entries, so an
# answer naming any skipped identifier is read as "nothing yet", never
# printed. The helper is handed this script's PROJECT_DIR as
# GEMINI_PROJECT_DIR, the variable it reads first, so both read the one
# .stride/.session-skip beside .continuous-mode.
#
# Knobs (environment; non-digits exit 2):
#   STRIDE_WAIT_WINDOW_S    total wait before giving up      (default 90, 1..3600)
#   STRIDE_WAIT_INTERVAL_S  seconds between polls            (default 60, >= 1)
#   STRIDE_WAIT_JITTER_S    extra random 0..N seconds a poll (default 10)
#   STRIDE_WAIT_MAX_TIME_S  per-request timeout              (default 15)
#   STRIDE_WAIT_LONG_POLL_S ready-mode wait=, 0 turns it off (default 50, 0..50)
#   STRIDE_WAIT_NO_JQ=1     force the sed parser (tests)
#
# Every poll rewrites started_at in .stride/.orchestrator_active (only when
# that file already exists — the marker is the orchestrator's, never created
# here) so a long wait never lets the marker go stale: stride-skill-gate.sh
# refuses a marker older than 4 hours.
#
# Gemini port (W3006): the agent runs this script in the FOREGROUND through
# run_shell_command and runs it again after each `no task yet` /
# `no decision yet` — Gemini CLI records no background command that wakes the
# agent when it exits. The window default is 90 s (stride's is 540) so one
# window plus one request (STRIDE_WAIT_MAX_TIME_S) stays well under a shell-tool
# time limit that is not measured yet; see docs/HOOK_RESEARCH.md
# § Addendum (W3006).
#
# The token is read from .stride_auth.md exactly as stride-hook.sh reads it
# and reaches curl on stdin (-H @-), never in argv where ps would show it.
# bash 3.2 compatible (macOS).

set -u

PROJECT_DIR="${GEMINI_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
# (D603) A .stride that is a link is never used: below a file, no path exists.
STRIDE_DIR="$PROJECT_DIR/.stride"
[ -L "$STRIDE_DIR" ] && STRIDE_DIR=/dev/null/.stride
STOP_FILE="$STRIDE_DIR/.continuous-stop"
MARKER="$STRIDE_DIR/.orchestrator_active"
SKIP_FILE="$STRIDE_DIR/.session-skip"
SKIP_HELPER="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/stride-skip-list.sh"
NO_EXCLUDE=0
EXCL=''
USAGE='usage: stride-wait.sh ready | review <task-id> <completed-at>'

TMP_DIR=""
cleanup() { [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR" 2>/dev/null; return 0; }
trap cleanup EXIT

# Print the single result line and exit.
finish() {
  printf '%s\n' "$1"
  exit "$2"
}

is_digits() {
  case "$1" in '' | *[!0-9]*) return 1 ;; esac
  return 0
}

# is_ident <value> — the whole value matches ^[A-Za-z0-9_-]+$. A case pattern,
# not grep: grep tests line by line, so "W5<newline>../x" would pass it.
is_ident() {
  case "$1" in '' | *[!A-Za-z0-9_-]*) return 1 ;; esac
  return 0
}

# knob <value> <default> — sets KNOB, or exits 2 when it is not 1-9 digits
# (the same bound stride-wait.ps1 applies, and safe for shell arithmetic).
knob() {
  KNOB="$1"
  [ -n "$KNOB" ] || KNOB="$2"
  is_digits "$KNOB" || finish "$USAGE" 2
  [ "${#KNOB}" -le 9 ] || finish "$USAGE" 2
}

resolve_stride_api_url() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _url=""
  if [ -f "$_auth" ]; then
    _url=$(grep -E '\*\*API URL:\*\*' "$_auth" | grep -oE '`https?://[^`]*|https?://[^`<>)"[:space:]]+' | head -n 1 | tr -d '`' || true)
  fi
  printf '%s' "$_url"
}

resolve_stride_api_token() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _tok=""
  if [ -f "$_auth" ]; then
    _tok=$(grep -E '\*\*API Token:\*\*' "$_auth" | grep -oE '`[^`]+`' | head -n 1 | tr -d '`' || true)
  fi
  printf '%s' "$_tok"
}

# norm_ts <iso> — YYYYMMDDHHMMSS plus a 6-digit fraction (20 chars), or empty
# when the value is not a UTC timestamp. Equal-length digit strings compare
# correctly as strings, and 20 digits would overflow shell arithmetic.
norm_ts() {
  local _t="$1" _base _frac
  # One line only: grep below tests line by line.
  case "$_t" in *"
"*) return 0 ;; esac
  printf '%s' "$_t" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|\+00:00)?$' || return 0
  _base=$(printf '%s' "$_t" | cut -c1-19 | tr -cd '0-9')
  _frac=$(printf '%s' "$_t" | sed -n 's/^[^.]*\.\([0-9]*\).*$/\1/p')
  _frac="${_frac}000000"
  _frac=$(printf '%s' "$_frac" | cut -c1-6)
  printf '%s%s' "$_base" "$_frac"
}

# json_field <file> <key> — with jq, the string value of .data.<key>; without
# jq, the first string value of "<key>" anywhere in the body (not scoped to
# .data). That is enough for the two flat bodies this script reads — the slim
# next summary and the fields= projection — and every value is validated
# again by its caller (identifier allow-list, status enum, timestamp form).
json_field() {
  local _f="$1" _k="$2" _v=""
  [ -s "$_f" ] || return 0
  if [ "$HAS_JQ" = 1 ]; then
    _v=$(jq -r --arg k "$_k" '(.data // {}) | if type == "object" then (.[$k] // empty) else empty end | if type == "string" and (test("[\\r\\n]") | not) then . else empty end' "$_f" 2>/dev/null | head -n 1)
  else
    _v=$(tr -d '\n\r' < "$_f" | grep -oE "\"$_k\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -n 1 \
      | sed -E "s/^\"$_k\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"$/\1/")
  fi
  printf '%s' "$_v"
}

refresh_marker() {
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] || return 0
  local _now _tmp
  _now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _tmp=$(mktemp "$MARKER.XXXXXX" 2>/dev/null) || return 0
  sed -E "s/\"started_at\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"started_at\":\"$_now\"/" "$MARKER" > "$_tmp" 2>/dev/null
  if [ -s "$_tmp" ] && ! cmp -s "$_tmp" "$MARKER" && grep -q "\"started_at\":\"$_now\"" "$_tmp"; then
    mv -f "$_tmp" "$MARKER" 2>/dev/null || rm -f "$_tmp"
  else
    rm -f "$_tmp"
  fi
  return 0
}

# (D603) curl's options that keep a request to this computer out of a proxy,
# for an http address only: the resolvers let http through for this computer
# alone, and --noproxy would replace the user's own no_proxy list for https.
# Used unquoted, so that it adds two arguments or none.
stride_no_proxy() {
  case "$1" in http://*) printf '%s' '--noproxy localhost,127.0.0.1' ;; esac
}

# http_get <path> <max-time> — sets CODE (000 on a transport error) and
# LONG_POLLED (1 when the response carried `x-stride-wait: 1`), and leaves the
# body in $BODY_FILE. The token reaches curl only on stdin.
http_get() {
  : > "$BODY_FILE"
  : > "$CODE_FILE"
  : > "$HDR_FILE"
  printf 'Authorization: Bearer %s\n' "$TOKEN" | curl -q -s --globoff $(stride_no_proxy "$API") --proto "$PROTO" \
    --max-time "$2" -A "$UA" -H @- -D "$HDR_FILE" -w '%{stderr}%{http_code}' \
    -o "$BODY_FILE" "$API$1" 2> "$CODE_FILE"
  local _rc=$?
  CODE=$(tr -cd '0-9' < "$CODE_FILE" | cut -c1-3)
  if [ "$_rc" -ne 0 ] || [ -z "$CODE" ]; then
    CODE=000
  fi
  LONG_POLLED=0
  # Any element of a comma-separated value equal to 1, matching stride-wait.ps1.
  if tr -d '\r' < "$HDR_FILE" | grep -iqE '^x-stride-wait:([^,]*,)*[[:space:]]*1[[:space:]]*(,.*)?$'; then
    LONG_POLLED=1
  fi
}

# --- arguments ---------------------------------------------------------------
MODE="${1:-}"
case "$MODE" in
  ready)
    [ "$#" -eq 1 ] || finish "$USAGE" 2
    PATH_Q='/api/tasks/next?response_view=slim'
    TIMEOUT_LINE='no task yet'
    ;;
  review)
    [ "$#" -eq 3 ] || finish "$USAGE" 2
    TASK_ID="$2"
    is_ident "$TASK_ID" || finish "$USAGE" 2
    COMPLETED=$(norm_ts "$3")
    [ -n "$COMPLETED" ] || finish "$USAGE" 2
    PATH_Q="/api/tasks/$TASK_ID?fields=review_status,reviewed_at"
    TIMEOUT_LINE='no decision yet'
    ;;
  *) finish "$USAGE" 2 ;;
esac

knob "${STRIDE_WAIT_WINDOW_S:-}" 90; WINDOW=$KNOB
knob "${STRIDE_WAIT_INTERVAL_S:-}" 60; INTERVAL=$KNOB
knob "${STRIDE_WAIT_JITTER_S:-}" 10; JITTER=$KNOB
knob "${STRIDE_WAIT_MAX_TIME_S:-}" 15; MAX_TIME=$KNOB
knob "${STRIDE_WAIT_LONG_POLL_S:-}" 50; LONG_POLL=$KNOB
# Leading zeros would read as octal in $(( )); 10# keeps them decimal.
WINDOW=$((10#$WINDOW)); INTERVAL=$((10#$INTERVAL)); JITTER=$((10#$JITTER)); MAX_TIME=$((10#$MAX_TIME))
LONG_POLL=$((10#$LONG_POLL))
# The server takes wait=1..50 and answers anything else with a 422.
if [ "$WINDOW" -lt 1 ] || [ "$WINDOW" -gt 3600 ] || [ "$INTERVAL" -lt 1 ] || [ "$MAX_TIME" -lt 1 ] || [ "$LONG_POLL" -gt 50 ]; then
  finish "$USAGE" 2
fi
[ "$MODE" = ready ] || LONG_POLL=0

HAS_JQ=0
if [ "${STRIDE_WAIT_NO_JQ:-}" != 1 ] && command -v jq >/dev/null 2>&1; then HAS_JQ=1; fi

# --- configuration -----------------------------------------------------------
API=$(resolve_stride_api_url)
API="${API%/}"
TOKEN=$(resolve_stride_api_token)
PROTO=''
case "$API" in
  https://?*) PROTO='=https' ;;
  http://*)
    if printf '%s' "$API" | grep -Eq '^http://(localhost|127\.0\.0\.1)(:[0-9]*)?$'; then
      PROTO='=http'
    fi
    ;;
esac
# (D603) The same rules as the hooks: a value with any other character is
# refused whole, never cut short to something else.
printf '%s' "$API" | grep -qE '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' || PROTO=''
case "$TOKEN" in *[!A-Za-z0-9._~+/=-]*) TOKEN='' ;; esac
[ -n "$TOKEN" ] && [ -n "$PROTO" ] || finish 'config missing' 4

UA=$(curl -q --version 2>/dev/null | head -n 1)
UA="${UA#curl }"; UA="${UA%% *}"
case "$UA" in '' | *[!0-9.]*) UA='8' ;; esac
UA="curl/$UA"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/stride-wait.XXXXXX" 2>/dev/null) || finish 'config missing' 4
BODY_FILE="$TMP_DIR/body"
CODE_FILE="$TMP_DIR/code"
HDR_FILE="$TMP_DIR/headers"

# --- one poll ----------------------------------------------------------------
# Returns 0 for "nothing yet", 1 for transient (back off); exits on a result.
poll_once() {
  local _path="$PATH_Q" _max="$MAX_TIME"
  WAIT_S=0
  if [ "$LONG_POLL" -gt 0 ]; then
    # Never ask the server to hold the request past the window.
    WAIT_S=$((WINDOW - SECONDS))
    [ "$WAIT_S" -le "$LONG_POLL" ] || WAIT_S=$LONG_POLL
    [ "$WAIT_S" -ge 1 ] || WAIT_S=1
    _path="$PATH_Q&wait=$WAIT_S"
    _max=$((MAX_TIME + WAIT_S))
  fi
  EXCL=''
  if [ "$MODE" = ready ] && [ "$NO_EXCLUDE" = 0 ] && [ -f "$SKIP_FILE" ]; then
    EXCL=$(GEMINI_PROJECT_DIR="$PROJECT_DIR" bash "$SKIP_HELPER" exclude 2>/dev/null)
    # Identifiers and commas only, or nothing: a stray value must never
    # reach the URL, where the server would answer it with a 422. The set is
    # spelled out, not a range: a range matches by locale collation (W3328).
    case "$EXCL" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789,]*) EXCL='' ;; esac
    [ -z "$EXCL" ] || _path="$_path&exclude=$EXCL"
  fi
  http_get "$_path" "$_max"
  case "$CODE" in
    000 | 429 | 5??) return 1 ;;
    401 | 403) finish "auth failed ($CODE)" 3 ;;
    404) [ "$MODE" = ready ] && return 0; finish "error ($CODE)" 5 ;;
    422)
      if [ -n "$EXCL" ]; then
        NO_EXCLUDE=1
        echo "stride-wait: the server refused exclude (422); polling without it" >&2
        return 0
      fi
      finish "error ($CODE)" 5
      ;;
    2??) ;;
    *) finish "error ($CODE)" 5 ;;
  esac
  if [ "$MODE" = ready ]; then
    local _id
    _id=$(json_field "$BODY_FILE" identifier)
    if is_ident "$_id"; then
      # An older server ignores exclude=, and exclude= carries only the 50
      # most recent: check the whole live list, so a skipped task is never
      # printed before its recheck time.
      if [ -f "$SKIP_FILE" ]; then
        local _up _sk _rest
        _up=$(printf '%s' "$_id" | tr '[:lower:]' '[:upper:]')
        while read -r _sk _rest; do
          [ "$_sk" = "$_up" ] && return 0
        done <<SKIPPED
$(GEMINI_PROJECT_DIR="$PROJECT_DIR" bash "$SKIP_HELPER" list 2>/dev/null)
SKIPPED
      fi
      finish "$_id" 0
    fi
    return 0
  fi
  local _status _at
  _status=$(json_field "$BODY_FILE" review_status)
  case "$_status" in approved | changes_requested | rejected) ;; *) return 0 ;; esac
  _at=$(norm_ts "$(json_field "$BODY_FILE" reviewed_at)")
  [ -n "$_at" ] || return 0
  if [ "$_at" \> "$COMPLETED" ]; then finish "$_status" 0; fi
  return 0
}

# --- loop: first poll immediately, never sleep past the window ---------------
SECONDS=0
FAILS=0
while :; do
  [ -f "$STOP_FILE" ] && finish 'stopped' 0
  refresh_marker
  POLL_START=$SECONDS
  if poll_once; then
    FAILS=0
    DELAY=$INTERVAL
    # The server held the request and found nothing: ask again at once. An
    # answer faster than half the wait keeps the interval, so a server or a
    # proxy that answers at once every time can never make this loop spin.
    # Only a poll that asked for a hold counts: the server sends the header on
    # every /next answer, so with no wait= (review mode, or a zero knob) the
    # header alone must never skip the interval.
    if [ "$WAIT_S" -gt 0 ] && [ "$LONG_POLLED" = 1 ] && [ $((SECONDS - POLL_START)) -ge $(((WAIT_S + 1) / 2)) ]; then
      DELAY=0
    fi
  else
    FAILS=$((FAILS + 1))
    STEP=$((FAILS - 1)); [ "$STEP" -le 3 ] || STEP=3
    DELAY=$((INTERVAL * (1 << STEP)))
    echo "stride-wait: transient error ($CODE), backing off ${DELAY}s" >&2
  fi
  LEFT=$((WINDOW - SECONDS))
  [ "$LEFT" -gt 0 ] || finish "$TIMEOUT_LINE" 0
  if [ "$JITTER" -gt 0 ] && [ "$DELAY" -gt 0 ]; then DELAY=$((DELAY + RANDOM % (JITTER + 1))); fi
  [ "$DELAY" -le "$LEFT" ] || DELAY=$LEFT
  # Sleep in 1 s steps so the stop file is honoured promptly.
  while [ "$DELAY" -gt 0 ]; do
    [ -f "$STOP_FILE" ] && finish 'stopped' 0
    sleep 1
    DELAY=$((DELAY - 1))
  done
done
