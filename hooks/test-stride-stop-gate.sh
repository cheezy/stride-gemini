#!/usr/bin/env bash
# test-stride-stop-gate.sh — tests for terminal state 5 of stride-stop-gate
# (W3006, ported from stride's W3002 by way of stride-copilot's W3005): the stop is permitted while continuous
# mode is waiting for work.
#
# The older stop-gate behaviour is covered by the stop-gate groups of
# test-stride-hook.sh and test-stride-hook.ps1. This suite
# covers only the waiting record, .stride/.continuous-waiting, and how it meets
# the session-scoped mode file and today's rules.
#
# Every case runs against stride-stop-gate.sh, and — when pwsh is installed —
# against stride-stop-gate.ps1 as well, asserting the same verdict from both.
# On Gemini CLI a refusal is a {"decision":"deny",...} document on stdout at
# exit 0 (the AfterAgent contract), and a permit is silence on
# stdout with an optional "permitting the turn end — <why>" note on stderr.
# Both halves talk to a local python3 HTTP stub on 127.0.0.1, so the
# "claimable task" and "claim still held" blocks are real blocks, not a
# network failure that happens to permit.
#
# Run: bash hooks/test-stride-stop-gate.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GATE_SH="$SCRIPT_DIR/stride-stop-gate.sh"
GATE_PS1="$SCRIPT_DIR/stride-stop-gate.ps1"

# Hermetic: nothing inherited may steer the gate under test.
unset CLAUDE_SESSION_ID CLAUDE_PROJECT_DIR GEMINI_SESSION_ID GEMINI_PROJECT_DIR \
  STRIDE_ALLOW_STOP STRIDE_STOP_GATE_MAX_BLOCKS

for _need in jq python3; do
  command -v "$_need" > /dev/null 2>&1 || { echo "FATAL: $_need is required" >&2; exit 1; }
done

HAVE_PWSH=no
command -v pwsh > /dev/null 2>&1 && HAVE_PWSH=yes

PASS=0
FAIL=0
RED=$(printf '\033[31m')
GREEN=$(printf '\033[32m')
RESET=$(printf '\033[0m')

pass() { echo "${GREEN}PASS${RESET} $1"; PASS=$((PASS+1)); }
fail() { echo "${RED}FAIL${RESET} $1"; FAIL=$((FAIL+1)); }

assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1 (expected '$2', got '$3')"; fi
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-stop-gate.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# --- Local API stub ---
# /api/tasks/next answers with a claimable task (W9001), so a completion with
# no waiting permit BLOCKS. /api/tasks/W9000 answers with a live claim, so a
# held claim BLOCKS. Every request is appended to requests.log.
REQ_LOG="$TMP_ROOT/requests.log"
cat > "$TMP_ROOT/server.py" << 'PY'
import http.server, json, sys
log_path, port_path = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log_path, "a") as f:
            f.write(self.path + "\n")
        if self.path.startswith("/api/tasks/next"):
            body = {"data": {"identifier": "W9001", "needs_review": False}}
        elif self.path.startswith("/api/tasks/W9000"):
            body = {"data": {"identifier": "W9000", "status": "in_progress",
                             "claim_expires_at": "2099-01-01T00:00:00Z",
                             "completed_by_id": None}}
        else:
            self.send_response(404); self.end_headers(); return
        raw = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(port_path, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 -I "$TMP_ROOT/server.py" "$REQ_LOG" "$TMP_ROOT/port" &
SERVER_PID=$!
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$TMP_ROOT/port" ] && break
  sleep 0.2
done
[ -s "$TMP_ROOT/port" ] || { echo "FATAL: the API stub did not start" >&2; exit 1; }
API_URL="http://127.0.0.1:$(cat "$TMP_ROOT/port")"

NOW=$(date -u +%s)
SID="sess-A"

# --- Fixtures ---
new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  mkdir -p "$PROJ/.stride"
  # A FAKE token — never the real file.
  printf '# auth\n- **API URL:** `%s`\n- **API Token:** `stride_test_fake_token`\n' \
    "$API_URL" > "$PROJ/.stride_auth.md"
}
mode_file() {   # <session-id>
  printf '{"session_id":"%s","started_at":"2026-12-02T00:00:00Z","source":"command"}\n' "$1" \
    > "$PROJ/.stride/.continuous-mode"
}
waiting_raw() { printf '%s\n' "$1" > "$PROJ/.stride/.continuous-waiting"; }
waiting() {     # <session-id> <mode> [epoch]
  waiting_raw "$(printf '{"session_id":"%s","mode":"%s","recorded_at_epoch":%s}' "$1" "$2" "${3:-$NOW}")"
}
completed() {   # the last lifecycle event was a completion (needs_review false)
  printf '{"identifier":"W8999","needs_review":false,"completed_at":"2026-12-02T00:00:00Z","session_id":"s"}\n' \
    > "$PROJ/.stride/.loop-state.json"
}
held_claim() {  # the env cache says this session holds W9000, and no loop state
  rm -f "$PROJ/.stride/.loop-state.json"
  printf "TASK_IDENTIFIER='W9000'\nTASK_STATUS='in_progress'\n" > "$PROJ/.stride-env-cache"
}

