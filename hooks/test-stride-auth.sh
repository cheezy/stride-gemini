#!/usr/bin/env bash
# test-stride-auth.sh — tests for how the hooks handle the board token and the
# diff (D603): both come and go only by the ways SECURITY.md describes.
#
# Every case runs against the shell scripts and, when pwsh is installed, against
# the PowerShell ones, through a python3 stand-in server on 127.0.0.1 that logs
# each request. The shell cases call the real curl through a recorder that logs
# its arguments. Every token and address here is made up.
#
# Run: bash hooks/test-stride-auth.sh

set -uo pipefail

# Hermetic: nothing inherited may steer the scripts under test.
AUTH_HOOKS="${STRIDE_AUTH_HOOKS:-}"; AUTH_RUNNERS="${STRIDE_AUTH_RUNNERS:-}"
while IFS= read -r _v; do unset "$_v"; done < <(compgen -e | grep -E '^(TASK_|STRIDE_|GOAL_|CLAUDE_|GEMINI_|HOOK_)')
SCRIPT_DIR="${AUTH_HOOKS:-$(cd "$(dirname "$0")" && pwd)}"

for _need in jq python3 git curl; do
  command -v "$_need" > /dev/null 2>&1 || { echo "FATAL: $_need is required" >&2; exit 1; }
done
RUNNERS="sh"
command -v pwsh > /dev/null 2>&1 && RUNNERS="sh ps1"
# One script family only, to run the two at the same time: sh or ps1.
RUNNERS="${AUTH_RUNNERS:-$RUNNERS}"

PASS=0
FAIL=0
pass() { echo "PASS $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-auth.XXXXXX")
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
# One JSON line per request in requests.log. While the file `redirect` exists,
# every answer is a 302 to /stolen on the same server.
cat > "$ROOT/server.py" << 'PY'
import http.server, json, os, socketserver, sys, time
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open(os.path.join(root, "requests.log"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path,
                                "auth": self.headers.get("Authorization"),
                                "extra": self.headers.get("X-User-Setting"),
                                "body": body.decode("utf-8", "replace")}) + "\n")
        for _ in range(100):
            if not os.path.exists(os.path.join(root, "slow")):
                break
            time.sleep(0.1)
        if os.path.exists(os.path.join(root, "redirect")) and self.path != "/stolen":
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:%d/stolen" % self.server.server_address[1])
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if os.path.exists(os.path.join(root, "refuse")):
            self.send_response(500)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path.startswith("/api/tasks/W9000"):
            answer = {"data": {"identifier": "W9000", "status": "in_progress",
                               "claim_expires_at": "2099-01-01T00:00:00Z", "completed_by_id": None}}
        elif self.path.startswith("/api/tasks/next"):
            answer = {"data": {"identifier": "W9001", "needs_review": False}}
        else:
            answer = {"data": {}}
        raw = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    do_GET = do_POST = do_PUT = do_PATCH = do_CONNECT = handle_any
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
PORT=$(cat "$ROOT/port")
API="http://127.0.0.1:$PORT"
TOKEN="d602_file_token_4c1e"
LEAKED="d602_command_token_9b7f"
LOG="$ROOT/requests.log"

# --- The curl recorder ---
# Logs each argument, and the mode of a body file, then runs the real curl.
mkdir -p "$ROOT/bin" "$ROOT/home" "$ROOT/tmp"
cat > "$ROOT/bin/curl" << REC
#!/usr/bin/env bash
{
  printf 'CALL'
  for a in "\$@"; do
    printf ' [%s]' "\$a"
    case "\$a" in
      @-) ;;
      @*) printf ' mode=%s' "\$(ls -l "\${a#@}" | cut -c1-10)" ;;
    esac
  done
  printf '\n'
} >> "$ROOT/curl.log"
exec "$(command -v curl)" "\$@"
REC
chmod +x "$ROOT/bin/curl"
# A user's curl settings, which every request must ignore.
printf 'header = "X-User-Setting: on"\n' > "$ROOT/home/.curlrc"

# --- Projects and runs ---
auth() { printf -- '- **API URL:** `%s`\n- **Local API Token:** `not_this_one`\n- **API Token:** `%s`\n' "$1" "$2" > "$P/.stride_auth.md"; }

