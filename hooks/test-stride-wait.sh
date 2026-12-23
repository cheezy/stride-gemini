#!/usr/bin/env bash
# test-stride-wait.sh — tests for stride-wait.sh
#
# Each test builds an isolated temp project with a fake .stride_auth.md and a
# stateful PATH-shim `curl`. The shim answers each call from a scripted list
# (`<code> <body>` per line, or `rc=<n>` for a transport failure; the last
# line repeats), logs its argv and its stdin, and counts calls. The real
# 60 s interval is shortened with STRIDE_WAIT_INTERVAL_S / _JITTER_S /
# _WINDOW_S, so the suite runs in well under a minute.
#
# Run: bash hooks/test-stride-wait.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WAIT="$SCRIPT_DIR/stride-wait.sh"

if [ ! -x "$WAIT" ]; then
  echo "FATAL: $WAIT is not executable" >&2
  exit 1
fi

# Hermetic: nothing inherited may steer the script under test.
unset STRIDE_WAIT_WINDOW_S STRIDE_WAIT_INTERVAL_S STRIDE_WAIT_JITTER_S \
  STRIDE_WAIT_MAX_TIME_S STRIDE_WAIT_LONG_POLL_S STRIDE_WAIT_NO_JQ CLAUDE_PROJECT_DIR GEMINI_PROJECT_DIR

PASS=0
FAIL=0
RED=$(printf '\033[31m')
GREEN=$(printf '\033[32m')
RESET=$(printf '\033[0m')

FAKE_TOKEN='FAKE_wait_token_123'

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

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-wait.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

# new_project — fresh project dir ($PROJ) and stub dir ($STUB).
new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  STUB=$(mktemp -d "$TMP_ROOT/stub.XXXXXX")
  mkdir -p "$PROJ/.stride"
  {
    echo '# Stride API Authentication'
    echo '- **API URL:** `https://stride.test`'
    echo "- **API Token:** \`$FAKE_TOKEN\`"
  } > "$PROJ/.stride_auth.md"
  : > "$STUB/responses"
  cat > "$STUB/curl" <<'STUBEOF'
#!/usr/bin/env bash
d="$(cd "$(dirname "$0")" && pwd)"
if [ "${1:-}" = "--version" ]; then echo "curl 8.7.1 (stub)"; exit 0; fi
out=""; hdr=""; prev=""; url=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  [ "$prev" = "-D" ] && hdr="$a"
  prev="$a"; url="$a"
done
printf '%s\n' "$*" >> "$d/args"
cat >> "$d/stdin"
n=$(cat "$d/n" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$d/n"
line=$(sed -n "${n}p" "$d/responses")
[ -n "$line" ] || line=$(tail -n 1 "$d/responses")
case "$line" in rc=*) exit "${line#rc=}" ;; esac
# A leading `+` is a long-polling server: it sends `x-stride-wait: 1` and holds
# the request for the wait= it was asked for. A leading `!` sends the header
# but answers at once (a server or proxy that never holds the request). A
# leading `~` holds the request for wait= but sends no header (a slow server or
# proxy that is not long-polling). A leading `*` holds and sends the header as a
# folded list, `x-stride-wait: 1, 1`.
lp=""; hv="x-stride-wait: 1"
case "$line" in
  +*) lp=hold; line="${line#+}" ;;
  '!'*) lp=instant; line="${line#!}" ;;
  '~'*) lp=hold; hv=""; line="${line#\~}" ;;
  '*'*) lp=hold; hv="x-stride-wait: 1, 1"; line="${line#\*}" ;;
esac
if [ -n "$lp" ]; then
  if [ -n "$hdr" ] && [ -n "$hv" ]; then
    printf 'HTTP/1.1 200 OK\r\n%s\r\n\r\n' "$hv" > "$hdr"
  elif [ -n "$hdr" ]; then
    printf 'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n\r\n' > "$hdr"
  fi
  w=$(printf '%s' "$url" | sed -n 's/.*[?&]wait=\([0-9]*\).*/\1/p')
  [ "$lp" = hold ] && [ -n "$w" ] && sleep "$w"