# verdict <stdout> <stderr> <rc> — one word the two halves must agree on.
verdict() {
  if [ "$3" = "0" ] && [ -n "$1" ]; then
    if [ "$(printf '%s' "$1" | jq -r 'try .decision catch ""' 2>/dev/null)" != "deny" ]; then
      printf 'stdout-not-a-deny'
      return
    fi
    case "$1" in
      *'still claimed'*) printf 'block-held' ;;
      *'W9001'*) printf 'block-claimable' ;;
      *) printf 'block-other' ;;
    esac
  elif [ "$3" = "0" ]; then
    case "$2" in
      *'terminal state 5 '*) printf 'state5' ;;
      *'this stop is unsanctioned'*) printf 'unsanctioned' ;;
      *'terminal state'*) printf 'other-state' ;;
      *) printf 'silent' ;;
    esac
  else
    printf 'rc%s' "$3"
  fi
}

# run_gate <label> <expected-verdict> [payload-session-id] — runs both halves.
# Sets SH_OUT/SH_ERR for extra assertions on the bash half. A payload session id
# of `-` sends a payload with no session_id at all, so the gate falls back to
# GEMINI_SESSION_ID (passed through as GATE_GEMINI_SID) and then
# CLAUDE_SESSION_ID.
run_gate() {
  local label="$1" expected="$2" psid="${3:-$SID}" payload rc v
  if [ "$psid" = "-" ]; then
    payload=$(printf '{"cwd":"%s","hook_event_name":"AfterAgent"}' "$PROJ")
  else
    payload=$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"AfterAgent"}' "$psid" "$PROJ")
  fi
  : > "$REQ_LOG"
  SH_OUT=$(printf '%s' "$payload" | GEMINI_SESSION_ID="${GATE_GEMINI_SID:-}" GEMINI_PROJECT_DIR="$PROJ" bash "$GATE_SH" 2> "$TMP_ROOT/sh.err")
  rc=$?
  SH_ERR=$(cat "$TMP_ROOT/sh.err")
  v=$(verdict "$SH_OUT" "$SH_ERR" "$rc")
  assert_eq "$label [bash]" "$expected" "$v"
  if [ "$HAVE_PWSH" = "yes" ]; then
    # The block counter is per project; reset it so the second half sees the
    # same first refusal the bash half did.
    rm -f "$PROJ/.stride/.stop-gate-blocks"
    local ps_out ps_err ps_rc
    ps_out=$(printf '%s' "$payload" | GEMINI_SESSION_ID="${GATE_GEMINI_SID:-}" GEMINI_PROJECT_DIR="$PROJ" pwsh -NoProfile -File "$GATE_PS1" 2> "$TMP_ROOT/ps.err")
    ps_rc=$?
    ps_err=$(cat "$TMP_ROOT/ps.err")
    assert_eq "$label [pwsh gives the same verdict]" "$v" "$(verdict "$ps_out" "$ps_err" "$ps_rc")"
  fi
}

echo "== Terminal state 5: continuous mode is waiting =="

# 1. Happy path (ready): this session's mode file and waiting record, after a
# completion with a claimable task in Ready. Today that blocks; while waiting
# it must permit, name state 5, and make no API call at all.
new_project; mode_file "$SID"; waiting "$SID" ready; completed
run_gate "permits the stop and names state 5 when this session is waiting" state5
assert_eq "the waiting permit makes no API call" "0" "$(wc -l < "$REQ_LOG" | tr -d ' ')"
case "$SH_OUT$SH_ERR" in
  *claim*) fail "the waiting permit must not suggest a claim" ;;
  *) pass "the waiting permit does not suggest a claim" ;;
esac