# A git project with one committed change since the claim, and good credentials.
new_project() {
  P="$ROOT/project"
  rm -rf "$P" "$ROOT/redirect" "$ROOT/refuse"
  mkdir -p "$P/.stride"
  {
    git -C "$P" init -q
    git -C "$P" config user.email t@example.com
    git -C "$P" config user.name T
    printf '.stride.md\n.stride-*\n.stride/\n' > "$P/.gitignore"
    echo one > "$P/file.txt"
    git -C "$P" add . && git -C "$P" commit -q -m one
    BASE=$(git -C "$P" rev-parse HEAD)
    echo D602DIFFSENTINEL > "$P/file.txt"
    git -C "$P" commit -q -a -m two
  } > /dev/null 2>&1
  printf '## after_doing\n```bash\necho ran\n```\n\n## before_review\n```bash\necho ran\n```\n\n## after_goal\n```bash\necho "goal $GOAL_IDENTIFIER"\n```\n' > "$P/.stride.md"
  printf "AGENT_NAME='Agent'\nTASK_ID='42'\nTASK_BASE_REF='%s'\n" "$BASE" > "$P/.stride-env-cache"
  auth "$API" "$TOKEN"
}

# run <sh|ps1> <script> <phase> <stdin> -> RC, OUT, ERR, and a fresh LOG
run() {
  : > "$LOG"
  : > "$ROOT/curl.log"
  if [ "$1" = sh ]; then set -- "$2" "$3" "$4" bash "$SCRIPT_DIR/$2.sh"
  else set -- "$2" "$3" "$4" pwsh -NoProfile -File "$SCRIPT_DIR/$2.ps1"; fi
  local _phase="$2" _in="$3"
  shift 3
  [ -z "$_phase" ] || set -- "$@" "$_phase"
  OUT=$(printf '%s' "$_in" | (cd "$P" && HOME="$ROOT/home" TMPDIR="$ROOT/tmp" GEMINI_PROJECT_DIR="${FOLDER:-$P}" \
    PATH="$ROOT/bin:$PATH" "$@" 2> "$ROOT/err"))
  RC=$?
  ERR=$(cat "$ROOT/err")
}
# The completion command, spelling out an address and another token.
COMPLETE="curl -X PATCH $API/api/tasks/42/complete -H \"Authorization: Bearer $LEAKED\""
# The PowerShell script uploads the diff the shell script wrote and builds none.
snapshot() {
  [ "$1" = ps1 ] && [ -d "$P/.git" ] && [ -f "$P/.stride-env-cache" ] && [ ! -L "$P/.stride-changed-files.json" ] || return 0
  (
    base=$(sed -n "s/^TASK_BASE_REF='\(.*\)'$/\1/p" "$P/.stride-env-cache")
    set --
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/stride-hook.sh" > /dev/null 2>&1 || true
    cd "$P" && capture_changed_files "$base" > "$P/.stride-changed-files.json"
  )
}
before() { snapshot "$1"; run "$1" stride-hook pre "$(jq -nc --arg c "$COMPLETE" '{tool_input:{command:$c}}')"; }
# After it, with a response cut short.
after() { [ ! -f "$P/.stride-diff-upload-state" ] || snapshot "$1"; run "$1" stride-hook post "$(jq -nc --arg c "$COMPLETE" '{tool_input:{command:$c},tool_response:{stdout:"{\"data\":{\"id\":42},\"hoo"}}')"; }
stop() {
  cp "$P/.stride-env-cache" "$ROOT/env-cache"
  printf "TASK_IDENTIFIER='W9000'\nTASK_STATUS='in_progress'\n" > "$P/.stride-env-cache"
  rm -f "$P/.stride/.stop-gate-blocks" "$P/.stride/.loop-state.json"
  run "$1" stride-stop-gate "" '{"session_id":"s1","hook_event_name":"AfterAgent"}'
  mv "$ROOT/env-cache" "$P/.stride-env-cache"
}
# The distinct requests, live reports left out: a completion uploads its diff
# before and after its section runs.
requests() { jq -r '"\(.method) \(.path | sub("\\?.*"; ""))"' "$LOG" | grep -v /activity | sort -u | paste -sd, -; }
says() { case "$OUT$ERR" in *"$1"*) echo yes ;; *) echo no ;; esac; }
reports() { jq -r '"\(.method) \(.path) \(.body | fromjson? | .events? // [] | map("\(.step):\(.state // "-")") | join("+"))"' "$LOG"; }
tokens() { jq -r '.auth' "$LOG" | sort -u | paste -sd, -; }
# The files in the uploaded diff.
uploaded() {
  jq -r 'select(.path | endswith("/changed_files")) | .body | fromjson | .changed_files
         | if type == "object" then .data | @base64d | fromjson else . end | .[].path' "$LOG" | sort -u | paste -sd, -
}
# Is this text anywhere in the uploaded diff?
diff_has() {
  jq -r 'select(.path | endswith("/changed_files")) | .body | fromjson | .changed_files.data | @base64d' "$LOG" \
    | grep -qF -- "$1" && echo yes || echo no
}
# One look by the script that waits for work.
waits() {
  : > "$LOG"
  local _cmd="bash $SCRIPT_DIR/stride-wait.sh ready"
  [ "$1" = sh ] || _cmd="pwsh -NoProfile -File $SCRIPT_DIR/stride-wait.ps1 ready"
  OUT=$(cd "$P" && GEMINI_PROJECT_DIR="$P" STRIDE_WAIT_WINDOW_S=1 STRIDE_WAIT_INTERVAL_S=1 STRIDE_WAIT_LONG_POLL_S=0 $_cmd 2> /dev/null)
}
PUT="PUT /api/tasks/42/changed_files"
HELD="GET /api/tasks/W9000"