elif [ -n "$hdr" ]; then
  printf 'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n\r\n' > "$hdr"
fi
code="${line%% *}"
body=""
[ "$code" = "$line" ] || body="${line#* }"
[ -n "$out" ] && printf '%s' "$body" > "$out"
printf '%s' "$code" >&2
exit 0
STUBEOF
  chmod +x "$STUB/curl"
}

respond() { printf '%s\n' "$@" > "$STUB/responses"; }

# run_wait <args...> — runs the script; sets OUT, RC, CALLS, ELAPSED.
# Extra env (e.g. STRIDE_WAIT_WINDOW_S) is passed by the caller via `env`.
run_wait() {
  local _start=$SECONDS
  OUT=$(PATH="$STUB:$PATH" GEMINI_PROJECT_DIR="$PROJ" \
    STRIDE_WAIT_INTERVAL_S="${T_INTERVAL:-1}" STRIDE_WAIT_JITTER_S=0 \
    STRIDE_WAIT_WINDOW_S="${T_WINDOW:-3}" STRIDE_WAIT_NO_JQ="${T_NO_JQ:-}" \
    STRIDE_WAIT_LONG_POLL_S="${T_LONG_POLL:-}" \
    bash "$WAIT" "$@" 2>"$STUB/stderr")
  RC=$?
  ELAPSED=$((SECONDS - _start))
  CALLS=$(cat "$STUB/n" 2>/dev/null || echo 0)
}

lines_of() { printf '%s\n' "$1" | wc -l | tr -d ' '; }

# --- T1 ----------------------------------------------------------------------
test_ready_prints_identifier() {
  local label="ready mode prints the identifier when /api/tasks/next returns one${T_SUFFIX:-}"
  new_project
  respond '404 {"error":"none"}' '404 {"error":"none"}' '200 {"data":{"identifier":"W42","type":"work"}}'
  T_WINDOW=10 run_wait ready
  assert_eq "$label: stdout" "W42" "$OUT"
  assert_eq "$label: exit" 0 "$RC"
  assert_eq "$label: calls" 3 "$CALLS"
  assert_eq "$label: one line" 1 "$(lines_of "$OUT")"
}

# --- T2 ----------------------------------------------------------------------
test_ready_window_ends() {
  local label="ready mode prints \`no task yet\` after the window with nothing claimable${T_SUFFIX:-}"
  new_project
  respond '404 {"error":"none"}'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: stdout" "no task yet" "$OUT"
  assert_eq "$label: exit" 0 "$RC"
  assert_true "$label: ends within window+2s" [ "$ELAPSED" -le 4 ]

  new_project; respond '200'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: empty 200 body is nothing yet" "no task yet" "$OUT"

  new_project; respond '200 {"data":{}}'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: 200 without .data.identifier is nothing yet" "no task yet" "$OUT"

  new_project; respond '200 {"data":{"identifier":"W1;rm -rf"}}'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: unsafe identifier is never printed" "no task yet" "$OUT"

  new_project; respond '200 {"data":{"identifier":"W1\n"}}'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: identifier with a trailing newline is never printed" "no task yet" "$OUT"

  new_project; respond '200 {"data":{"parent_identifier":"G9"}}'
  T_WINDOW=2 run_wait ready
  assert_eq "$label: parent_identifier is not the identifier" "no task yet" "$OUT"

  new_project; respond '404 {"error":"none"}'
  # Three seconds, not one: a clock tick during the first poll of a loaded machine
  # ends a one-second window before the second poll.
  T_WINDOW=3 T_INTERVAL=30 run_wait ready
  assert_eq "$label: window shorter than one interval" "no task yet" "$OUT"
  assert_eq "$label: window shorter than one interval polls twice" 2 "$CALLS"
  assert_true "$label: window shorter than one interval ends promptly" [ "$ELAPSED" -le 10 ]
}