# 1b. review mode carries the task id; the gate validates it but never echoes it.
new_project; mode_file "$SID"; completed
waiting_raw "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W7777\",\"recorded_at_epoch\":$NOW}"
run_gate "review-mode waiting record permits under state 5" state5
case "$SH_OUT$SH_ERR" in
  *W7777*) fail "the gate must not echo the waiting record's identifier" ;;
  *) pass "the gate does not echo the waiting record's identifier" ;;
esac

# 1c. ready mode with an explicit null identifier, and no loop state at all
# (the loop went straight to waiting with nothing claimed).
new_project; mode_file "$SID"
waiting_raw "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"identifier\":null,\"recorded_at_epoch\":$NOW}"
run_gate "waiting with no loop state and no held claim permits under state 5" state5

# 2. Another session's records are ignored: today's rule applies.
new_project; mode_file "sess-B"; waiting "sess-B" ready; completed
run_gate "ignores a waiting record whose state file belongs to another session" block-claimable
new_project; mode_file "$SID"; waiting "sess-B" ready; completed
run_gate "ignores a waiting record from another session under this session's mode file" block-claimable

# 3. Continuous mode off: the waiting record alone changes nothing. Covers the
# edge case of a waiting record left after the user deleted the state file.
new_project; waiting "$SID" ready; completed
run_gate "keeps today's behaviour when continuous mode is off" block-claimable
new_project; waiting "$SID" ready; held_claim
run_gate "a held claim with a waiting record and no mode file still blocks" block-held

# 3b. Both a held claim and a valid waiting record: the held claim wins.
new_project; mode_file "$SID"; waiting "$SID" ready; held_claim
run_gate "a held claim outranks this session's waiting record" block-held

# 4. Malformed records are reported as unsanctioned stops, never a crash.
for _bad in \
  'not json at all' \
  '["a","list"]' \
  "{\"session_id\":\"$SID\",\"mode\":\"sleeping\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W1;rm\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W1\\n\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"recorded_at_epoch\":\"$NOW\"}" \
  "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"recorded_at_epoch\":1.5}" \
  "{\"mode\":\"ready\",\"recorded_at_epoch\":$NOW}"; do
  new_project; mode_file "$SID"; completed; waiting_raw "$_bad"
  run_gate "a waiting record that does not parse is reported as an unsanctioned stop, not a crash: $_bad" unsanctioned
done
case "$SH_ERR" in
  *continuous-waiting*) pass "the unsanctioned report names the waiting record" ;;
  *) fail "the unsanctioned report names the waiting record (got '$SH_ERR')" ;;
esac
new_project; mode_file "$SID"; waiting_raw 'not json'; held_claim
run_gate "a malformed waiting record never overrides a held claim" block-held

# 5. The `unknown` sentinel: honoured only while the waiting record is fresh.
new_project; mode_file unknown; waiting unknown ready; completed
run_gate "unknown session: a fresh waiting record permits under state 5" state5
new_project; mode_file unknown; waiting unknown ready "$((NOW - 1000))"; completed
run_gate "unknown session: a stale waiting record is ignored" block-claimable

# 6. Read-only: the gate never deletes either file, ours or another session's.
new_project; mode_file "sess-B"; waiting "sess-B" ready; completed
run_gate "foreign records (read-only check)" block-claimable
if [ -f "$PROJ/.stride/.continuous-mode" ] && [ -f "$PROJ/.stride/.continuous-waiting" ]; then
  pass "the gate leaves another session's files in place"
else
  fail "the gate leaves another session's files in place"
fi

# 7. Gemini port (W3006): with no session_id in the AfterAgent payload, the gate
# reads GEMINI_SESSION_ID, which must match the mode file.
new_project; mode_file "$SID"; waiting "$SID" ready; completed
GATE_GEMINI_SID="$SID" run_gate "no payload session_id: GEMINI_SESSION_ID matching the mode file permits under state 5" state5 -
new_project; mode_file "$SID"; waiting "$SID" ready; completed
GATE_GEMINI_SID="sess-B" run_gate "no payload session_id: a GEMINI_SESSION_ID of another session is ignored" block-claimable -
# The payload's session_id outranks GEMINI_SESSION_ID.
new_project; mode_file "$SID"; waiting "$SID" ready; completed
GATE_GEMINI_SID="sess-B" run_gate "the payload session_id outranks GEMINI_SESSION_ID" state5

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$HAVE_PWSH" = "yes" ] || echo "(pwsh not installed: the PowerShell parity half was skipped)"
[ "$FAIL" -eq 0 ]