for R in $RUNNERS; do
  T="[$R] the API address and token are read only from .stride_auth.md, never from the command"
  new_project; before "$R"
  assert_eq "$T: the diff" "$PUT|Bearer $TOKEN" "$(requests)|$(tokens)"
  assert_eq "$T: the diff is whole" "file.txt" "$(uploaded)"
  stop "$R"
  assert_eq "$T: the stop check" "$HELD|Bearer $TOKEN" "$(requests)|$(tokens)"
  rm "$P/.stride_auth.md"
  before "$R"; assert_eq "$T: no file, no diff" "|0" "$(requests)|$RC"
  printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
  after "$R"; assert_eq "$T: no file, no second try" "|0" "$(requests)|$RC"

  T="[$R] the answer to a refused upload is kept as the server gave it"
  new_project; : > "$ROOT/refuse"
  before "$R"; rm -f "$ROOT/refuse"
  assert_eq "$T" "$PUT|http_code=500" "$(requests)|$(grep http_code "$P/.stride-diff-upload-state")"

  T="[$R] a second try of a failed upload uses the file too"
  new_project
  printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
  after "$R"
  assert_eq "$T" "$PUT|Bearer $TOKEN" "$(requests | tr ',' '\n' | grep PUT)|$(tokens)"

  T="[$R] a file with only an address or only a token sends nothing"
  for only in address token; do
    new_project
    if [ "$only" = address ]; then printf -- '- **API URL:** `%s`\n' "$API" > "$P/.stride_auth.md"
    else printf -- '- **API Token:** `%s`\n' "$TOKEN" > "$P/.stride_auth.md"; fi
    before "$R"; assert_eq "$T: $only, diff" "|0" "$(requests)|$RC"
    printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
    after "$R"; assert_eq "$T: $only, after the completion" "|0" "$(requests)|$RC"
    stop "$R"; assert_eq "$T: $only, stop check" "|0" "$(requests)|$RC"
  done

  # 127.1 is this computer to curl and .NET, so a script without the rule
  # would reach the stand-in server; the rule admits only the two exact names.
  T="[$R] an http address that is not this computer sends nothing"
  new_project; auth "http://127.1:$PORT" "$TOKEN"
  before "$R"; assert_eq "$T: diff" "|0" "$(requests)|$RC"
  printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
  after "$R"; assert_eq "$T: after the completion" "|0" "$(requests)|$RC"
  stop "$R"; assert_eq "$T: stop check" "|0" "$(requests)|$RC"

  # In capitals it is still this computer, but not one of the two exact names.
  T="[$R] LOCALHOST in capitals sends nothing"
  new_project; auth "http://LOCALHOST:$PORT" "$TOKEN"
  before "$R"; assert_eq "$T: diff" "|0" "$(requests)|$RC"
  stop "$R"; assert_eq "$T: stop check" "|0" "$(requests)|$RC"
  waits "$R"; assert_eq "$T: wait" "|config missing" "$(requests)|$OUT"

  T="[$R] an https address, localhost and a trailing slash are accepted"
  new_project; auth "http://localhost:$PORT/" "$TOKEN"
  before "$R"; assert_eq "$T: diff" "$PUT" "$(requests)"
  stop "$R"; assert_eq "$T: stop check" "$HELD" "$(requests)"
  auth "https://127.0.0.1:1" "$TOKEN"
  stop "$R"
  assert_eq "$T: the stop check tries https" no "$(says "no API URL or token")"

  T="[$R] a token with characters no token has sends nothing"
  new_project; auth "$API" 'bad!token'
  before "$R"; assert_eq "$T: diff" "" "$(requests)"
  stop "$R"; assert_eq "$T: stop check" "" "$(requests)"

  T="[$R] a redirect is not followed with the token"
  new_project; : > "$ROOT/redirect"
  before "$R"; assert_eq "$T: diff" "$PUT|0" "$(requests)|$RC"
  printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
  after "$R"; assert_eq "$T: after the completion" "$PUT|0" "$(requests)|$RC"
  stop "$R"; assert_eq "$T: stop check" "$HELD|0" "$(requests)|$RC"
  rm -f "$ROOT/redirect"

  T="[$R] a .stride_auth.md in any folder is left out of the uploaded diff, tracked or not"
  new_project
  mkdir -p "$P/tracked/deep" "$P/untracked" "$P/upper" "$P/tracked/café \"q\"" "$P/café \"u\""
  cp "$P/.stride_auth.md" "$P/tracked/deep/.stride_auth.md"
  # git quotes a path with an accent or a quote mark in its listings.
  cp "$P/.stride_auth.md" "$P/tracked/café \"q\"/.stride_auth.md"
  cp "$P/.stride_auth.md" "$P/café \"u\"/.stride_auth.md"
  echo keep > "$P/tracked/deep/kept.txt"
  git -C "$P" add -f .stride_auth.md tracked && git -C "$P" commit -q -m three
  printf 'edited\n' >> "$P/tracked/deep/.stride_auth.md"
  cp "$P/.stride_auth.md" "$P/untracked/.stride_auth.md"
  cp "$P/.stride_auth.md" "$P/upper/.Stride_Auth.MD"
  echo keep > "$P/untracked/my.stride_auth.md"
  before "$R"
  assert_eq "$T" "file.txt,tracked/deep/kept.txt,untracked/my.stride_auth.md" "$(uploaded)"
  assert_eq "$T: nor is its text" no "$(jq -r '.body | fromjson | .changed_files.data // empty | @base64d' "$LOG" | grep -q "$TOKEN" && echo yes || echo no)"
  auth "http://127.0.0.1:1" "$TOKEN"
  before "$R"
  assert_eq "$T: nor in the copy a failed upload leaves" "file.txt,tracked/deep/kept.txt,untracked/my.stride_auth.md" \
    "$(jq -r '.[].path' "$P/.stride-changed-files.json" | sort | paste -sd, -)"

  # The project's .stride_auth.md is a link to a file that did not exist yet.
  T="[$R] credentials written through a link are left out under the other name too"
  new_project; rm "$P/.stride_auth.md"; ln -s notes.md "$P/.stride_auth.md"
  auth "$API" "$TOKEN"
  before "$R"
  assert_eq "$T" "file.txt" "$(uploaded)"
  new_project; mkdir "$P/sub"; ln -s n.md "$P/sub/.stride_auth.md"
  cp "$P/.stride_auth.md" "$P/sub/n.md"; echo keep > "$P/sub/kept.txt"
  git -C "$P" add -f sub && git -C "$P" commit -q -m three
  before "$R"
  assert_eq "$T: in a subfolder" "file.txt,sub/kept.txt" "$(uploaded)"
  if [ "$R" = ps1 ]; then
    new_project
    jq -n --arg t "$TOKEN" '[{path:"kept.txt",diff:"+a"},{path:"notes.md",diff:("+" + $t)}]' > "$P/.stride-changed-files.json"
    run ps1 stride-hook pre "$(jq -nc --arg c "$COMPLETE" '{tool_input:{command:$c}}')"
    assert_eq "$T: in a diff that was there already" "kept.txt" "$(uploaded)"
    printf '[{"diff":"+%s"}]' "$TOKEN" > "$P/.stride-changed-files.json"
    run ps1 stride-hook pre "$(jq -nc --arg c "$COMPLETE" '{tool_input:{command:$c}}')"
    assert_eq "$T: in one that cannot be read" "" "$(requests)"
  fi

  # git diff reads "null" inside a folder it is asked to compare with /dev/null.
  for L in repository link; do
    T="[$R] credentials linked to a file named null are left out: in an untracked $L"
    new_project; rm "$P/.stride_auth.md"
    if [ "$L" = repository ]; then
      git init -q "$P/nested" && echo x > "$P/nested/a" && git -C "$P/nested" add a \
        && git -C "$P/nested" -c user.name=T -c user.email=t@example.com commit -q -m n
      ln -s nested/null "$P/.stride_auth.md"
    else
      mkdir "$P/hidden" && echo '*' > "$P/hidden/.gitignore" && ln -s hidden "$P/shown"
      ln -s hidden/null "$P/.stride_auth.md"
    fi
    auth "$API" "$TOKEN"
    before "$R"
    assert_eq "$T" "yes|no" "$(diff_has D602DIFFSENTINEL)|$(diff_has "$TOKEN")"
  done

  # The diff is taken again after the section, which can have changed folder.
  for FOLDER in "" .; do
    T="[$R] linked credentials are left out when after_doing changes folder: project folder ${FOLDER:-in full}"
    new_project; rm "$P/.stride_auth.md"; mkdir "$P/assets"; echo keep > "$P/assets/kept.txt"
    ln -s assets/notes.md "$P/.stride_auth.md"
    auth "$API" "$TOKEN"
    printf '## after_doing\n```bash\ncd assets\n```\n' > "$P/.stride.md"
    before "$R"
    assert_eq "$T" "0|assets/kept.txt,file.txt|no" "$RC|$(uploaded)|$(diff_has "$TOKEN")"
    assert_eq "$T: nothing is written there" "kept.txt,notes.md" "$(ls -A "$P/assets" | paste -sd, -)"
  done
  FOLDER=""

  # A project can hold its own .stride-env-cache. A claim whose reply cannot be
  # read keeps that file's other lines.
  T="[$R] credentials do not reach the diff through .stride-env-cache"
  new_project; rm "$P/.stride-env-cache"; ln -s .stride_auth.md "$P/.stride-env-cache"
  run "$R" stride-hook post "$(jq -nc --arg c "curl -X POST $API/api/tasks/claim" '{tool_input:{command:$c},tool_response:{stdout:"not a reply"}}')"
  assert_eq "$T: a link is not read" "0|yes" "$(cat "$P/.stride-env-cache" 2> /dev/null | grep -c "$TOKEN")|$(grep -q "$TOKEN" "$P/.stride_auth.md" && echo yes)"
  new_project; echo '.stride/' > "$P/.gitignore"; git -C "$P" add -f .stride-env-cache
  before "$R"
  assert_eq "$T: the file itself is left out" no "$(uploaded | grep -q env-cache && echo yes || echo no)"

  # git reads a path after "--" as a pattern: "*.md" matches the credentials
  # file, and a file replaced by a folder matches everything inside it.
  T="[$R] a file whose name git reads as a pattern does not bring .stride_auth.md with it"
  new_project
  echo swap > "$P/swap"; echo old > "$P/*.md"
  git -C "$P" add -A . && git -C "$P" commit -q -m three
  printf "TASK_ID='42'\nTASK_BASE_REF='%s'\n" "$(git -C "$P" rev-parse HEAD)" > "$P/.stride-env-cache"
  rm "$P/swap"; mkdir "$P/swap"; echo new > "$P/*.md"; echo "$TOKEN" >> "$P/swap/.Stride_Auth.md"
  printf '# edited\n' >> "$P/.stride_auth.md"
  echo in > "$P/swap/kept.txt"
  git -C "$P" add -f -A . && git -C "$P" commit -q -m four
  before "$R"
  assert_eq "$T" "no|yes" "$(diff_has "$TOKEN")|$(diff_has +new)"
  # The same for a file edited since the last commit.
  echo newer > "$P/*.md"; printf '# %s again\n' "$TOKEN" >> "$P/.stride_auth.md"
  before "$R"
  assert_eq "$T: edited since the last commit" "no|yes" "$(diff_has "$TOKEN")|$(diff_has +newer)"

  # git would read the name of this new file as an option and write to stolen.txt.
  T="[$R] a new file named like an option is not read as one"
  new_project; echo kept > "$P/stolen.txt"; echo odd > "$P/--output=stolen.txt"
  before "$R"
  assert_eq "$T" "kept|yes" "$(cat "$P/stolen.txt")|$(diff_has +odd)"

  T="[$R] a .stride_auth.md inside a submodule is left out, whatever git's settings say"
  new_project
  git init -q "$ROOT/sub-src" 2> /dev/null
  (cd "$ROOT/sub-src" && git config user.email t@example.com && git config user.name T && echo a > a.txt && git add . && git commit -q -m a)
  git -C "$P" -c protocol.file.allow=always submodule add -q "$ROOT/sub-src" sub > /dev/null 2>&1
  git -C "$P" commit -q -m sub
  printf "TASK_ID='42'\nTASK_BASE_REF='%s'\n" "$(git -C "$P" rev-parse HEAD)" > "$P/.stride-env-cache"
  git -C "$P/sub" config user.email t@example.com; git -C "$P/sub" config user.name T
  cp "$P/.stride_auth.md" "$P/sub/"; git -C "$P/sub" add -f . && git -C "$P/sub" commit -q -m b
  git -C "$P" config diff.submodule diff
  git -C "$P" commit -q -a -m bump
  before "$R"
  assert_eq "$T" "no|yes" "$(diff_has "$TOKEN")|$(diff_has "+Subproject commit")"
  rm -rf "$ROOT/sub-src"

  T="[$R] a proxy setting does not send a request for this computer elsewhere"
  new_project
  export http_proxy="http://127.0.0.1:$PORT/proxied" ALL_PROXY="http://127.0.0.1:$PORT/proxied"
  before "$R"; assert_eq "$T: diff" "$PUT" "$(requests)"
  stop "$R"; assert_eq "$T: stop check" "$HELD" "$(requests)"
  waits "$R"; assert_eq "$T: wait" "GET /api/tasks/next" "$(requests)"
  printf "TASK_CLAIM_ID='7'\n" >> "$P/.stride-env-cache"
  before "$R"; sleep 1
  assert_eq "$T: live reports" "yes|0" "$([ -n "$(reports | grep '^POST /api/tasks/42/activity')" ] && echo yes)|$(jq -r .path "$LOG" | grep -c '^http')"
  unset http_proxy ALL_PROXY

  # An https server the user reaches directly must not be sent to the proxy.
  T="[$R] the user's own no_proxy list still holds for an https server"
  new_project; auth "https://stride.invalid" "$TOKEN"
  export https_proxy="http://127.0.0.1:$PORT"
  before "$R"; assert_eq "$T: the proxy is used without it" "CONNECT stride.invalid:443" "$(requests)"
  export no_proxy="stride.invalid"
  before "$R"; assert_eq "$T: diff" "" "$(requests)"
  after "$R"; assert_eq "$T: after the completion" "" "$(requests)"
  stop "$R"; assert_eq "$T: stop check" "" "$(requests)"
  waits "$R"; assert_eq "$T: wait" "" "$(requests)"
  unset https_proxy no_proxy

  # Cut at the first odd character, each would name another server.
  T="[$R] an address with other characters is refused whole, never cut short"
  for bad in "http://127.0.0.1:$PORT@example.invalid" "http://localhost:$PORT/ä" "http://127.0.0.1:$PORT\"x" "http://127.0.0.1:$PORT)x" "http://127.0.0.1:$PORT x"; do
    new_project; auth "$bad" "$TOKEN"
    before "$R"; assert_eq "$T: diff ($bad)" "" "$(requests)"
    stop "$R"; assert_eq "$T: stop check ($bad)" "" "$(requests)"
    waits "$R"; assert_eq "$T: wait ($bad)" "|config missing" "$(requests)|$OUT"
  done
  new_project; auth "https://127.0.0.1:$PORT/ä" "$TOKEN"
  waits "$R"; assert_eq "$T: wait, over https" "|config missing" "$(requests)|$OUT"
  new_project; auth "$API" 'bad!token'
  waits "$R"; assert_eq "$T: nor a token, in the wait" "|config missing" "$(requests)|$OUT"

  T="[$R] a project with no .stride_auth.md and no .stride folder sends nothing and prints nothing"
  new_project; rm -rf "$P/.stride" "$P/.stride.md" "$P/.stride_auth.md" "$P/.stride-env-cache"
  before "$R"; assert_eq "$T: before a completion" "|||0" "$(cat "$LOG")|$OUT|$ERR|$RC"
  run "$R" stride-hook heartbeat '{}'
  assert_eq "$T: on a tool call" "|||0" "$(cat "$LOG")|$OUT|$ERR|$RC"
  assert_eq "$T: and leaves no folder behind" no "$([ -e "$P/.stride" ] && echo yes || echo no)"
  run "$R" stride-stop-gate "" '{"session_id":"s1","hook_event_name":"AfterAgent"}'
  assert_eq "$T: on a stop" "||0" "$(cat "$LOG")|$OUT|$RC"

  T="[$R] a full claim and completion against a local fake server sends every report as before"
  new_project
  printf '## before_doing\n```bash\ntrue\n```\n\n' >> "$P/.stride.md"
  task='{"id":42,"identifier":"W42","title":"t","description":"d","status":"in_progress","complexity":"small","priority":"low","needs_review":true}'
  claim='{"data":'$task',"claim_id":7,"hook":{"name":"before_doing","env":{"TASK_ID":"42","TASK_IDENTIFIER":"W42","TASK_NEEDS_REVIEW":"true","AGENT_NAME":"Agent"}}}'
  run "$R" stride-hook post "$(jq -nc --arg c "curl -X POST $API/api/tasks/claim" --arg o "$claim" '{tool_input:{command:$c},tool_response:{stdout:$o}}')"
  sleep 1
  all=$(reports)
  echo changed > "$P/file.txt"
  before "$R"; sleep 1
  all="$all
