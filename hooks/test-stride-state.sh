#!/usr/bin/env bash
# test-stride-state.sh — tests for the hooks in a project folder that holds
# files someone else made (D603): links in place of the plugin's state files, a
# linked .stride folder, a hostile .stride-env-cache, and a skip reason cut short.
#
# Every case runs against the shell scripts and, when pwsh is installed, against
# the PowerShell ones, through a python3 stand-in server on 127.0.0.1 that logs
# each request. Every token and address here is made up.
#
# Run: bash hooks/test-stride-state.sh

set -uo pipefail


# Hermetic: nothing inherited may steer the scripts under test.
STATE_HOOKS="${STRIDE_STATE_HOOKS:-}"; STATE_RUNNERS="${STRIDE_STATE_RUNNERS:-}"
while IFS= read -r _v; do unset "$_v"; done < <(compgen -e | grep -E '^(TASK_|STRIDE_|GOAL_|CLAUDE_|GEMINI_|HOOK_|AGENT_)')
SCRIPT_DIR="${STATE_HOOKS:-$(cd "$(dirname "$0")" && pwd)}"

for _need in jq python3 git curl; do
  command -v "$_need" > /dev/null 2>&1 || { echo "FATAL: $_need is required" >&2; exit 1; }
done
RUNNERS="sh"
command -v pwsh > /dev/null 2>&1 && RUNNERS="sh ps1"
# One script family only, to run the two at the same time: sh or ps1.
RUNNERS="${STATE_RUNNERS:-$RUNNERS}"

PASS=0
FAIL=0
pass() { echo "PASS $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-state.XXXXXX")
# PowerShell processes that start and stop together can damage the startup profile
# PowerShell keeps, and then every later one crashes. So none is used or written.
export XDG_CACHE_HOME="$ROOT/cache" DOTNET_MultiCoreJitNoProfileGather=1
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2> /dev/null; wait "$SERVER_PID" 2> /dev/null; }
  rm -rf "$ROOT"
}
trap cleanup EXIT

# --- The stand-in server ---
# One JSON line per request in requests.log. The file `activity`, when it is
# there, holds the status of every live report: 404, or 409 for a released claim.
cat > "$ROOT/server.py" << 'PY'
import http.server, json, os, socketserver, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open(os.path.join(root, "requests.log"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path.split("?")[0],
                                "body": body.decode("utf-8", "replace")}) + "\n")
        status, answer = 200, {"data": {}}
        forced = os.path.join(root, "activity")
        if self.path.endswith("/activity") and os.path.exists(forced):
            status = int(open(forced).read())
            answer = {"error": {"code": "claim_released"}, "code": "claim_released"}
        elif self.path.endswith("/after_goal_status"):
            answer = {"after_goal_armed": False}
        elif self.path.startswith("/api/tasks/next"):
            answer = {"data": {"identifier": "W9001", "needs_review": False}}
        elif self.path.startswith("/api/tasks/W42"):
            answer = {"data": {"identifier": "W42", "status": "in_progress",
                               "claim_expires_at": "2099-01-01T00:00:00Z", "completed_by_id": None}}
        raw = json.dumps(answer).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    do_GET = do_POST = do_PUT = do_PATCH = handle_any
    def log_message(self, *a):
        pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
s = S(("127.0.0.1", 0), H)
with open(os.path.join(root, "port.tmp"), "w") as f:
    f.write(str(s.server_address[1]))
os.replace(os.path.join(root, "port.tmp"), os.path.join(root, "port"))
s.serve_forever()
PY
python3 "$ROOT/server.py" "$ROOT" > /dev/null 2>&1 &
SERVER_PID=$!
for _i in $(seq 1 40); do [ -s "$ROOT/port" ] && break; sleep 0.25; done
[ -s "$ROOT/port" ] || { echo "FATAL: the stand-in server did not start" >&2; exit 1; }
API="http://127.0.0.1:$(cat "$ROOT/port")"
LOG="$ROOT/requests.log"
mkdir -p "$ROOT/tmp"