# --- T3 ----------------------------------------------------------------------
test_review_newer_decision() {
  local label="review mode prints approved only when reviewed_at is after the completion time${T_SUFFIX:-}"
  new_project
  respond '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:02:54"}}' \
    '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:02:55"}}' \
    '200 {"data":{"id":1,"identifier":"W5","review_status":"approved","reviewed_at":"2026-12-03T00:05:00Z"}}'
  T_WINDOW=10 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: stdout" "approved" "$OUT"
  assert_eq "$label: exit" 0 "$RC"
  assert_eq "$label: older and equal times are skipped" 3 "$CALLS"

  new_project
  respond '200 {"data":{"review_status":"rejected","reviewed_at":"2026-12-03T00:02:55.5"}}'
  run_wait review W5 2026-12-03T00:02:55Z
  assert_eq "$label: a fractional second later counts" "rejected" "$OUT"

  new_project
  respond '200 {"data":{"review_status":"changes_requested","reviewed_at":"2026-12-04T10:00:00Z"}}'
  run_wait review 10127 2026-12-03T00:02:55
  assert_eq "$label: changes_requested is a decision" "changes_requested" "$OUT"
  assert_true "$label: requests the projected fields" grep -q '/api/tasks/10127?fields=review_status,reviewed_at' "$STUB/args"
}

# --- T4 ----------------------------------------------------------------------
test_review_ignores_stale() {
  local label="review mode ignores a stale changes_requested from an earlier round${T_SUFFIX:-}"
  new_project
  respond '200 {"data":{"review_status":"changes_requested","reviewed_at":"2026-12-01T09:00:00"}}'
  T_WINDOW=2 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: stdout" "no decision yet" "$OUT"
  assert_eq "$label: exit" 0 "$RC"

  new_project
  respond '200 {"data":{"review_status":"approved","reviewed_at":null}}'
  T_WINDOW=2 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: null reviewed_at is not a decision" "no decision yet" "$OUT"

  new_project
  respond '200 {"data":{"review_status":"pending","reviewed_at":"2026-12-09T00:00:00"}}'
  T_WINDOW=2 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: an unknown status is not a decision" "no decision yet" "$OUT"
}

# --- T5 ----------------------------------------------------------------------
test_stop_file() {
  local label="the stop file makes either mode exit at the next poll"
  new_project; respond '404 {}'
  : > "$PROJ/.stride/.continuous-stop"
  run_wait ready
  assert_eq "$label: ready, present at start" "stopped" "$OUT"
  assert_eq "$label: ready, exit" 0 "$RC"
  assert_eq "$label: ready, no request made" 0 "$CALLS"

  new_project; respond '200 {"data":{}}'
  : > "$PROJ/.stride/.continuous-stop"
  run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: review, present at start" "stopped" "$OUT"

  new_project; respond '404 {}'
  ( sleep 2; : > "$PROJ/.stride/.continuous-stop" ) &
  T_WINDOW=30 T_INTERVAL=20 run_wait ready
  wait
  assert_eq "$label: created while waiting" "stopped" "$OUT"
  assert_true "$label: created while waiting ends promptly" [ "$ELAPSED" -le 5 ]
}

# --- T6 ----------------------------------------------------------------------
test_auth_failure() {
  local label="401 exits non-zero without retrying"
  new_project; respond '401 {"error":"Invalid API token"}'
  T_WINDOW=10 run_wait ready
  assert_eq "$label: stdout" "auth failed (401)" "$OUT"
  assert_eq "$label: exit" 3 "$RC"
  assert_eq "$label: exactly one request" 1 "$CALLS"

  new_project; respond '403 {}'
  T_WINDOW=10 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: 403" "auth failed (403)" "$OUT"
  assert_eq "$label: 403 exit" 3 "$RC"

  new_project; respond '404 {"error":"not found"}'
  T_WINDOW=10 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: review 404 is not retried" "error (404)" "$OUT"
  assert_eq "$label: review 404 exit" 5 "$RC"
  assert_eq "$label: review 404 one request" 1 "$CALLS"

  new_project; respond '422 {}'
  T_WINDOW=10 run_wait ready
  assert_eq "$label: 422 is not retried" "error (422)" "$OUT"
  assert_eq "$label: 422 exit" 5 "$RC"
}