$(reports)"
  used=$(tokens)
  done_reply=$(jq -nc --argjson t "$task" '{data: ($t + {status: "review"}), hooks: []}')
  run "$R" stride-hook post "$(jq -nc --arg c "$COMPLETE" --arg o "$done_reply" '{tool_input:{command:$c},tool_response:{stdout:$o}}')"; sleep 1
  all="$all
$(reports)"
  assert_eq "$T" "POST /api/tasks/42/activity after_doing:finished
POST /api/tasks/42/activity after_doing:started
POST /api/tasks/42/activity before_review:finished
POST /api/tasks/42/activity before_review:started
POST /api/tasks/42/activity claim:finished
POST /api/tasks/42/activity complete:started
PUT /api/tasks/42/changed_files" "$(printf '%s\n' "$all" | sed 's/ *$//' | grep -v '^$' | sort -u)"
  assert_eq "$T: all with the file's token" "Bearer $TOKEN|Bearer $TOKEN" "$used|$(tokens)"
done

# --- The shell scripts' curl calls ---
T="the token and the diff do not appear in the arguments of any curl call"
new_project
before sh; calls=$(cat "$ROOT/curl.log")
printf 'task_id=42\nhttp_code=500\n' > "$P/.stride-diff-upload-state"
after sh; calls="$calls
$(cat "$ROOT/curl.log")"
stop sh; calls="$calls
$(cat "$ROOT/curl.log")"
printf '{"identifier":"W8999","needs_review":false,"completed_at":"2026-12-02T00:00:00Z","session_id":"s1"}\n' > "$P/.stride/.loop-state.json"
rm -f "$P/.stride/.stop-gate-blocks" "$P/.stride-env-cache"
run sh stride-stop-gate "" '{"session_id":"s1","hook_event_name":"AfterAgent"}'; calls="$calls
$(cat "$ROOT/curl.log")"
calls=$(printf '%s\n' "$calls" | grep '^CALL' | grep -v -- '--version')
for path in changed_files tasks/W9000 tasks/next; do
  assert_eq "$T: the $path call was made" yes "$(printf '%s\n' "$calls" | grep -q "$path" && echo yes || echo no)"