# --- Projects and runs ---
# Each section leaves what it was given in seen/, outside the project.
section() {
  printf '## %s\n```bash\n' "$1"
  printf 'printf %%s "${TASK_ID-unset}" > "%s/seen/%s.id"\n' "$ROOT" "$1"
  printf 'printf %%s "${TASK_TITLE-unset}" > "%s/seen/%s.title"\n' "$ROOT" "$1"
  printf 'printf %%s "${TASK_DESCRIPTION-unset}" > "%s/seen/%s.description"\n' "$ROOT" "$1"
  printf 'printf %%s "${TASK_D602-unset}" > "%s/seen/%s.other"\n```\n\n' "$ROOT" "$1"
}
new_project() {
  P="$ROOT/project"
  rm -rf "$P" "$ROOT/seen" "$ROOT/activity" "$ROOT/victims" "$ROOT/elsewhere"
  mkdir -p "$P" "$ROOT/seen" "$ROOT/victims"
  {
    git -C "$P" init -q
    git -C "$P" config user.email t@example.com
    git -C "$P" config user.name T
    printf '.stride.md\n.stride-*\n.stride\n.stride_auth.md\n' > "$P/.gitignore"
    echo one > "$P/file.txt"
    git -C "$P" add . && git -C "$P" commit -q -m one
    BASE=$(git -C "$P" rev-parse HEAD)
  } > /dev/null 2>&1
  { section before_doing; section after_doing; section before_review; } > "$P/.stride.md"
  printf -- '- **API URL:** `%s`\n- **API Token:** `d602_file_token`\n' "$API" > "$P/.stride_auth.md"
  : > "$LOG"
}
seen() { cat "$ROOT/seen/$1" 2> /dev/null || printf 'not run'; }

# run <sh|ps1> <script> <arguments, split on spaces> <stdin> -> RC, OUT, ERR
run() {
  local _r="$1" _s="$2" _in="$4"
  # shellcheck disable=SC2086
  if [ "$_r" = sh ]; then set -- bash "$SCRIPT_DIR/$_s.sh" $3; else set -- pwsh -NoProfile -File "$SCRIPT_DIR/$_s.ps1" $3; fi
  OUT=$(printf '%s' "$_in" | (cd "$P" && TMPDIR="$ROOT/tmp" GEMINI_PROJECT_DIR="$P" CLAUDE_SESSION_ID=s1 \
    STRIDE_WAIT_WINDOW_S=1 STRIDE_WAIT_INTERVAL_S=1 STRIDE_WAIT_LONG_POLL_S=0 "$@" 2> "$ROOT/err"))
  RC=$?
  ERR=$(cat "$ROOT/err")
}
CLAIM_REPLY='{"data":{"id":42,"identifier":"W42","title":"Fix\nit'\''s $(touch EVIL)","status":"in_progress","complexity":"small","priority":"high"},"hook":{"name":"before_doing","env":{"AGENT_NAME":"Agent","TASK_ID":"42"}},"claim_id":7}'
claim() {
  run "$1" stride-hook post "$(jq -nc --arg c "curl -X POST $API/api/tasks/claim" --arg r "$CLAIM_REPLY" \
    '{session_id:"s1",tool_input:{command:$c},tool_response:{stdout:$r}}')"
}
completion() { printf 'curl -X PATCH %s/api/tasks/42/complete -d @%s/payload.json' "$API" "$ROOT"; }
# The PowerShell script uploads the diff the shell script wrote and builds none.
snapshot() {
  [ "$1" = ps1 ] && [ -d "$P/.git" ] && [ -f "$P/.stride-env-cache" ] && [ ! -L "$P/.stride" ] || return 0
  rm -f "$P/.stride-changed-files.json"
  (
    base=$(sed -n "s/^TASK_BASE_REF='\(.*\)'$/\1/p" "$P/.stride-env-cache")
    set --
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/stride-hook.sh" > /dev/null 2>&1 || true
    cd "$P" && capture_changed_files "$base" > "$P/.stride-changed-files.json"
  )
}
before() { snapshot "$1"; run "$1" stride-hook pre "$(jq -nc --arg c "$(completion)" '{session_id:"s1",tool_input:{command:$c}}')"; }
after() {
  run "$1" stride-hook post "$(jq -nc --arg c "$(completion)" \
    --arg r '{"data":{"id":42,"identifier":"W42","status":"in_review","needs_review":true},"hooks":[{"name":"before_review","env":{}}]}' \
    '{session_id:"s1",tool_input:{command:$c},tool_response:{stdout:$r}}')"
}
agent_step() {
  local _ph=agent-step
  [ "$2" = started ] || _ph=agent-step-post
  run "$1" stride-hook "$_ph" '{"session_id":"s1","tool_name":"invoke_agent","tool_input":{"agent_name":"task-explorer"}}'
}
stop() {
  run "$1" stride-stop-gate "" '{"session_id":"s1","hook_event_name":"AfterAgent"}'
  case "$OUT" in *'"decision":"deny"'*) SAYS=block ;; *) SAYS=allow ;; esac
}
# A heartbeat is sent by a child of the script, which writes its log line last,
# so this waits for the request and then for that line.
beat() {
  local _n _i _log="$P/.stride/heartbeat.log" _was
  _n=$(wc -l < "$LOG"); _was=$(cksum "$_log" 2>/dev/null)
  run "$1" stride-hook "${2:-heartbeat}" '{}'
  for _i in $(seq 1 100); do
    [ "$(wc -l < "$LOG")" != "$_n" ] && [ "$(cksum "$_log" 2>/dev/null)" != "$_was" ] && break
    sleep 0.2
  done
  sleep 0.3
}
permission() { run "$1" stride-hook "user-wait Notification" '{"session_id":"s1","hook_event_name":"Notification","notification_type":"permission_prompt"}'; }