# --- T7 ----------------------------------------------------------------------
test_backoff() {
  local label="5xx and connection errors back off and keep polling"
  new_project
  respond '503 {}' 'rc=7' '429 {}' '200 {"data":{"identifier":"W7"}}'
  T_WINDOW=30 run_wait ready
  assert_eq "$label: stdout" "W7" "$OUT"
  assert_eq "$label: exit" 0 "$RC"
  assert_eq "$label: calls" 4 "$CALLS"
  assert_true "$label: delays grow 1+2+4s" [ "$ELAPSED" -ge 7 ]
  assert_eq "$label: three backoff notices on stderr" 3 "$(grep -c 'backing off' "$STUB/stderr")"
  assert_true "$label: stderr never names the URL" sh -c "! grep -q 'stride.test' '$STUB/stderr'"
}

# --- T8 ----------------------------------------------------------------------
test_marker_refresh() {
  local label="each poll refreshes the orchestrator marker's started_at"
  new_project; respond '404 {}'
  printf '{"session_id":"sess-1","started_at":"2020-01-01T00:00:00Z","pid":4242}\n' > "$PROJ/.stride/.orchestrator_active"
  T_WINDOW=2 run_wait ready
  local m; m=$(cat "$PROJ/.stride/.orchestrator_active")
  assert_true "$label: started_at moved off the old value" sh -c "! printf '%s' '$m' | grep -q 2020-01-01"
  assert_true "$label: started_at is a current UTC stamp" sh -c "printf '%s' '$m' | grep -q \"\\\"started_at\\\":\\\"$(date -u +%Y-%m-%d)T\""
  assert_true "$label: session_id and pid kept" sh -c "printf '%s' '$m' | grep -q '\"session_id\":\"sess-1\"' && printf '%s' '$m' | grep -q '\"pid\":4242'"
  assert_true "$label: no temp file left" sh -c "[ \$(ls -A '$PROJ/.stride' | grep -c orchestrator_active) -eq 1 ]"

  new_project; respond '404 {}'
  T_WINDOW=1 run_wait ready
  assert_true "$label: no marker is never created" [ ! -e "$PROJ/.stride/.orchestrator_active" ]

  new_project; respond '404 {}'
  printf '{"session_id":"x"}\n' > "$PROJ/.stride/.orchestrator_active"
  T_WINDOW=1 run_wait ready
  assert_eq "$label: marker without started_at left alone" '{"session_id":"x"}' "$(cat "$PROJ/.stride/.orchestrator_active")"
}

# --- long poll ---------------------------------------------------------------
# first_max_time / first_wait — the value of `--max-time N` or `wait=N` in the
# first logged curl call.
first_max_time() { head -n 1 "$STUB/args" | sed -n 's/.*--max-time \([0-9]*\).*/\1/p'; }
first_wait() { head -n 1 "$STUB/args" | sed -n 's/.*[?&]wait=\([0-9]*\).*/\1/p'; }

