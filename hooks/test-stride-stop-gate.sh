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
import http.server, json, os, sys
log_path, port_path = sys.argv[1], sys.argv[2]
ctl = os.path.dirname(log_path)
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log_path, "a") as f:
            f.write(self.path + "\n")
        excl = ""
        if "exclude=" in self.path:
            excl = self.path.split("exclude=", 1)[1].split("&", 1)[0]
        # Skip-list controls (W3328): `refuse-exclude` answers 422 to any
        # exclude=, as a server that rejects it; `honour-exclude` answers the
        # empty queue (404) when exclude= names W9001.
        if self.path.startswith("/api/tasks/next") and excl and os.path.exists(os.path.join(ctl, "refuse-exclude")):
            self.send_response(422); self.end_headers(); return
        if self.path.startswith("/api/tasks/next") and "W9001" in excl.split(",") \
                and os.path.exists(os.path.join(ctl, "honour-exclude")):
            self.send_response(404); self.end_headers(); return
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
  rm -f "$TMP_ROOT/refuse-exclude" "$TMP_ROOT/honour-exclude"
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
      *"outside this session's skip list"*) printf 'skip-permit' ;;
      *'no claimable task remains'*) printf 'no-task' ;;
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
# CLAUDE_SESSION_ID. GATE_GEMINI_PDIR, when set, is the hook's
# GEMINI_PROJECT_DIR instead of the project (the payload cwd still wins).
run_gate() {
  local label="$1" expected="$2" psid="${3:-$SID}" payload rc v
  if [ "$psid" = "-" ]; then
    payload=$(printf '{"cwd":"%s","hook_event_name":"AfterAgent"}' "$PROJ")
  else
    payload=$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"AfterAgent"}' "$psid" "$PROJ")
  fi
  : > "$REQ_LOG"
  SH_OUT=$(printf '%s' "$payload" | GEMINI_SESSION_ID="${GATE_GEMINI_SID:-}" GEMINI_PROJECT_DIR="${GATE_GEMINI_PDIR:-$PROJ}" bash "$GATE_SH" 2> "$TMP_ROOT/sh.err")
  rc=$?
  SH_ERR=$(cat "$TMP_ROOT/sh.err")
  cp "$REQ_LOG" "$TMP_ROOT/sh.req"
  : > "$TMP_ROOT/ps.req"
  v=$(verdict "$SH_OUT" "$SH_ERR" "$rc")
  assert_eq "$label [bash]" "$expected" "$v"
  if [ "$HAVE_PWSH" = "yes" ]; then
    # The block counter is per project; reset it so the second half sees the
    # same first refusal the bash half did.
    rm -f "$PROJ/.stride/.stop-gate-blocks"
    : > "$REQ_LOG"
    local ps_out ps_err ps_rc
    ps_out=$(printf '%s' "$payload" | GEMINI_SESSION_ID="${GATE_GEMINI_SID:-}" GEMINI_PROJECT_DIR="${GATE_GEMINI_PDIR:-$PROJ}" pwsh -NoProfile -File "$GATE_PS1" 2> "$TMP_ROOT/ps.err")
    ps_rc=$?
    ps_err=$(cat "$TMP_ROOT/ps.err")
    cp "$REQ_LOG" "$TMP_ROOT/ps.req"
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

echo "== The skip list (W3328, a port of stride W3323 and W3324) =="

TAB=$(printf '\t')
skip_line() {   # <session-id> <ID> <reason> <recheck>
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$NOW" >> "$PROJ/.stride/.session-skip"
}
# req_check <label> <grep-pattern> — the bash half's requests, then the pwsh
# half's when it ran, must each match the pattern (an ERE over the whole log).
req_check() {
  local label="$1" pat="$2"
  if grep -Eq "$pat" "$TMP_ROOT/sh.req"; then pass "$label [bash]"; else fail "$label [bash] (log: $(tr '\n' ' ' < "$TMP_ROOT/sh.req"))"; fi
  if [ "$HAVE_PWSH" = "yes" ]; then
    if grep -Eq "$pat" "$TMP_ROOT/ps.req"; then pass "$label [pwsh]"; else fail "$label [pwsh] (log: $(tr '\n' ' ' < "$TMP_ROOT/ps.req"))"; fi
  fi
}
no_exclude_check() {
  local label="$1"
  if ! grep -q 'exclude=' "$TMP_ROOT/sh.req"; then pass "$label [bash]"; else fail "$label [bash]"; fi
  if [ "$HAVE_PWSH" = "yes" ]; then
    if ! grep -q 'exclude=' "$TMP_ROOT/ps.req"; then pass "$label [pwsh]"; else fail "$label [pwsh]"; fi
  fi
}