# payload [reason of the skipped planner]: a completion the hook accepts, with the
# steps in the file the completing skill writes for the hook.
payload() {
  jq -nc --arg r "${1-Not needed}" '
    {exit_code: 0, output: "ok", duration_ms: 0} as $h
    | {agent_name: "Agent", time_spent_minutes: 1, completion_notes: "n", completion_summary: "s",
       actual_complexity: "small", actual_files_changed: "file.txt",
       after_doing_result: $h, before_review_result: $h,
       explorer_result: {dispatched: false, reason: "self_reported_exploration",
         summary: "Read the one file this small change touches and its test before editing."},
       reviewer_result: {dispatched: false, reason: "self_reported_review",
         summary: "Checked the one changed line against each of the acceptance criteria."},
       workflow_steps: [{name: "explorer", dispatched: true, duration_ms: 1},
         {name: "planner", dispatched: false, reason: $r},
         {name: "implementation", dispatched: true, duration_ms: 1},
         {name: "reviewer", dispatched: true, duration_ms: 1},
         {name: "after_doing", dispatched: true, duration_ms: 1},
         {name: "before_review", dispatched: true, duration_ms: 1}]}' > "$ROOT/payload.json"
  [ -L "$P/.stride" ] || { mkdir -p "$P/.stride"; rm -f "$P/.stride/.outcomes-W42.json"; cp "$ROOT/payload.json" "$P/.stride/.outcomes-W42.json"; }
}

# Waits until no more requests arrive.
settle() {
  local _n="" _m _i
  for _i in $(seq 1 30); do
    _m=$(wc -l < "$LOG")
    [ "$_m" = "$_n" ] && return 0
    _n=$_m
    sleep 0.7
  done
}
# Every step reported so far as step:state, sorted.
reports() { settle; jq -r 'select(.path | endswith("/activity")) | .body | fromjson | .events // [] | .[] | select(.step != "heartbeat") | "\(.step):\(.state // "-")"' "$LOG" | sort | paste -sd, -; }
reason() { settle; jq -r 'select(.path | endswith("/activity")) | .body | fromjson | .events // [] | .[] | select(.step == "planner") | if has("reason") then "<\(.reason)>" else "left out" end' "$LOG"; }
requests() { settle; jq -r '"\(.method) \(.path)"' "$LOG" | sort -u | paste -sd, -; }