test_long_poll() {
  local label="with the header, the script polls again without sleeping"
  new_project
  respond '+404 {}' '+404 {}' '200 {"data":{"identifier":"W9"}}'
  T_LONG_POLL=2 T_INTERVAL=30 T_WINDOW=20 run_wait ready
  assert_eq "$label: stdout" "W9" "$OUT"
  assert_eq "$label: calls" 3 "$CALLS"
  assert_true "$label: two held polls, no 30 s sleep" [ "$ELAPSED" -le 7 ]
  assert_eq "$label: asks the server to hold the request" 2 "$(first_wait)"

  new_project; respond '+404 {}'
  T_LONG_POLL=2 T_INTERVAL=30 T_WINDOW=7 run_wait ready
  assert_eq "$label: window still ends with nothing" "no task yet" "$OUT"
  assert_true "$label: keeps polling through the window" [ "$CALLS" -ge 3 ]
  assert_true "$label: wait is clamped to the window" [ "$ELAPSED" -le 9 ]
  assert_true "$label: no wait= ever asks past the window" \
    sh -c "! sed -n 's/.*[?&]wait=\([0-9]*\).*/\1/p' '$STUB/args' | grep -qvE '^[1-2]\$'"

  label="without the header, the script sleeps the interval as before"
  new_project
  respond '404 {}' '200 {"data":{"identifier":"W9"}}'
  T_INTERVAL=3 T_WINDOW=20 run_wait ready
  assert_eq "$label: stdout" "W9" "$OUT"
  assert_eq "$label: calls" 2 "$CALLS"
  assert_true "$label: slept the 3 s interval" [ "$ELAPSED" -ge 3 ]
  assert_true "$label: still sends wait= (an old server ignores it)" grep -q 'next?response_view=slim&wait=' "$STUB/args"

  new_project; respond '404 {}'
  T_INTERVAL=30 T_WINDOW=3 run_wait ready
  assert_eq "$label: one interval-bound poll after the first" 2 "$CALLS"

  # A server or proxy that holds the request but sends no header is not
  # long-polling: the interval is still slept even though the hold guard alone
  # would skip it. This is the case that pins the header check.
  new_project
  respond '~404 {}' '200 {"data":{"identifier":"W9"}}'
  T_LONG_POLL=2 T_INTERVAL=4 T_WINDOW=30 run_wait ready
  assert_eq "$label: held with no header still finds the task" "W9" "$OUT"
  assert_true "$label: held with no header still sleeps the interval" [ "$ELAPSED" -ge 6 ]
  new_project; respond '~404 {}'
  T_LONG_POLL=2 T_INTERVAL=30 T_WINDOW=5 run_wait ready
  assert_eq "$label: held with no header polls no more than the interval allows" 2 "$CALLS"

  label="a folded x-stride-wait: 1, 1 header counts as long-polling, as in the PowerShell twin"
  new_project
  respond '*404 {}' '*404 {}' '200 {"data":{"identifier":"W9"}}'
  T_LONG_POLL=2 T_INTERVAL=30 T_WINDOW=20 run_wait ready
  assert_eq "$label: stdout" "W9" "$OUT"
  assert_eq "$label: calls" 3 "$CALLS"
  assert_true "$label: no 30 s sleep" [ "$ELAPSED" -le 7 ]

  label="a header with an instant answer never makes the loop spin"
  new_project
  respond '!404 {}' '200 {"data":{"identifier":"W9"}}'
  T_LONG_POLL=4 T_INTERVAL=3 T_WINDOW=20 run_wait ready
  assert_eq "$label: stdout" "W9" "$OUT"
  assert_true "$label: slept the interval" [ "$ELAPSED" -ge 3 ]

  new_project; respond '!404 {}'
  T_LONG_POLL=4 T_INTERVAL=30 T_WINDOW=3 run_wait ready
  assert_eq "$label: no more calls than without the header" 2 "$CALLS"

  new_project
  respond '!429 {}' '200 {"data":{"identifier":"W7"}}'
  T_INTERVAL=2 T_WINDOW=20 run_wait ready
  assert_eq "$label: 429 with the header" "W7" "$OUT"
  assert_true "$label: 429 with the header still backs off" [ "$ELAPSED" -ge 2 ]
  assert_eq "$label: 429 with the header logs the backoff" 1 "$(grep -c 'backing off' "$STUB/stderr")"

  new_project
  respond '!503 {}' '200 {"data":{"identifier":"W7"}}'
  T_INTERVAL=2 T_WINDOW=20 run_wait ready
  assert_eq "$label: 5xx with the header" "W7" "$OUT"
  assert_true "$label: 5xx with the header still backs off" [ "$ELAPSED" -ge 2 ]
  assert_eq "$label: 5xx with the header logs the backoff" 1 "$(grep -c 'backing off' "$STUB/stderr")"
  # Held for the whole wait, so only the success branch's skip rule could let
  # it through: a 5xx never skips the backoff, however long it was held.
  new_project
  respond '+503 {}' '200 {"data":{"identifier":"W7"}}'
  T_LONG_POLL=2 T_INTERVAL=4 T_WINDOW=30 run_wait ready
  assert_eq "$label: a held 5xx with the header" "W7|2" "$OUT|$CALLS"
  assert_true "$label: a held 5xx with the header still backs off" [ "$ELAPSED" -ge 6 ]

  # With no hold requested (a zero knob, or review mode) the header alone never
  # skips the interval: the server sends it on every /next answer.
  new_project; respond '!404 {}'
  T_LONG_POLL=0 T_INTERVAL=30 T_WINDOW=3 run_wait ready
  assert_eq "$label: a zero knob with the header keeps the interval" "no task yet|2" "$OUT|$CALLS"
  new_project; respond '!200 {"data":{"identifier":"W5"}}'
  T_INTERVAL=30 T_WINDOW=3 run_wait review W5 2026-12-03T00:02:55
  assert_eq "$label: review mode with the header keeps the interval" "no decision yet|2" "$OUT|$CALLS"

  label="curl's timeout is longer than the wait so the request is not cut off"
  new_project; respond '200 {"data":{"identifier":"W1"}}'
  T_WINDOW=600 run_wait ready
  assert_eq "$label: default wait" 50 "$(first_wait)"
  assert_eq "$label: --max-time is the wait plus the request timeout" 65 "$(first_max_time)"
  new_project; respond '200 {"data":{"identifier":"W1"}}'
  OUT=$(PATH="$STUB:$PATH" GEMINI_PROJECT_DIR="$PROJ" STRIDE_WAIT_MAX_TIME_S=5 \
    STRIDE_WAIT_LONG_POLL_S=20 bash "$WAIT" ready 2>/dev/null)
  assert_eq "$label: both knobs add up" "20|25" "$(first_wait)|$(first_max_time)"
  assert_true "$label: headers go to a file, never argv" grep -q -- ' -D ' "$STUB/args"
  new_project; respond '200 {"data":{"identifier":"W1"}}'
  T_WINDOW=3 run_wait ready
  assert_eq "$label: a window shorter than 50 s clamps the wait" "3|18" "$(first_wait)|$(first_max_time)"

  label="review mode and a zero knob never long-poll"
  new_project
  respond '200 {"data":{"review_status":"approved","reviewed_at":"2026-12-04T00:00:00Z"}}'
  run_wait review W5 2026-12-03T00:02:55
  assert_true "$label: review sends no wait=" sh -c "! grep -q 'wait=' '$STUB/args'"
  assert_eq "$label: review keeps the plain timeout" 15 "$(first_max_time)"
  new_project; respond '200 {"data":{"identifier":"W1"}}'
  T_LONG_POLL=0 run_wait ready
  assert_true "$label: STRIDE_WAIT_LONG_POLL_S=0 sends no wait=" sh -c "! grep -q 'wait=' '$STUB/args'"
  assert_eq "$label: STRIDE_WAIT_LONG_POLL_S=0 keeps the plain timeout" 15 "$(first_max_time)"
  new_project
  T_LONG_POLL=51 run_wait ready
  assert_eq "$label: a wait above the server's 50 is a usage error" \
    "usage: stride-wait.sh ready | review <task-id> <completed-at>|2" "$OUT|$RC"
}