done
assert_eq "$T: the token" 0 "$(printf '%s\n' "$calls" | grep -c "$TOKEN")"
assert_eq "$T: the diff" 0 "$(printf '%s\n' "$calls" | grep -c 'SENTINEL\|"data":\|"diff"')"

# Each curl call that carries the token, wherever it is, asks for the proxy rule.
T="every curl call with the token keeps a request for this computer out of a proxy"
missing=$(cat "$SCRIPT_DIR"/stride-hook.sh "$SCRIPT_DIR"/stride-stop-gate.sh "$SCRIPT_DIR"/stride-wait.sh \
  | grep -F "Authorization: Bearer %s" | grep -vcF 'curl -q -s')
assert_eq "$T: all are one line" 0 "$missing"
missing=$(cat "$SCRIPT_DIR"/stride-hook.sh "$SCRIPT_DIR"/stride-stop-gate.sh "$SCRIPT_DIR"/stride-wait.sh \
  | grep -F "Authorization: Bearer %s" | grep -vF '$(stride_no_proxy "$')
assert_eq "$T" "" "$missing"
T="every curl call ignores the user's curl settings and has a time limit"
assert_eq "$T: settings" "" "$(printf '%s\n' "$calls" | grep -v '^CALL \[-q\]')"
assert_eq "$T: time limit" "" "$(printf '%s\n' "$calls" | grep -v '\[--max-time\] \[[0-9]')"
new_project; before sh
assert_eq "$T: the server sees none of them" null "$(jq -r '.extra' "$LOG" | sort -u)"
assert_eq "$T: in every script" "" \
  "$(grep -nE '(^|[ (|])curl +-' "$SCRIPT_DIR"/stride-*.sh "$SCRIPT_DIR/check-plugin-current.sh" | grep -vE ':[0-9]+: *#|curl -q |Refused|printf|echo|"[^"]*curl -[^q]' | cut -c1-160)"

T="the uploaded diff goes through a private temporary file that is deleted"
new_project; before sh
assert_eq "$T: readable by its owner only" "-rw-------" "$(grep changed_files "$ROOT/curl.log" | sed 's/.*mode=//; s/ .*//' | sort -u)"
assert_eq "$T: deleted" "" "$(ls "$ROOT/tmp" | grep stride-upload)"

T="an interrupted upload leaves no temporary file behind"
touch "$ROOT/slow"
: > "$LOG"
( cd "$P" && HOME="$ROOT/home" TMPDIR="$ROOT/tmp" GEMINI_PROJECT_DIR="$P" exec bash -c '
  hook="$1"; dir="$2"; api="$3"; tok="$4"; set --
  source "$hook" 2> /dev/null; PROJECT_DIR="$dir"
  printf "[]" > "$dir/.stride-changed-files.json"
  code=$(upload_changed_files_snapshot 42 "$api" "$tok" 2> /dev/null)
' _ "$SCRIPT_DIR/stride-hook.sh" "$P" "$API" "$TOKEN" ) &
slow_pid=$!
for _i in $(seq 1 40); do [ -s "$LOG" ] && break; sleep 0.1; done
during=$(ls "$ROOT/tmp" | grep -c stride-upload)
kids=$(pgrep -P "$slow_pid")
kill -TERM $kids $(for k in $kids; do pgrep -P "$k"; done) 2> /dev/null
wait "$slow_pid" 2> /dev/null
rm -f "$ROOT/slow"
assert_eq "$T" "1|0" "$during|$(ls "$ROOT/tmp" | grep -c stride-upload)"

T="without base64 the diff is uploaded as plain JSON"
new_project
printf '[{"path":"a b.txt","diff":"100%%s \\\\n \\"q\\""}]' > "$P/.stride-changed-files.json"
: > "$LOG"
got=$(
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/stride-hook.sh" 2> /dev/null || true
  PROJECT_DIR="$P"
  base64() { return 1; }
  upload_changed_files_snapshot 42 "$API" "$TOKEN"
)
assert_eq "$T" '200|{"changed_files":[{"path":"a b.txt","diff":"100%s \\n \"q\""}]}' "$got|$(jq -r '.body' "$LOG")"

T="an upload with no place for its temporary file sends nothing"
printf '[]' > "$P/.stride-changed-files.json"
: > "$LOG"
got=$(
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/stride-hook.sh" 2> /dev/null || true
  PROJECT_DIR="$P" TMPDIR="$ROOT/no-such-folder"
  upload_changed_files_snapshot 42 "$API" "$TOKEN" 2> /dev/null
)
assert_eq "$T" "000|" "$got|$(cat "$LOG")"

# --- The Windows script's second look at a snapshot it did not build ---
case "$RUNNERS" in
  *ps1*)
    T="[ps1] a stored diff that names a .stride_auth.md in a folder loses that entry"
    new_project; rm -rf "$P/.git"
    printf '[{"path":"a.txt","diff":"x"},{"path":"sub/.stride_auth.md","diff":"y"}]' > "$P/.stride-changed-files.json"
    after ps1
    assert_eq "$T" "a.txt" "$(uploaded)"
    T="[ps1] a stored diff that cannot be read and names one is not sent"
    rm -f "$P/.stride-diff-upload-state"
    printf '[{"diff":"x"},{"path":"sub/.stride_auth.md","diff":"y"}]' > "$P/.stride-changed-files.json"
    after ps1
    assert_eq "$T" "" "$(requests)"
    ;;
esac

echo
echo "Passed: $PASS  Failed: $FAIL"
command -v pwsh > /dev/null 2>&1 || echo "(pwsh not installed: the PowerShell cases were skipped)"
[ "$FAIL" -eq 0 ]