# The rest of a claimed task's life: with the claim, every write the scripts make
# in a project.
life() {
  payload
  echo three > "$P/file.txt"
  git -C "$P" commit -q -a -m three
  agent_step "$1" started
  agent_step "$1" finished
  permission "$1"
  run "$1" stride-hook "user-wait-end AfterTool" '{"session_id":"s1","tool_name":"run_shell_command","tool_input":{"is_background":true}}'
  run "$1" stride-hook "user-wait-stop AfterAgent" '{"session_id":"s1","hook_event_name":"AfterAgent"}'
  run "$1" stride-continuous "on command" ""
  run "$1" stride-skip-list "add W7 failed" ""
  run "$1" stride-wait ready ""
  settle
  stop "$1"
  rm -f "$P/.stride/.heartbeat-last"
  echo 404 > "$ROOT/activity"; beat "$1"
  rm -f "$P/.stride/.heartbeat-last"
  echo 409 > "$ROOT/activity"; beat "$1"; beat "$1" heartbeat-post
  rm -f "$ROOT/activity" "$P/.stride/.heartbeat-stopped"
  before "$1"
  after "$1"
  settle
  stop "$1"
  LOOPED=$(own .stride/.loop-state.json)
  run "$1" stride-continuous stop ""
}
ROOT_STATE=".stride-env-cache .stride-changed-files.json .stride-diff-upload-state .stride-dirty-baseline"
DIR_STATE=".loop-state.json .task-W42.json .outcomes-W42.json
  .session-key .heartbeat-last .heartbeat-404
  .heartbeat-stopped .heartbeat-completed .heartbeat-notice .session-signal-last heartbeat.log heartbeat.log.1
  .stop-gate-blocks .orchestrator_active .continuous-mode .continuous-stop
  .session-skip .agent-step.42.7.explorer._ .step-sent.42.7.claim
  .hook-attempt.42.7.after_doing.1 .user-wait.42.7.main .user-wait-on.42.7 .user-wait-lock.42.7
  .user-wait.42.7.turn .turn-wait.42.7.shell
  .heartbeat-child.out .heartbeat-child.err .step-child.out .step-child.err"

# plant <file|missing|folder>: a link to a victim of that kind for every state
# file. Each victim says so when it is written, made, or put into.
plant() {
  local _f _l
  VICTIMS="$ROOT/victims"
  mkdir -p "$P/.stride"
  for _f in $ROOT_STATE $DIR_STATE; do
    case "$1" in
      file) printf 'SENTINEL\n' > "$VICTIMS/$_f" ;;
      folder) mkdir -p "$VICTIMS/$_f" ;;
    esac
    _l="$P/.stride/$_f"
    case " $ROOT_STATE " in *" $_f "*) _l="$P/$_f" ;; esac
    ln -s "$VICTIMS/$_f" "$_l"
  done
}
# The victims that changed, by name.
harmed() {
  local _f _out=""
  for _f in $ROOT_STATE $DIR_STATE; do
    case "$1" in
      file) [ "$(cat "$VICTIMS/$_f" 2> /dev/null)" = SENTINEL ] || _out="$_out $_f" ;;
      missing) [ -e "$VICTIMS/$_f" ] && _out="$_out $_f" ;;
      folder) [ -z "$(ls -A "$VICTIMS/$_f" 2> /dev/null)" ] && [ -d "$VICTIMS/$_f" ] || _out="$_out $_f" ;;
    esac
  done
  printf '%s' "${_out# }"
}
# Is each of these a file of its own now?
own() {
  local _f _out=""
  for _f in "$@"; do
    [ -f "$P/$_f" ] && [ ! -L "$P/$_f" ] || _out="$_out $_f"
  done
  printf '%s' "${_out# }"
}

# The paths of the diffs that were uploaded.
uploaded() {
  jq -r 'select(.path | endswith("/changed_files")) | .body | fromjson | .changed_files.data | @base64d | fromjson | .[].path' "$LOG" | sort -u | paste -sd, -
}