# --- security ----------------------------------------------------------------
test_token_handling() {
  local label="the token travels on stdin, never argv"
  new_project; respond '200 {"data":{"identifier":"W1"}}'
  run_wait ready
  assert_true "$label: token absent from curl argv" sh -c "! grep -q '$FAKE_TOKEN' '$STUB/args'"
  assert_true "$label: Authorization header on stdin" grep -q "^Authorization: Bearer $FAKE_TOKEN\$" "$STUB/stdin"
  assert_true "$label: curl-like User-Agent" grep -q -- '-A curl/8.7.1' "$STUB/args"
  assert_true "$label: slim next endpoint" grep -q 'https://stride.test/api/tasks/next?response_view=slim' "$STUB/args"
  assert_true "$label: https only" grep -q -- '--proto =https' "$STUB/args"
  assert_true "$label: only reads — never claims (the claim race stays with the caller)" \
    sh -c "! grep -q '/claim' '$STUB/args' && ! grep -qE -- ' (-X|--request|-d|--data[a-z-]*|--json) ' '$STUB/args'"
  run_wait ready
  assert_eq "$label: a second waiter sees the same task too" "W1" "$OUT"
  assert_true "$label: token absent from stdout and stderr" sh -c "! grep -q '$FAKE_TOKEN' '$STUB/stderr' && ! printf '%s' '$OUT' | grep -q '$FAKE_TOKEN'"
}