# a. The server ignores exclude= and names a skipped task: never named claimable.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
run_gate "a skipped task is never named claimable (server ignores exclude=)" skip-permit
req_check "the gate sends the skip list as exclude=" '^/api/tasks/next\?response_view=slim&exclude=W9001$'
case "$SH_OUT" in
  *W9001*) fail "the skip permit does not name the skipped task" ;;
  *) pass "the skip permit does not name the skipped task" ;;
esac

# b. The server honours exclude= and nothing else is Ready: an empty queue.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
: > "$TMP_ROOT/honour-exclude"
run_gate "every Ready task skipped and the server honours exclude=: no claimable task" no-task

# c. A server that refuses exclude= (422) is asked once more without it.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
: > "$TMP_ROOT/refuse-exclude"
run_gate "a 422 to exclude= retries without it and still never names the skipped task" skip-permit
assert_eq "a 422 to exclude=: exactly two requests [bash]" 2 "$(wc -l < "$TMP_ROOT/sh.req" | tr -d ' ')"
req_check "a 422 to exclude=: the retry carries no exclude=" '^/api/tasks/next\?response_view=slim$'

# d. A skip entry for some other task: exclude= is sent, the claimable task blocks.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9005 hook_blocked 0
run_gate "a skip list without the next task still blocks on it" block-claimable
req_check "the skip list without the next task is still sent as exclude=" 'exclude=W9005$'

# e. Only another session's entries: today's request and today's block.
new_project; mode_file "$SID"; completed; skip_line sess-B W9001 failed 0
run_gate "another session's skip entries are ignored" block-claimable
no_exclude_check "another session's skip entries send no exclude="

# f. The mode file is another session's: the skip list is not read.
new_project; mode_file sess-B; completed; skip_line "$SID" W9001 failed 0
run_gate "a skip list under another session's mode file is not read" block-claimable
no_exclude_check "a skip list under another session's mode file sends no exclude="

# f2. The mode file and the skip entries are both another session's: neither
# is this session's, so the list is not read even though they agree.
new_project; mode_file sess-B; completed; skip_line sess-B W9001 failed 0
run_gate "another session's mode file and skip list together are not read" block-claimable
no_exclude_check "another session's mode file and skip list send no exclude="

# g. Continuous mode off: a skip file left behind changes nothing.
new_project; completed; skip_line "$SID" W9001 failed 0
run_gate "with continuous mode off a leftover skip file changes nothing" block-claimable
no_exclude_check "with continuous mode off no exclude= is sent"

# h. A held claim outranks the skip list, and the held request is unchanged.
new_project; mode_file "$SID"; held_claim; skip_line "$SID" W9000 failed 0
run_gate "a held claim still blocks with a skip list present" block-held
no_exclude_check "a held claim's request carries no exclude="

# i. A recheck time that has passed: the task is offered again.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 waiting_external "$((NOW - 10))"
run_gate "recheck time passes: the task is offered again" block-claimable
no_exclude_check "recheck time passes: no exclude is sent"

# j. The `unknown` session (the writers' id when the agent's shell has none).
new_project; mode_file unknown; completed; skip_line unknown W9001 failed 0
run_gate "an unknown-session mode file reads the unknown-session skip list" skip-permit unknown

# k. No session_id in the AfterAgent payload: the gate falls back to
# GEMINI_SESSION_ID, as terminal state 5 does.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
GATE_GEMINI_SID="$SID" run_gate "with no payload session_id, GEMINI_SESSION_ID decides the skip list" skip-permit -

# l. The hook's own GEMINI_SESSION_ID differs from the payload's: the helper
# is handed the mode file's id, so an inherited value cannot hide the list.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
GATE_GEMINI_SID=sess-B run_gate "an inherited GEMINI_SESSION_ID does not outrank the mode file's id" skip-permit

# m. The hook's GEMINI_PROJECT_DIR points elsewhere: the gate reads the skip
# list at the payload cwd, beside the mode file it read.
new_project; mode_file "$SID"; completed; skip_line "$SID" W9001 failed 0
GATE_GEMINI_PDIR="$TMP_ROOT" run_gate "an inherited GEMINI_PROJECT_DIR does not move the skip list" skip-permit

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$HAVE_PWSH" = "yes" ] || echo "(pwsh not installed: the PowerShell parity half was skipped)"
[ "$FAIL" -eq 0 ]