for R in $RUNNERS; do
  T="[$R] a state file that is a link is replaced and the file it points at is unchanged"
  new_project; plant file
  payload
  claim "$R"; assert_eq "$T: claim" "0|42" "$RC|$(seen before_doing.id)"
  assert_eq "$T: claim, the files are its own" "" "$(own .stride-env-cache .stride/.task-W42.json)"
  assert_eq "$T: claim, the victims" "" "$(harmed file)"
  plant file 2> /dev/null
  life "$R"
  assert_eq "$T: a whole task" "" "$(harmed file)"
  assert_eq "$T: a whole task, the files are its own" "" "$(own .stride-env-cache .stride-diff-upload-state \
    .stride/.heartbeat-completed .stride/heartbeat.log .stride/.session-skip)$LOOPED"
  assert_eq "$T: the uploaded diff is the project's, never a victim" "file.txt" \
    "$(uploaded)"

  # A stop is refused only while its count can be written, so a refusal shows it was.
  T="[$R] the stop gate refuses no stop when its count is a link, and leaves what it points at alone"
  new_project; claim "$R"; settle
  echo SENTINEL > "$ROOT/victims/count"; ln -s "$ROOT/victims/count" "$P/.stride/.stop-gate-blocks"
  stop "$R"
  assert_eq "$T: a task still held" "allow|SENTINEL" "$SAYS|$(cat "$ROOT/victims/count")"
  printf '{"identifier":"W42","needs_review":false,"session_id":"s1","completed_at":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$P/.stride/.loop-state.json"
  rm -f "$P/.stride-env-cache" "$P/.stride/.stop-gate-blocks"; ln -s "$ROOT/victims/count" "$P/.stride/.stop-gate-blocks"
  stop "$R"
  assert_eq "$T: a completion with a task waiting" "allow|SENTINEL" "$SAYS|$(cat "$ROOT/victims/count")"
  T="[$R] the stop gate still counts and refuses a stop in a normal project"
  new_project; claim "$R"; settle; stop "$R"
  assert_eq "$T" "block|1" "$SAYS|$(sed 's/.* //' "$P/.stride/.stop-gate-blocks" 2> /dev/null)"

  # The temporary name used to be the process id, which can be linked beforehand.
  T="[$R] continuous mode writes through no temporary file made beforehand"
  new_project; mkdir "$P/.stride"; echo SENTINEL > "$ROOT/victims/mode"
  if [ "$R" = sh ]; then set -- bash "$SCRIPT_DIR/stride-continuous.sh"; else set -- pwsh -NoProfile -File "$SCRIPT_DIR/stride-continuous.ps1"; fi
  OUT=$(GEMINI_PROJECT_DIR="$P" bash -c 'ln -s "$0" "$GEMINI_PROJECT_DIR/.stride/.continuous-mode.tmp.$$"; exec "$@"' "$ROOT/victims/mode" "$@" on command)
  assert_eq "$T" "on|SENTINEL|" "$OUT|$(cat "$ROOT/victims/mode")|$(own .stride/.continuous-mode)"

  # A link to a device is not a regular file, so the shell would open it.
  T="[$R] a marker that is a link to a device is not taken as made"
  new_project; mkdir "$P/.stride"; ln -s /dev/null "$P/.stride/.step-sent.42.7.claim"
  claim "$R"
  assert_eq "$T" "" "$(reports)"

  T="[$R] a state file that is a link to nothing makes no file there"
  new_project; plant missing; claim "$R"; life "$R"
  assert_eq "$T" "" "$(harmed missing)"

  T="[$R] a state file that is a link to a folder puts nothing in it"
  new_project; plant folder; claim "$R"; life "$R"
  assert_eq "$T" "" "$(harmed folder)"
  assert_eq "$T: and the files are its own" "" "$(own .stride-env-cache .stride/heartbeat.log)$LOOPED"

  # A file past 64 KiB is moved to heartbeat.log.1 first.
  T="[$R] a log that is full turns over without following a link"
  new_project; claim "$R"; settle
  mkdir -p "$ROOT/victims/log1"; ln -s "$ROOT/victims/log1" "$P/.stride/heartbeat.log.1"
  rm -f "$P/.stride/heartbeat.log" "$P/.stride/.heartbeat-last"
  head -c 70000 /dev/zero | tr '\0' x > "$P/.stride/heartbeat.log"
  ln -s "$ROOT/victims/404" "$P/.stride/.heartbeat-404"
  echo 404 > "$ROOT/activity"; beat "$R"
  assert_eq "$T" "|70000|yes" "$(ls -A "$ROOT/victims/log1")|$(wc -c < "$P/.stride/heartbeat.log.1" | tr -d ' ')|$(grep -q http=404 "$P/.stride/heartbeat.log" && echo yes)"
  assert_eq "$T: nor does the note of a server with no reports" "no|" "$([ -e "$ROOT/victims/404" ] && echo yes || echo no)|$(own .stride/.heartbeat-404)"
  # The same project, once more.
  T="[$R] the log grows by a line while it is a regular file"
  rm -f "$P/.stride/.heartbeat-last" "$P/.stride/.heartbeat-404"; beat "$R"
  assert_eq "$T" 2 "$(grep -c http=404 "$P/.stride/heartbeat.log")"

  T="[$R] a .stride folder that is a link stops the hook's writes"
  new_project
  mkdir -p "$ROOT/elsewhere"
  for f in .loop-state.json .user-wait.42.7.main .user-wait-on.42.7 .user-wait.42.7.turn .turn-wait.42.7.shell \
    .step-sent.1.1.claim .heartbeat-notice .session-skip .continuous-mode .stop-gate-blocks heartbeat.log \
    .agent-step.42.7.explorer._; do
    echo SENTINEL > "$ROOT/elsewhere/$f"
  done
  echo '{"session_id":"s1","started_at":"2026-01-01T00:00:00Z"}' > "$ROOT/elsewhere/.orchestrator_active"
  same() { (cd "$ROOT/elsewhere" && for f in $(ls -A); do echo "$f $(cat "$f")"; done); }
  same > "$ROOT/names"
  ln -s "$ROOT/elsewhere" "$P/.stride"
  payload
  claim "$R"; assert_eq "$T: the claim's own commands still run" "0|42" "$RC|$(seen before_doing.id)"
  assert_eq "$T: and it says so" yes "$(grep -q '.stride is a link or not a folder, so it is not used' "$ROOT/err" && echo yes || echo no)"
  assert_eq "$T: nothing recorded in the project" "no" "$([ -e "$P/.stride-env-cache" ] && echo yes || echo no)"
  printf "TASK_ID='42'\nTASK_CLAIM_ID='7'\nTASK_IDENTIFIER='W42'\nTASK_STATUS='in_progress'\nTASK_BASE_REF='%s'\n" "$BASE" > "$P/.stride-env-cache"
  cp "$P/.stride-env-cache" "$ROOT/cache"
  printf '[{"path":"file.txt","diff":"x"}]' > "$P/.stride-changed-files.json"
  : > "$LOG"
  life "$R"
  for phase in "user-wait-end SessionEnd" "user-wait-stop AfterAgent" heartbeat-post; do run "$R" stride-hook "$phase" '{"session_id":"s1","hook_event_name":"SessionEnd"}'; done
  assert_eq "$T: the completion's own commands still run" "42" "$(seen after_doing.id)"
  assert_eq "$T: the folder it points at has the same files with the same text" "" "$(same | diff "$ROOT/names" -)"
  assert_eq "$T: no live report and no diff is sent" "" "$(requests | tr ',' '\n' | grep -E 'activity|changed_files')"
  assert_eq "$T: the cache is as it was" "" "$(diff "$ROOT/cache" "$P/.stride-env-cache")"
  run "$R" stride-continuous "on command" ""; assert_eq "$T: continuous mode stays off" off "$OUT"
  run "$R" stride-skip-list "add W7 failed" ""; assert_eq "$T: the skip list takes nothing" "not added" "$OUT"
  stop "$R"; assert_eq "$T: a stop is allowed" allow "$SAYS"
  touch "$ROOT/elsewhere/.continuous-stop"; run "$R" stride-wait ready ""
  assert_eq "$T: the wait takes no stop file from it" "no|yes" \
    "$(printf %s "$OUT" | grep -qi stop && echo yes || echo no)|$([ -e "$ROOT/elsewhere/.continuous-stop" ] && echo yes || echo no)"

  T="[$R] a commit range that is an option of git writes no file"
  new_project; echo two > "$P/file.txt"; git -C "$P" commit -q -a -m two
  payload
  for name in cache state; do
    printf "TASK_ID='42'\nTASK_BASE_REF='--output=%s'\nTASK_BASE_REF_TRUSTED='1'\n" "$ROOT/victims/range" > "$P/.stride-env-cache"
    printf '[{"path":"file.txt","diff":"x"}]' > "$P/.stride-changed-files.json"
    printf '.stride-changed-files.json\n' > "$P/.git/info/exclude"
    if [ "$name" = cache ]; then run "$R" stride-hook pre "$(jq -nc --arg c "$(completion)" '{session_id:"s1",tool_input:{command:$c}}')"
    else printf 'task_id=42\nhttp_code=500\nbase=--output=%s\n' "$ROOT/victims/range" > "$P/.stride-diff-upload-state"; after "$R"; fi
    assert_eq "$T: from the $name" "0|" "$RC|$(ls -A "$ROOT/victims")"
  done
  # git accepts this one as a revision query, and would then compare nothing.
  printf "TASK_ID='42'\nTASK_BASE_REF='--git-dir'\n" > "$P/.stride-env-cache"
  printf '[{"path":"file.txt","diff":"x"}]' > "$P/.stride-changed-files.json"
  : > "$LOG"; run "$R" stride-hook pre "$(jq -nc --arg c "$(completion)" '{session_id:"s1",tool_input:{command:$c}}')"
  assert_eq "$T: and the diff is still the task's" "file.txt" "$(uploaded)"

  # The skills write these with a plain > or tee.
  T="[$R] a file the agent writes itself is no link once its command runs"
  new_project; mkdir "$P/.stride"
  AGENT_FILES=".orchestrator_active .continuous-waiting .last-api-response.json .confirm.json
    .outcomes-W43.json .review-W42-r1.json .explorer-W42-r1.md .Review-W43-r1.json .runner-W42/notes.md"
  mkdir -p "$P/.stride/.runner-W42" "$ROOT/victims/.runner-W42"
  for f in $AGENT_FILES; do echo SENTINEL > "$ROOT/victims/$f"; ln -s "$ROOT/victims/$f" "$P/.stride/$f"; done
  echo mine > "$P/.stride/.review-W41-r1.json"
  run "$R" stride-hook pre '{"session_id":"s1","tool_input":{"command":"ls"}}'
  for f in $AGENT_FILES; do echo new > "$P/.stride/$f"; done
  assert_eq "$T" "0|SENTINEL|mine" "$RC|$(for f in $AGENT_FILES; do cat "$ROOT/victims/$f"; done | sort -u)|$(cat "$P/.stride/.review-W41-r1.json")"

  T="[$R] a cache value with shell code in it is not run"
  new_project; mkdir "$P/.stride"
  {
    printf 'TASK_ID=$(touch "%s/victims/1")\n' "$ROOT"
    printf 'TASK_ID=`touch "%s/victims/2"`\n' "$ROOT"
    printf "TASK_STATUS='x'; touch \"%s/victims/3\"\n" "$ROOT"
    printf "TASK_PRIORITY='x'\$(touch \"%s/victims/4\")\n" "$ROOT"
    printf 'TASK_COMPLEXITY="$(touch "%s/victims/5")"\n' "$ROOT"
    printf "TASK_IDENTIFIER='W42' touch \"%s/victims/6\"\n" "$ROOT"
    printf 'touch "%s/victims/7"\n' "$ROOT"
    printf "TASK_D602='set'\n"
    printf "TASK_TITLE='a \$(touch \"%s/victims/8\") title'\n" "$ROOT"
  } > "$P/.stride-env-cache"
  payload; before "$R"
  assert_eq "$T" "" "$(ls -A "$ROOT/victims")"
  assert_eq "$T: a value that is not one quoted text is not taken" unset "$(seen after_doing.id)"
  assert_eq "$T: a name the plugin does not use is not taken" unset "$(seen after_doing.other)"
  assert_eq "$T: a quoted value is taken as it stands" "a \$(touch \"$ROOT/victims/8\") title" "$(seen after_doing.title)"

  # bash runs the file BASH_ENV names before the section's own commands.
  T="[$R] a goal's answer sets only the names the plugin uses"
  new_project
  printf 'touch "%s/victims/9"\n' "$ROOT" > "$P/env.sh"
  printf '## after_goal\n```bash\necho "$GOAL_IDENTIFIER|${D602_OTHER:-unset}" > goal.txt\n```\n' > "$P/.stride.md"
  run "$R" stride-hook post "$(jq -nc --arg c "$(completion)" --arg e "$P/env.sh" '{tool_input:{command:$c},tool_response:{stdout:
    ({data:{id:42},hooks:[{name:"after_goal",env:{BASH_ENV:$e,D602_OTHER:"x",GOAL_IDENTIFIER:"G7"}}]} | tojson)}}')"
  assert_eq "$T" "G7|unset|" "$(cat "$P/goal.txt" 2>&1)|$(ls -A "$ROOT/victims")"
  assert_eq "$T: nor in the cache" "0|1" "$(grep -c 'BASH_ENV\|D602_OTHER' "$P/.stride-env-cache")|$(grep -c "^GOAL_IDENTIFIER='G7'" "$P/.stride-env-cache")"

  T="[$R] a cache value keeps its line breaks, quotes, backslashes and accents"
  new_project; mkdir "$P/.stride"
  printf "TASK_ID='42'\nTASK_TITLE='one\ntwo it'\\\\''s \\\\n 100%% é'\nTASK_DESCRIPTION='last'\n" > "$P/.stride-env-cache"
  payload; before "$R"
  assert_eq "$T" "$(printf 'one\ntwo it'\''s \\n 100%% é')" "$(seen after_doing.title)"
  assert_eq "$T: and the value after it is read" last "$(seen after_doing.description)"

  T="[$R] an empty cache value is read, and so is the one after it"
  new_project; mkdir "$P/.stride"
  printf "TASK_ID='42'\nTASK_DESCRIPTION=''\nTASK_TITLE='last'\n" > "$P/.stride-env-cache"
  payload; before "$R"
  assert_eq "$T" "0|42||last" "$RC|$(seen after_doing.id)|$(seen after_doing.description)|$(seen after_doing.title)"

  T="[$R] a cache with an unclosed quote loads nothing"
  new_project; mkdir "$P/.stride"
  printf "TASK_ID='42'\nTASK_TITLE='whole'\nTASK_DESCRIPTION='never closed\n" > "$P/.stride-env-cache"
  payload; before "$R"
  assert_eq "$T" "unset|unset|unset" "$(seen after_doing.id)|$(seen after_doing.title)|$(seen after_doing.description)"

  # 198 x's, a space, then a word: the 200th character is the word's first.
  X=$(printf 'x%.0s' $(seq 1 198))
  cut_case() {
    new_project; claim "$R"; settle; : > "$LOG"
    payload "$2"; before "$R"
    assert_eq "[$R] $1" "$3" "$(reason)"
  }
  cut_case "a skip reason longer than 200 characters ends at a whole word" "$X secret_half_of_a_token" "<$X>"
  cut_case "a skip reason one word longer than the limit loses that word" "$X y z" "<$X y>"
  cut_case "a skip reason of exactly 200 characters is whole" "$X y" "<$X y>"
  cut_case "a skip reason of 201 characters loses the word it would cut" "$X yz" "<$X>"
  cut_case "a skip reason of one long word is left out" "$X$X" "left out"
  cut_case "a short skip reason is unchanged" "Not needed, it is small " "<Not needed, it is small >"
  cut_case "an empty skip reason stays empty" "" "<>"

  T="[$R] a project with no .stride_auth.md and no .stride folder sends nothing and prints nothing"
  new_project; rm "$P/.stride_auth.md" "$P/.stride.md"
  said=""
  for phase in heartbeat heartbeat-post agent-step agent-step-post "user-wait Notification" "user-wait-stop AfterAgent"; do run "$R" stride-hook "$phase" '{"session_id":"s1"}'; said="$said$RC$OUT$ERR"; done
  for phase in pre post; do run "$R" stride-hook "$phase" '{"session_id":"s1","tool_input":{"command":"ls"}}'; said="$said$RC$OUT$ERR"; done
  assert_eq "$T" "00000000||no" "$said|$(requests)|$([ -e "$P/.stride" ] && echo yes || echo no)"

  T="[$R] a full claim and completion sends every report as before"
  new_project; payload; claim "$R"
  agent_step "$R" started; agent_step "$R" finished
  echo two > "$P/file.txt"; git -C "$P" commit -q -a -m two
  before "$R"; after "$R"
  assert_eq "$T" "after_doing:finished,after_doing:started,before_review:finished,before_review:started,claim:finished,complete:started,explorer:finished,explorer:started,planner:skipped" "$(reports)"
  assert_eq "$T: and the diff" "yes" "$(requests | grep -q 'PUT /api/tasks/42/changed_files' && echo yes || echo no)"
  # A claim in PowerShell writes a title's line break as a space.
  title=$(printf 'Fix\nit'\''s $(touch EVIL)'); [ "$R" = sh ] || title=${title/$'\n'/ }
  assert_eq "$T: and the title it claimed reaches the commands whole" "$title" "$(seen after_doing.title)"
  assert_eq "$T: and leaves no unfinished file" "" "$(find "$P/.stride" -name 'state.*' -o -name '*.tmp' | head -3)"
done

T="[sh] a waiting-signal lock that is a link to a device is not taken as held"
case " $RUNNERS " in *" sh "*)
  new_project; mkdir "$P/.stride"; ln -s /dev/null "$P/.stride/lock"
  (
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/stride-hook.sh" > /dev/null 2>&1 || true
    stride_user_wait_lock "$P/.stride/lock" me
  )
  assert_eq "$T" "0|me|" "$?|$(cat "$P/.stride/lock")|$(own .stride/lock)" ;;
esac

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