# --- config and usage --------------------------------------------------------
test_config_and_usage() {
  local label="config and usage errors"
  local usage='usage: stride-wait.sh ready | review <task-id> <completed-at>'
  new_project; rm -f "$PROJ/.stride_auth.md"
  run_wait ready
  assert_eq "$label: missing auth file" "config missing" "$OUT"
  assert_eq "$label: missing auth file exit" 4 "$RC"

  new_project
  printf '%s\n' '- **API URL:** `https://stride.test`' > "$PROJ/.stride_auth.md"
  run_wait ready
  assert_eq "$label: token missing from .stride_auth.md" "config missing" "$OUT"
  assert_eq "$label: token missing exit" 4 "$RC"
  assert_eq "$label: token missing makes no request" 0 "$CALLS"

  new_project
  printf '%s\n' '- **API URL:** `http://example.com`' "- **API Token:** \`$FAKE_TOKEN\`" > "$PROJ/.stride_auth.md"
  run_wait ready
  assert_eq "$label: plain http to a non-loopback host" "config missing" "$OUT"

  new_project
  run_wait;                          assert_eq "$label: no args" "$usage|2" "$OUT|$RC"
  run_wait bogus;                    assert_eq "$label: unknown mode" "$usage|2" "$OUT|$RC"
  run_wait ready extra;              assert_eq "$label: extra arg" "$usage|2" "$OUT|$RC"
  run_wait review 'a/b' 2026-12-03T00:02:55; assert_eq "$label: bad task id" "$usage|2" "$OUT|$RC"
  run_wait review W5 yesterday;      assert_eq "$label: bad completed-at" "$usage|2" "$OUT|$RC"
  run_wait review "W5
../x" 2026-12-03T00:02:55;          assert_eq "$label: multi-line task id" "$usage|2" "$OUT|$RC"
  run_wait review W5 "2026-12-03T00:02:55
x";                                  assert_eq "$label: multi-line completed-at" "$usage|2" "$OUT|$RC"
  OUT=$(PATH="$STUB:$PATH" GEMINI_PROJECT_DIR="$PROJ" STRIDE_WAIT_INTERVAL_S=0000000060 bash "$WAIT" ready 2>/dev/null); RC=$?
  assert_eq "$label: knob longer than 9 digits" "$usage|2" "$OUT|$RC"
  OUT=$(PATH="$STUB:$PATH" GEMINI_PROJECT_DIR="$PROJ" STRIDE_WAIT_WINDOW_S=abc bash "$WAIT" ready 2>/dev/null); RC=$?
  assert_eq "$label: non-digit window" "$usage|2" "$OUT|$RC"
  assert_eq "$label: usage errors make no request" 0 "$(cat "$STUB/n" 2>/dev/null || echo 0)"
}

# --- T9: the scripted half of the end-to-end loop ----------------------------
# empty queue -> `no task yet` -> rerun -> identifier (the caller claims it) ->
# review with only a stale decision -> `no decision yet` -> rerun -> approved.
test_end_to_end_sequence() {
  local label="end-to-end: empty queue -> wait -> claim -> review decided -> loop continues"
  new_project; respond '404 {"error":"none"}'
  T_WINDOW=1 run_wait ready
  assert_eq "$label: first window ends empty" "no task yet|0" "$OUT|$RC"
  respond '200 {"data":{"identifier":"W77"}}'; rm -f "$STUB/n"
  T_WINDOW=1 run_wait ready
  assert_eq "$label: re-run prints the new task" "W77|0" "$OUT|$RC"
  respond '200 {"data":{"review_status":"changes_requested","reviewed_at":"2026-12-01T00:00:00Z"}}'; rm -f "$STUB/n"
  T_WINDOW=1 run_wait review W77 2026-12-03T00:00:00Z
  assert_eq "$label: stale decision waits" "no decision yet|0" "$OUT|$RC"
  respond '200 {"data":{"review_status":"approved","reviewed_at":"2026-12-03T00:10:00Z"}}'; rm -f "$STUB/n"
  T_WINDOW=1 run_wait review W77 2026-12-03T00:00:00Z
  assert_eq "$label: re-run prints the decision" "approved|0" "$OUT|$RC"
  respond '404 {"error":"none"}'; rm -f "$STUB/n"
  T_WINDOW=1 run_wait ready
  assert_eq "$label: the loop goes back to waiting" "no task yet|0" "$OUT|$RC"
}

# --- T10 (Gemini port) -------------------------------------------------------
test_gemini_port() {
  local label="Gemini port: 90 s default window, project-dir chain"
  assert_true "$label: bash default window is 90" grep -q 'knob "${STRIDE_WAIT_WINDOW_S:-}" 90;' "$WAIT"
  assert_true "$label: ps1 default window is 90" grep -q 'STRIDE_WAIT_WINDOW_S -Default 90$' "$SCRIPT_DIR/stride-wait.ps1"
  # CLAUDE_PROJECT_DIR is the fallback when GEMINI_PROJECT_DIR is unset.
  new_project; respond '200 {"data":{"identifier":"W5"}}'
  OUT=$(PATH="$STUB:$PATH" CLAUDE_PROJECT_DIR="$PROJ" STRIDE_WAIT_INTERVAL_S=1 \
    STRIDE_WAIT_JITTER_S=0 STRIDE_WAIT_WINDOW_S=2 bash "$WAIT" ready 2>/dev/null); RC=$?
  assert_eq "$label: CLAUDE_PROJECT_DIR fallback finds the auth file" "W5|0" "$OUT|$RC"
  # GEMINI_PROJECT_DIR wins over CLAUDE_PROJECT_DIR.
  local other; other=$(mktemp -d)
  OUT=$(PATH="$STUB:$PATH" GEMINI_PROJECT_DIR="$PROJ" CLAUDE_PROJECT_DIR="$other" STRIDE_WAIT_INTERVAL_S=1 \
    STRIDE_WAIT_JITTER_S=0 STRIDE_WAIT_WINDOW_S=2 bash "$WAIT" ready 2>/dev/null); RC=$?
  assert_eq "$label: GEMINI_PROJECT_DIR wins" "W5|0" "$OUT|$RC"
  rm -rf "$other"
}

test_ready_prints_identifier
test_ready_window_ends
test_review_newer_decision
test_review_ignores_stale

if command -v jq >/dev/null 2>&1; then
  echo "-- repeating T1-T4 with the jq-less parser"
  T_NO_JQ=1 T_SUFFIX=' [no jq]' test_ready_prints_identifier
  T_NO_JQ=1 T_SUFFIX=' [no jq]' test_ready_window_ends
  T_NO_JQ=1 T_SUFFIX=' [no jq]' test_review_newer_decision
  T_NO_JQ=1 T_SUFFIX=' [no jq]' test_review_ignores_stale
fi

test_stop_file
test_auth_failure
test_backoff
test_marker_refresh
test_long_poll
test_token_handling
test_config_and_usage
test_end_to_end_sequence
test_gemini_port

echo
echo "Results: $PASS passed, $FAIL failed"

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
