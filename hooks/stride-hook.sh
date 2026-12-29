#!/usr/bin/env bash
# stride-hook.sh — Bridges Gemini CLI hooks to Stride .stride.md hook execution
#
# Called by Gemini CLI's BeforeTool/AfterTool hooks (configured in hooks.json).
# Receives hook JSON on stdin, determines if the shell command is a Stride API call,
# and if so, parses and executes the corresponding .stride.md section.
#
# IMPORTANT: Gemini CLI requires JSON-only stdout. All debug/progress output
# must go to stderr. Only the final structured JSON result goes to stdout.
#
# Usage: echo '{"tool_input":{"command":"curl ..."}}' | stride-hook.sh <pre|post>
#
# Exit codes:
#   0 — Success (or not a Stride API call)
#   2 — Hook command failed (blocks the tool call in BeforeTool context)

set -uo pipefail

PHASE="${1:-}"
PROJECT_DIR="${GEMINI_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}"
# (D603) A section's own `cd` must not change which folder a relative one names.
case "$PROJECT_DIR" in
  /* | [A-Za-z]:*) ;;
  *) PROJECT_DIR=$(cd "$PROJECT_DIR" 2>/dev/null && pwd) || PROJECT_DIR="${GEMINI_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}" ;;
esac
STRIDE_MD="$PROJECT_DIR/.stride.md"
ENV_CACHE="$PROJECT_DIR/.stride-env-cache"
# (W2144) The loop-state record the Stop/AfterAgent gate reads. THE HOOK writes
# this, never the agent: an agent-written marker is exactly as skippable as the
# instruction it replaces, which is the whole reason the gate reads a file the
# agent never touches. Path is identical to the Claude Code original (W2123) —
# both ports must interoperate on one path.
LOOP_STATE_FILE="$PROJECT_DIR/.stride/.loop-state.json"

# (D603) The claim's cache text while .stride is not used and none is written.
STRIDE_CLAIM_CACHE=""

# (D603) A project folder can hold files someone else made, so no write to the
# plugin's state may follow a link out of it. Every state file in .stride and in
# the project folder is written through these helpers.

# True while .stride may be used: a real directory, or absent. A link, or
# anything else of that name, is never used, and nothing is then recorded.
stride_dir_ok() {
  [ ! -L "$PROJECT_DIR/.stride" ] || return 1
  [ ! -e "$PROJECT_DIR/.stride" ] || [ -d "$PROJECT_DIR/.stride" ]
}

stride_dir_make() {
  stride_dir_ok && mkdir -p "$PROJECT_DIR/.stride" 2>/dev/null
}

# Renames the finished temporary file $1 onto the state file $2. A link at $2 is
# removed first: mv replaces a link to a file, but moves INTO a linked
# directory. On failure (a directory at $2, say) $1 is removed.
stride_state_commit() {
  [ -L "$2" ] && rm -f "$2" 2>/dev/null
  if [ ! -L "$2" ] && [ ! -d "$2" ] && mv -f "$1" "$2" 2>/dev/null; then
    return 0
  fi
  rm -f "$1" 2>/dev/null
  return 1
}

# Writes stdin to the state file $1 through a temporary file and a rename.
stride_state_write() {
  local _sw_tmp
  if ! stride_dir_make || ! _sw_tmp=$(mktemp "$PROJECT_DIR/.stride/state.XXXXXX" 2>/dev/null); then
    cat > /dev/null 2>&1
    return 1
  fi
  if ! cat > "$_sw_tmp" 2>/dev/null; then
    rm -f "$_sw_tmp" 2>/dev/null
    return 1
  fi
  stride_state_commit "$_sw_tmp" "$1"
}

# Appends stdin to the state file $1 only while it is a regular file; anything
# else is replaced, never written through.
stride_state_append() {
  if stride_dir_ok && [ -f "$1" ] && [ ! -L "$1" ]; then
    cat >> "$1" 2>/dev/null
  else
    stride_state_write "$1"
  fi
}

# The skills' own commands write files in .stride with a plain > or tee, which
# would follow a link. So the hook removes the links in it before every Bash
# command, whatever their names, and those one folder down. Real files stay.
# attachments is left alone: a download through a link there is refused below.
stride_agent_links_clear() {
  stride_dir_ok && [ -d "$PROJECT_DIR/.stride" ] || return 0
  find "$PROJECT_DIR/.stride/" -maxdepth 2 \
    \( -path '*/.stride/attachments' -o -path '*/.stride//attachments' \) -prune \
    -o -type l -exec rm -f {} + > /dev/null 2>&1 || :
  return 0
}
if [ "$PHASE" = "pre" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_links_clear
fi
# A cache that is a link would be read through it, and the text of the file it
# points at, such as the credentials, copied into the project.
if [ "$PHASE" = "pre" ] || [ "$PHASE" = "post" ]; then
  if [ -L "$ENV_CACHE" ]; then rm -f "$ENV_CACHE" 2>/dev/null || :; fi
fi

# The two state paths kept in variables name nothing at all while .stride is not
# used: below a file, no path can exist.
if ! stride_dir_ok; then
  RESPONSE_FILE=/dev/null/.stride
  LOOP_STATE_FILE=/dev/null/.stride
fi

# --- Platform detection: delegate to PowerShell on native Windows ---
# Git Bash (OSTYPE=msys*) and WSL have full bash — run directly.
# Native Windows without bash (COMSPEC set, no OSTYPE) → delegate to .ps1
_delegate_to_ps1=false
if [ -z "${OSTYPE:-}" ] && [ -n "${COMSPEC:-}" ]; then
  _delegate_to_ps1=true
fi

if [ "$_delegate_to_ps1" = "true" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  PS1_SCRIPT="$SCRIPT_DIR/stride-hook.ps1"
  # (W3391) The waiting hooks run on BeforeTool and AfterAgent too, where a
  # non-zero exit can deny the tool call or hold the turn: silent, always 0.
  case "$PHASE" in
    user-wait | user-wait-end | user-wait-stop)
      [ -f "$PS1_SCRIPT" ] && command -v powershell.exe > /dev/null 2>&1 \
        && powershell.exe -ExecutionPolicy Bypass -File "$PS1_SCRIPT" "$PHASE" "${2:-}" > /dev/null 2>&1
      exit 0
      ;;
  esac
  if [ ! -f "$PS1_SCRIPT" ]; then
    echo "stride-hook.sh: Windows detected but stride-hook.ps1 not found at $PS1_SCRIPT" >&2
    exit 2
  fi
  if ! command -v powershell.exe > /dev/null 2>&1; then
    echo "stride-hook.sh: Windows detected but powershell.exe not found in PATH" >&2
    exit 2
  fi
  exec powershell.exe -ExecutionPolicy Bypass -File "$PS1_SCRIPT" "$PHASE"
fi

# --- (W3252) Heartbeat-only path, a port of stride W3188 and W3189 ----------
# hooks.json runs `stride-hook.sh heartbeat` before every tool call and
# `stride-hook.sh heartbeat-post` after it (W3189), a subagent's
# included, so a working agent keeps its task's signal fresh with no background
# process and no instruction it could skip. This block sits ABOVE every other
# definition on purpose: bash parses a script as it runs it, so the heartbeat
# exits having parsed about a thousand lines rather than nearly eight thousand.
#
# THIS PATH NEVER READS STDIN. The hook input carries the tool input, and the
# tool input can hold a token. Nothing below touches fd 0; the post goes out
# with </dev/null. The dispatch at the end of the block returns before the
# `INPUT=$(cat)` far below.
#
# What it does, in order, each step cheap enough to run on every tool call:
#   1. No .stride.md, no .stride-env-cache, or STRIDE_LIVE_REPORTING off: exit.
#   2. The last post (.stride/.heartbeat-last) is 60 s old or less: exit.
#   3. The cache names no task with a TASK_CLAIM_ID: exit. An older server's
#      claim response carries no claim_id, so it never gets one.
#   4. A 409 already stopped this task:claim pair: exit until the next claim.
#   5. A `live_reporting: off` line in .stride.md: exit.
#   6. No usable API URL and token in .stride_auth.md: exit. Only that file is
#      read, never the tool input and never a URL from task content.
#   7. Write the new stamp, then post in the background with a 2-second curl
#      timeout and exit 0. A failed or slow post is logged to
#      .stride/heartbeat.log; it never fails or delays the tool call.
#
# stride-hook.ps1 carries the same path, and both send the same request bytes:
# method, path, Content-Type, User-Agent, Authorization and body.

# (W3284, a port of stride W3280) The hook outcome state the block below reads,
# declared here for `set -u`. gemini_route_completion sets the route for a
# completion, record_loop_state_for_completion the task a needs_review
# completion left held, and the block's own post functions the rest: one
# 2-second budget for a hook run's foreground activity posts.
STRIDE_ROUTE_ENDPOINT=""
STRIDE_ROUTE_TASK_ID=""
STRIDE_ACTIVITY_DOWN=0
STRIDE_ACTIVITY_SPENT_MS=0
STRIDE_POST_MS=0
STRIDE_POST_MAX_S=2
STRIDE_REVIEW_HELD_TID=""
# (W3378) The HTTP status of the last activity post, 000 when it got no answer;
# only the waiting signal's worker reads it.
STRIDE_POST_CODE=""
STRIDE_GATE_TID=""
STRIDE_GATE_CID=""
STRIDE_OUTCOME_STEP=""
STRIDE_OUTCOME_TID=""
STRIDE_OUTCOME_CID=""
STRIDE_OUTCOME_ATTEMPT=""
STRIDE_OUTCOME_REVIEW=""

# (W3333, a port of stride W3273) The workflow_steps reason_code values a skipped
# step event may carry: the server's WorkflowSteps.skip_reason_codes/0. stride
# defines it outside the heartbeat block, so it is defined here, just above it.
STRIDE_STEP_REASON_CODES='["decision_matrix_skip","ran_inline","hook_body_empty","subsumed_by_task_spec","folded_into_prior_step","matrix_deviation"]'
# (D603) At most 200 code points, cut back to the end of the last whole word (a
# run with no space, tab, CR or LF): half a secret would pass the server's
# redaction. Empty when the first word is longer than that.
STRIDE_JQ_WORD_CUT='def word_cut: if length > 200 then (if (.[200:201] | test("^[ \t\r\n]")) then .[0:200] else (.[0:200] | sub("[^ \t\r\n]+$"; "")) end | sub("[ \t\r\n]+$"; "")) else . end;'

STRIDE_HEARTBEAT_INTERVAL=60
STRIDE_HEARTBEAT_UA='curl/8.0 (stride-heartbeat)'
# (W3189) The fixed text an agent receives once its claim is gone. ASCII on
# purpose: stride-hook.ps1 has no BOM, so Windows PowerShell 5.1 would misread
# an em dash, and both twins must print the same bytes. Nothing from the
# server's response is ever added to it.
STRIDE_STOP_NOTICE='this task is no longer yours - stop and run the next-task step'

# True when STRIDE_LIVE_REPORTING turns reporting off: 0, false, off or no, in
# any case. Unset or anything else leaves it on (decision 20: no feature flag).
stride_live_reporting_env_off() {
  case "${STRIDE_LIVE_REPORTING:-}" in
    0 | [Ff][Aa][Ll][Ss][Ee] | [Oo][Ff][Ff] | [Nn][Oo]) return 0 ;;
  esac
  return 1
}

# True when .stride.md holds a `live_reporting: off` line (or false, no, 0)
# outside a ``` fence. Fenced lines are hook commands, never settings.
stride_live_reporting_file_off() {
  [ -f "$STRIDE_MD" ] || return 1
  LC_ALL=C awk '
    /^[ \t]*```/ { fence = !fence; next }
    !fence {
      line = tolower($0)
      sub(/\r$/, "", line)
      if (line ~ /^live_reporting:[ \t]*(off|false|no|0)[ \t]*$/) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }
  ' "$STRIDE_MD" 2>/dev/null
}

# Prints TASK_ID, TASK_CLAIM_ID and AGENT_NAME from the env cache, one per
# line, each empty when absent. Quote-aware: a multi-line TASK_DESCRIPTION is
# task text, so a continuation line inside it that reads `TASK_ID='1'` is a
# forgery and is skipped. Only single-line values with no embedded quote are
# taken; the last top-level record wins, as `source` would have it.
stride_heartbeat_read_cache() {
  LC_ALL=C awk -v q="'" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    function val(s,   v) {
      v = substr(s, index(s, "=") + 1)
      sub(/\r$/, "", v)
      if (length(v) >= 2 && substr(v, 1, 1) == q && substr(v, length(v), 1) == q) {
        v = substr(v, 2, length(v) - 2)
        if (index(v, q) == 0) return v
      }
      return ""
    }
    BEGIN { inq = 0; esc = 0 }
    {
      if (!inq) {
        if (substr($0, 1, 8) == "TASK_ID=") tid = val($0)
        else if (substr($0, 1, 14) == "TASK_CLAIM_ID=") cid = val($0)
        else if (substr($0, 1, 11) == "AGENT_NAME=") agent = val($0)
      }
      scan($0)
    }
    # A closing "." line, so an empty AGENT_NAME survives the strip of
    # trailing newlines by command substitution and cannot shift the claim
    # id into its place.
    END { printf "%s\n%s\n%s\n.\n", tid, cid, agent }
  ' "$ENV_CACHE" 2>/dev/null
}

# True (0) when a heartbeat is due: the stamp is missing, unreadable, not a
# number, more than STRIDE_HEARTBEAT_INTERVAL seconds old, or in the future
# (a future stamp would otherwise silence the heartbeat until the clock caught
# up, so it costs at most one extra post and is rewritten).
stride_heartbeat_due() {
  local _stamp="$1" _now="$2" _last="" _age
  [ -f "$_stamp" ] || return 0
  { IFS= read -r _last < "$_stamp"; } 2>/dev/null || :
  _last=${_last%$'\r'}
  case "$_last" in
    '' | *[!0-9]*) return 0 ;;
  esac
  [ "${#_last}" -le 12 ] || return 0
  _age=$(( _now - _last ))
  [ "$_age" -gt "$STRIDE_HEARTBEAT_INTERVAL" ] && return 0
  [ "$_age" -lt 0 ] && return 0
  return 1
}

# The plugin version from gemini-extension.json at the extension root (one level above hooks/), or
# empty. Read with sed rather than jq, which may be missing.
stride_plugin_version() {
  local _dir _manifest _v=""
  _dir=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd) || return 0
  _manifest="$_dir/../gemini-extension.json"
  [ -f "$_manifest" ] || return 0
  _v=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*$/\1/p' "$_manifest" 2>/dev/null | head -n 1)
  case "$_v" in
    '' | *[!0-9A-Za-z.+-]*) return 0 ;;
  esac
  [ "${#_v}" -le 40 ] || return 0
  printf '%s' "$_v"
}

# The request body: compact JSON in a fixed key order, built by hand so the
# PowerShell twin can produce the same bytes. agent_name and client are left
# out rather than escaped when their value is outside a JSON-safe charset.
# (W3273) $4, optional, is the events list without its brackets, for a step
# event; the heartbeat passes none and its bytes are unchanged.
stride_heartbeat_body() {
  local _cid="$1" _agent="$2" _ver="$3" _events="${4:-}" _body
  [ -n "$_events" ] || _events='{"step":"heartbeat"}'
  _body="{\"claim_id\":$_cid"
  case "$_agent" in
    '' | *[!A-Za-z0-9\ ._:\(\)/+-]*) : ;;
    *) [ "${#_agent}" -le 255 ] && _body="$_body,\"agent_name\":\"$_agent\"" ;;
  esac
  _body="$_body,\"events\":[$_events]"
  [ -n "$_ver" ] && _body="$_body,\"client\":{\"plugin\":\"stride-gemini\",\"version\":\"$_ver\"}"
  printf '%s}' "$_body"
}

# (D603) curl's options that keep a request to this computer out of a proxy,
# for an http address only: the resolvers let http through for this computer
# alone, and --noproxy would replace the user's own no_proxy list for https.
# Used unquoted, so that it adds two arguments or none.
stride_no_proxy() {
  case "$1" in http://*) printf '%s' '--noproxy localhost,127.0.0.1' ;; esac
}

# The production API URL and token from .stride_auth.md, and nothing else: no
# fallback to the tool input, whose text a project can shape. Every request
# this script makes takes them from here (D603), and a caller that gets an
# empty URL or token sends nothing. Each is validated so a CR or LF can never
# reach a header.
stride_heartbeat_auth_url() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _url=""
  [ -f "$_auth" ] || return 0
  _url=$(grep -E '\*\*API URL:\*\*' "$_auth" 2>/dev/null | grep -oE '`https?://[^`]*|https?://[^`<>)"[:space:]]+' | head -n 1 | tr -d '`')
  _url=${_url%/}
  printf '%s' "$_url" | grep -qE '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' || return 0
  # Plain http only to a loopback API: the token rides in every heartbeat, so
  # it never crosses a network in clear. The host is anchored exactly, as the
  # attachment fetch anchors it, with an optional port and path; a prefix match
  # would admit a DNS name such as 127.0.0.1.example.com.
  case "$_url" in
    https://*) ;;
    *) printf '%s' "$_url" | grep -qE '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$' || return 0 ;;
  esac
  printf '%s' "$_url"
}

stride_heartbeat_auth_token() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _tok=""
  [ -f "$_auth" ] || return 0
  _tok=$(grep -E '\*\*API Token:\*\*' "$_auth" 2>/dev/null | grep -oE '`[^`]+`' | head -n 1 | tr -d '`')
  case "$_tok" in
    '' | *[!A-Za-z0-9._~+/=-]*) return 0 ;;
  esac
  printf '%s' "$_tok"
}

# One line to .stride/heartbeat.log, which is rotated once past 64 KiB. Only
# fixed fields are ever written: task id, HTTP status, curl exit and a server
# error code of [a-z_]. Never the token, a header or a response body.
stride_heartbeat_log() {
  local _dir="$PROJECT_DIR/.stride" _log _size
  _log="$_dir/heartbeat.log"
  stride_dir_make || return 0
  if [ -f "$_log" ]; then
    _size=$(wc -c < "$_log" 2>/dev/null | tr -d ' ')
    case "$_size" in
      '' | *[!0-9]*) : ;;
      *) [ "$_size" -gt 65536 ] && stride_state_commit "$_log" "$_log.1" ;;
    esac
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "$1" \
    | stride_state_append "$_log" || :
}

# (W3189) True for the 409 codes that mean this agent no longer holds the
# claim. Any other 409 still stops the heartbeat, with no notice.
stride_heartbeat_stop_code_notifies() {
  case "$1" in
    claim_released | claim_expired | not_claim_holder) return 0 ;;
  esac
  return 1
}

# (W3189) Leaves .stride/.heartbeat-notice holding "tid:cid code", written to a
# temp file and moved so a reader never sees half a line.
stride_heartbeat_record_notice() {
  printf '%s:%s %s\n' "$1" "$2" "$3" | stride_state_write "$PROJECT_DIR/.stride/.heartbeat-notice" || :
  return 0
}

# (W3189) The one line the PostToolUse heartbeat prints for a stop notice:
# exit 0 with additionalContext for the model and systemMessage for the user.
# No decision or continue key, so the tool call is never blocked.
stride_heartbeat_stop_json() {
  printf '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"%s"},"systemMessage":"%s"}\n' \
    "$STRIDE_STOP_NOTICE" "$STRIDE_STOP_NOTICE"
}

# (W3189) Hands a pending stop notice to the agent exactly once. The notice is
# claimed by renaming it, so of two heartbeats racing only one prints. It is
# printed only while the env cache still names the same task:claim pair; a
# notice for an older claim (the task was claimed again since) is dropped.
# Runs before the due check and whatever STRIDE_LIVE_REPORTING says: a notice
# exists only because a heartbeat went out, and the agent must still stop.
stride_heartbeat_deliver_notice() {
  local _dir="$PROJECT_DIR/.stride" _notice _taken _line="" _pair _out _tid _rest _cid
  _notice="$_dir/.heartbeat-notice"
  [ -f "$_notice" ] || return 0
  stride_dir_ok || return 0
  _taken="$_dir/.heartbeat-notice-taken.$$"
  [ ! -e "$_taken" ] && [ ! -L "$_taken" ] || return 0
  mv "$_notice" "$_taken" 2>/dev/null || return 0
  { IFS= read -r _line < "$_taken"; } 2>/dev/null || :
  rm -f "$_taken" 2>/dev/null
  _line=${_line%$'\r'}
  _pair=${_line%% *}
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  [ -n "$_tid" ] && [ -n "$_cid" ] || return 0
  [ "$_pair" = "$_tid:$_cid" ] || return 0
  stride_heartbeat_stop_json
  return 0
}

# (W3280) curl's %{time_total} ($1, seconds with a fraction) as whole
# milliseconds, or 0 when it is not a number.
stride_seconds_to_ms() {
  local _s="${1%%.*}" _f=""
  case "$1" in *.*) _f=${1#*.} ;; esac
  _f="${_f}000"
  _f=${_f:0:3}
  case "$_s" in '' | *[!0-9]*) printf '0'; return 0 ;; esac
  case "$_f" in *[!0-9]*) printf '0'; return 0 ;; esac
  [ "${#_s}" -le 6 ] || { printf '0'; return 0; }
  printf '%s' $(( 10#$_s * 1000 + 10#$_f ))
}

# The post itself, run in the background by stride_heartbeat_main. The token
# reaches curl on stdin (-H @-), never in its argv, the stride-wait.sh pattern.
# (W3273) $6, optional, is the step a step event reports (claim or complete):
# its log lines name it, and an accepted step post also refreshes the heartbeat
# stamp, since it proved the claim alive just as a heartbeat would.
# (W3280) $7, optional, is `nonotice`: a 409 then stops the pair as usual but
# leaves no stop notice, for a before_review post after a completion. A post
# that gets no answer sets STRIDE_ACTIVITY_DOWN, and every post sets
# STRIDE_POST_MS to the time curl took; only a foreground call carries either
# back to this hook run. Its curl limit is STRIDE_POST_MAX_S seconds (2 unless
# stride_step_post lowers it).
stride_heartbeat_send() {
  local _tid="$1" _cid="$2" _body="$3" _url="$4" _tok="$5" _label="${6:-}" _notice="${7:-}"
  local _dir="$PROJECT_DIR/.stride" _resp _bodyf _code _rc _err _who _now _w _max
  _max=${STRIDE_POST_MAX_S:-2}
  case "$_max" in 1 | 2) : ;; *) _max=2 ;; esac
  STRIDE_POST_MS=0
  _who="task=$_tid${_label:+ step=$_label}"
  command -v curl > /dev/null 2>&1 || { stride_heartbeat_log "$_who error=curl_missing"; return 0; }
  _resp=$(umask 077 && mktemp "$_dir/.heartbeat-resp.XXXXXX" 2>/dev/null) || return 0
  # (W3273) The body reaches curl from a 0600 file, never its argv: a step
  # post's body holds agent-written reasons, which argv would show to any
  # local user listing processes for as long as the post runs.
  _bodyf=$(umask 077 && mktemp "$_dir/.heartbeat-body.XXXXXX" 2>/dev/null) || { rm -f "$_resp"; return 0; }
  printf '%s' "$_body" > "$_bodyf" 2>/dev/null || { rm -f "$_resp" "$_bodyf"; return 0; }
  _w=$(printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -sS --globoff $(stride_no_proxy "$_url") --proto '=http,https' \
    --connect-timeout "$_max" --max-time "$_max" -X POST -A "$STRIDE_HEARTBEAT_UA" \
    -H 'Content-Type: application/json' -H @- --data-binary "@$_bodyf" \
    -o "$_resp" -w '%{http_code} %{time_total}' "$_url/api/tasks/$_tid/activity" 2>/dev/null)
  _rc=$?
  rm -f "$_bodyf" 2>/dev/null
  _code=${_w%% *}
  case "$_w" in *' '*) STRIDE_POST_MS=$(stride_seconds_to_ms "${_w#* }") ;; esac
  case "$_code" in
    [0-9][0-9][0-9]) : ;;
    *) _code=000 ;;
  esac
  STRIDE_POST_CODE=$_code
  [ "$_code" = "000" ] && STRIDE_ACTIVITY_DOWN=1
  _err=$(grep -oE '"error"[[:space:]]*:[[:space:]]*"[a-z_]{1,40}"' "$_resp" 2>/dev/null | head -n 1 | sed 's/.*"\([a-z_]*\)"$/\1/')
  case "$_code" in
    2[0-9][0-9])
      rm -f "$_dir/.heartbeat-404" 2>/dev/null
      # The directive is read and ignored while it is null (design section 14.1).
      grep -qE '"directive"[[:space:]]*:[[:space:]]*null' "$_resp" 2>/dev/null \
        || stride_heartbeat_log "$_who http=$_code directive_ignored"
      if [ -n "$_label" ]; then
        _now=$(date +%s 2>/dev/null)
        case "$_now" in
          '' | *[!0-9]*) : ;;
          *) stride_heartbeat_stamp "$_dir/.heartbeat-last" "$_now" || : ;;
        esac
      fi
      ;;
    404)
      # An older server has no activity route: say so once, not every minute.
      if [ ! -f "$_dir/.heartbeat-404" ]; then
        stride_state_write "$_dir/.heartbeat-404" < /dev/null || :
        stride_heartbeat_log "$_who http=404 error=${_err:-not_found} (logged once)"
      fi
      ;;
    409)
      # The claim is gone (released, expired or another holder's): stop for
      # this task:claim pair, so a completed task is not posted every minute.
      # (W3189) The three claim-gone codes also leave a notice the next
      # PostToolUse heartbeat hands to the agent as its stop message.
      [ "$_notice" != "nonotice" ] && stride_heartbeat_stop_code_notifies "$_err" \
        && stride_heartbeat_record_notice "$_tid" "$_cid" "$_err"
      printf '%s:%s\n' "$_tid" "$_cid" | stride_state_write "$_dir/.heartbeat-stopped" || :
      stride_heartbeat_log "$_who http=409 error=${_err:-conflict} stopped"
      ;;
    *)
      stride_heartbeat_log "$_who http=$_code curl_exit=$_rc${_err:+ error=$_err}"
      ;;
  esac
  rm -f "$_resp" 2>/dev/null
  return 0
}

# (W3261) SHA-256 of a string as 64 lowercase hex characters, or empty when no
# tool exists. The string reaches the tool on stdin, never in its argv.
stride_sha256_text() {
  local _out=""
  if command -v shasum > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | shasum -a 256 2>/dev/null) || _out=""
  elif command -v sha256sum > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | sha256sum 2>/dev/null) || _out=""
  elif command -v openssl > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | openssl dgst -sha256 -r 2>/dev/null) || _out=""
  fi
  _out="${_out%%[!0-9a-fA-F]*}"
  [ "${#_out}" -eq 64 ] || return 0
  printf '%s' "$_out" | tr 'A-F' 'a-f'
}

# (W3261) True when a runtime session id is safe to hash: 1 to 64 characters
# of [A-Za-z0-9_.:-], the loop-state charset.
stride_session_id_ok() {
  [ -n "${1:-}" ] || return 1
  [ "${#1}" -le 64 ] || return 1
  case "$1" in
    *[!A-Za-z0-9_.:-]*) return 1 ;;
  esac
  return 0
}

# (W3261) The session key: the SHA-256 hex of the runtime session id, never the
# id itself. GEMINI_SESSION_ID (else CLAUDE_SESSION_ID) wins, as it belongs to this process; else
# the hash the stdin-reading shell-tool path left in .stride/.session-key. This path
# never reads the hook input, so it cannot read .session_id itself.
stride_session_key() {
  local _key="" _file="$PROJECT_DIR/.stride/.session-key"
  if stride_session_id_ok "${GEMINI_SESSION_ID:-${CLAUDE_SESSION_ID:-}}"; then
    _key=$(stride_sha256_text "${GEMINI_SESSION_ID:-${CLAUDE_SESSION_ID:-}}")
  elif [ -f "$_file" ]; then
    { IFS= read -r _key < "$_file"; } 2>/dev/null || :
    _key=${_key%$'\r'}
  fi
  case "$_key" in
    *[!0-9a-f]*) return 0 ;;
  esac
  [ "${#_key}" -eq 64 ] || return 0
  printf '%s' "$_key"
}

# (W3261) The session-signal body: compact JSON in a fixed key order, built by
# hand as stride_heartbeat_body is, so the PowerShell twin sends the same bytes.
stride_session_signal_body() {
  local _key="$1" _agent="$2" _activity="$3" _ver="$4" _body
  _body="{\"session_key\":\"$_key\""
  case "$_agent" in
    '' | *[!A-Za-z0-9\ ._:\(\)/+-]*) : ;;
    *) [ "${#_agent}" -le 255 ] && _body="$_body,\"agent_name\":\"$_agent\"" ;;
  esac
  case "$_activity" in
    after_review | after_goal) _body="$_body,\"activity\":\"$_activity\"" ;;
  esac
  [ -n "$_ver" ] && _body="$_body,\"client\":{\"plugin\":\"stride-gemini\",\"version\":\"$_ver\"}"
  printf '%s}' "$_body"
}

# (W3261) The session signal itself, run in the background. Same curl, the
# same User-Agent and the token on stdin, as stride_heartbeat_send. It never
# writes a stop notice and never stops anything: a session has no claim to lose.
stride_session_signal_send() {
  local _body="$1" _url="$2" _tok="$3"
  local _dir="$PROJECT_DIR/.stride" _resp _code _rc _err
  command -v curl > /dev/null 2>&1 || { stride_heartbeat_log "signal error=curl_missing"; return 0; }
  _resp=$(umask 077 && mktemp "$_dir/.heartbeat-resp.XXXXXX" 2>/dev/null) || return 0
  _code=$(printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -sS --globoff $(stride_no_proxy "$_url") --proto '=http,https' \
    --connect-timeout 2 --max-time 2 -X POST -A "$STRIDE_HEARTBEAT_UA" \
    -H 'Content-Type: application/json' -H @- --data-binary "$_body" \
    -o "$_resp" -w '%{http_code}' "$_url/api/agent_sessions/signal" 2>/dev/null)
  _rc=$?
  case "$_code" in
    [0-9][0-9][0-9]) : ;;
    *) _code=000 ;;
  esac
  _err=$(grep -oE '"error"[[:space:]]*:[[:space:]]*"[a-z_]{1,40}"' "$_resp" 2>/dev/null | head -n 1 | sed 's/.*"\([a-z_]*\)"$/\1/')
  case "$_code" in
    2[0-9][0-9])
      rm -f "$_dir/.session-signal-404" 2>/dev/null
      grep -qE '"directive"[[:space:]]*:[[:space:]]*null' "$_resp" 2>/dev/null \
        || stride_heartbeat_log "signal http=$_code directive_ignored"
      ;;
    404)
      # An older server has no signal route: say so once, not every minute.
      if [ ! -f "$_dir/.session-signal-404" ]; then
        # Through a temp file and a rename, so a planted symlink is replaced,
        # never followed.
        stride_heartbeat_stamp "$_dir/.session-signal-404" 1 || :
        stride_heartbeat_log "signal http=404 error=${_err:-not_found} (logged once)"
      fi
      ;;
    *)
      stride_heartbeat_log "signal http=$_code curl_exit=$_rc${_err:+ error=$_err}"
      ;;
  esac
  rm -f "$_resp" 2>/dev/null
  return 0
}

# (W3261) Writes $2 to the stamp file $1 through a temp file and a rename.
# Fails (1) when it cannot, so the caller sends nothing.
stride_heartbeat_stamp() {
  local _tmp
  stride_dir_make || return 1
  _tmp=$(mktemp "$1.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$2" > "$_tmp" 2>/dev/null || ! stride_state_commit "$_tmp" "$1"; then
    rm -f "$_tmp" 2>/dev/null
    return 1
  fi
  return 0
}

# (W3274) Defined up here, above the early step and heartbeat dispatches, so
# the agent-step path can time a subagent dispatch without parsing the rest.
# (W1455) Portable millisecond clock. GNU date supports %N (nanoseconds);
# BSD/macOS date prints a literal trailing 'N', so probe once and fall back
# to perl Time::HiRes (ships with macOS), then to whole-second granularity
# times 1000. STRIDE_HOOK_TIME_SOURCE forces the source for tests:
# ns|perl|seconds.
STRIDE_TIME_SOURCE_RESOLVED=""
resolve_time_source() {
  if [ -z "$STRIDE_TIME_SOURCE_RESOLVED" ]; then
    case "${STRIDE_HOOK_TIME_SOURCE:-}" in
      ns|perl|seconds) STRIDE_TIME_SOURCE_RESOLVED="${STRIDE_HOOK_TIME_SOURCE}" ;;
      *)
        if [[ "$(date +%s%N 2>/dev/null)" =~ ^[0-9]+$ ]]; then
          STRIDE_TIME_SOURCE_RESOLVED="ns"
        elif command -v perl >/dev/null 2>&1 && \
             [[ "$(perl -MTime::HiRes=time -e 'printf "%d", time()*1000' 2>/dev/null)" =~ ^[0-9]+$ ]]; then
          STRIDE_TIME_SOURCE_RESOLVED="perl"
        else
          STRIDE_TIME_SOURCE_RESOLVED="seconds"
        fi ;;
    esac
  fi
  printf '%s' "$STRIDE_TIME_SOURCE_RESOLVED"
}

# Current wall-clock time in integer milliseconds via the resolved source.
# Callers invoke this through $(now_ms), a subshell — so the cache only
# helps when the PARENT shell warmed it first (run_stride_section does)
# and the subshell inherits the resolved value.
now_ms() {
  resolve_time_source > /dev/null
  case "$STRIDE_TIME_SOURCE_RESOLVED" in
    ns)
      local _ns
      _ns=$(date +%s%N)
      printf '%s' $(( _ns / 1000000 ))
      ;;
    perl)
      perl -MTime::HiRes=time -e 'printf "%d", time()*1000'
      ;;
    *)
      printf '%s' $(( $(date +%s) * 1000 ))
      ;;
  esac
}

# (W3273) The workflow_steps names a skipped step event may carry: the steps the
# server accepts. after_doing and before_review are workflow_steps names too,
# but they are hook steps: the section runner reports them live as hook
# outcomes (W3280), so a skipped event for one would only contradict that.
STRIDE_STEP_EVENT_NAMES='["explorer","planner","implementation","reviewer"]'

# (W3273) The skipped events for completion payload file $1, as compact JSON
# objects joined by commas, or nothing: one per workflow_steps entry with
# dispatched false whose name is an accepted step, in payload order, at most
# 19 (with complete started a request holds at most 20). Keys in a fixed order:
# step, state, reason_code (only one of the six codes), reason (only a string,
# cut by word_cut at 200 code points, as the server counts; jq slices a string by
# code point whatever the locale; left out when no whole word fits). jq's escaping is the canon the PowerShell twin
# writes by hand. A payload that is not valid UTF-8 is outside the canon: jq
# replaces its bad bytes with U+FFFD, which the twin need not match.
stride_step_skipped_events() {
  [ -n "${1:-}" ] && [ -f "$1" ] || return 0
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r --argjson names "$STRIDE_STEP_EVENT_NAMES" --argjson codes "$STRIDE_STEP_REASON_CODES" "$STRIDE_JQ_WORD_CUT"'
    if type == "object" and (.workflow_steps | type) == "array" then
      [ .workflow_steps[]
        | select(type == "object" and .dispatched == false and (.name | type) == "string")
        | select(.name as $n | ($names | index([$n])) != null)
        | {step: .name, state: "skipped"}
          + (if (.reason_code | type) == "string" and ((.reason_code as $c | $codes | index([$c])) != null)
             then {reason_code: .reason_code} else {} end)
          + (if (.reason | type) == "string"
             then (.reason | word_cut) as $r | (if $r == "" and .reason != "" then {} else {reason: $r} end)
             else {} end)
      ] | .[0:19] | map(tojson) | join(",")
    else empty end' "$1" 2>/dev/null
  return 0
}

# (W3273) Creates the sent marker for step $3 of task $1, claim $2, and fails
# when it already exists, so of two tool calls racing the same step only one
# sends it. noclobber opens with O_EXCL, so a planted symlink fails the create
# rather than being followed. The marker is made after every gate and before
# the post: a failed post is not retried, as reporting is best effort.
stride_step_mark() {
  local _dir="$PROJECT_DIR/.stride"
  stride_dir_make || return 1
  [ ! -L "$_dir/.step-sent.$1.$2.$3" ] && ( set -C; : > "$_dir/.step-sent.$1.$2.$3" ) 2>/dev/null
}

# (W3273) Posts one step event request: step $2 (claim or complete) for task $1,
# with events $3 (a list without brackets), in the background when $4 is bg and
# in the foreground otherwise, bounded by the same 2-second curl limit as the
# heartbeat. $5, optional, is the claim id the caller expects. Every gate the
# heartbeat has applies, and the task and claim ids come from the env cache: a
# task id that does not match it, a pair that a 409 stopped or a completion
# recorded, a missing auth file or an opt-out sends nothing. Never fails.
# (W3274) $6, optional, names the sent marker, the step by default; `-` makes
# none, for a dispatch that has no tool_use_id to tell it apart.
# (W3280) $7, optional, is `review`: a before_review outcome after a
# needs_review completion, which passes the completed-claim gate and whose 409
# leaves no stop notice (stride_step_gate).
stride_step_post() {
  local _want="$1" _step="$2" _events="$3" _mode="$4" _want_cid="${5:-}" _mark="${6:-$2}" _review="${7:-}"
  local _tid _cid _url _tok _body _notice=""
  stride_step_gate "$_want" "$_want_cid" "$_review" || return 0
  _tid=$STRIDE_GATE_TID
  _cid=$STRIDE_GATE_CID
  _url=$(stride_heartbeat_auth_url)
  _tok=$(stride_heartbeat_auth_token)
  [ -n "$_url" ] && [ -n "$_tok" ] || return 0
  [ -n "$_review" ] && _notice=nonotice
  if [ "$_mark" != "-" ]; then
    stride_step_mark "$_tid" "$_cid" "$_mark" || return 0
  fi
  # A step post names no agent (the heartbeat already does): it carries the
  # claim id, the events and the plugin version only.
  _body=$(stride_heartbeat_body "$_cid" "" "$(stride_plugin_version)" "$_events")
  if [ "$_mode" = "bg" ]; then
    # Every fd redirected, as for the heartbeat: a child holding the caller's
    # stdout would make the caller wait for the post after all.
    ( stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" "$_step" "$_notice" ) < /dev/null > /dev/null 2>&1 &
  else
    # (W3280) The foreground posts of one hook run share one 2-second budget:
    # each may take the whole seconds left of it (at most 2), and once less
    # than one second is left the run posts no more steps. So a slow server
    # that still answers delays the hook by 2 seconds at most, as a server
    # that never answers does.
    STRIDE_POST_MAX_S=$(( (2000 - STRIDE_ACTIVITY_SPENT_MS) / 1000 ))
    [ "$STRIDE_POST_MAX_S" -gt 2 ] && STRIDE_POST_MAX_S=2
    stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" "$_step" "$_notice" < /dev/null > /dev/null 2>&1
    STRIDE_POST_MAX_S=2
    STRIDE_ACTIVITY_SPENT_MS=$(( STRIDE_ACTIVITY_SPENT_MS + STRIDE_POST_MS ))
    [ $(( 2000 - STRIDE_ACTIVITY_SPENT_MS )) -lt 1000 ] && STRIDE_ACTIVITY_DOWN=1
  fi
  return 0
}

# (W3280) The gates every step post passes, in stride_step_post's order: a
# .stride.md, no env opt-out, no post earlier in this hook run that got no
# answer or used up the 2-second budget, an env cache with numeric task and claim ids that match $1 and $2 when
# given, a pair no 409 stopped and (unless $3 is `review`) no completion
# recorded, no file opt-out, and an auth file with a usable URL and token. On
# success it sets STRIDE_GATE_TID and STRIDE_GATE_CID and returns 0. The token
# is read only to see that one exists.
stride_step_gate() {
  local _want="$1" _want_cid="${2:-}" _review="${3:-}"
  local _dir="$PROJECT_DIR/.stride" _out _rest _tid="" _cid="" _seen _f _files
  STRIDE_GATE_TID=""
  STRIDE_GATE_CID=""
  [ -f "$STRIDE_MD" ] || return 1
  stride_dir_ok || return 1
  stride_live_reporting_env_off && return 1
  [ "${STRIDE_ACTIVITY_DOWN:-0}" = "1" ] && return 1
  [ -f "$ENV_CACHE" ] || return 1
  _out=$(stride_heartbeat_read_cache) || return 1
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid" in '' | *[!0-9]*) return 1 ;; esac
  case "$_cid" in '' | *[!0-9]*) return 1 ;; esac
  [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ] || return 1
  [ -z "$_want" ] || [ "$_want" = "$_tid" ] || return 1
  [ -z "$_want_cid" ] || [ "$_want_cid" = "$_cid" ] || return 1
  _files=".heartbeat-stopped .heartbeat-completed"
  [ -n "$_review" ] && _files=".heartbeat-stopped"
  for _f in $_files; do
    if [ -f "$_dir/$_f" ]; then
      _seen=""
      { IFS= read -r _seen < "$_dir/$_f"; } 2>/dev/null || :
      [ "$_seen" = "$_tid:$_cid" ] && return 1
    fi
  done
  stride_live_reporting_file_off && return 1
  [ -n "$(stride_heartbeat_auth_url)" ] || return 1
  [ -n "$(stride_heartbeat_auth_token)" ] || return 1
  STRIDE_GATE_TID=$_tid
  STRIDE_GATE_CID=$_cid
  return 0
}

# (W3273) After a successful claim: {step: claim, state: finished}, posted in
# the background. $1 is the task id and $2 the claim id this claim's own
# response proved; the env cache must already name the same pair. Sent markers
# left by any other task:claim pair are removed first, so at most two exist.
# (W3274) So are the dispatch stamps of any other pair: a subagent that failed
# never fires PostToolUse, and its stamp would otherwise stay.
stride_step_post_claim() {
  local _dir="$PROJECT_DIR/.stride" _m
  stride_dir_ok || return 0
  case "$1:$2" in *[!0-9:]* | :* | *:) return 0 ;; esac
  # (W3280) And the hook outcome attempt files of any other pair, so a new
  # claim counts its attempts from 1 again. (W3378) And its waiting records.
  for _m in "$_dir"/.step-sent.* "$_dir"/.agent-step.* "$_dir"/.hook-attempt.* "$_dir"/.user-wait* "$_dir"/.turn-wait.*; do
    [ -e "$_m" ] || [ -L "$_m" ] || continue
    case "$_m" in
      "$_dir/.step-sent.$1.$2."* | "$_dir/.agent-step.$1.$2."* | "$_dir/.hook-attempt.$1.$2."*) : ;;
      "$_dir/.user-wait.$1.$2."* | "$_dir/.user-wait-on.$1.$2" | "$_dir/.user-wait-lock.$1.$2" | "$_dir/.user-wait-refused.$1.$2" | "$_dir/.turn-wait.$1.$2."*) : ;;
      *) rm -f "$_m" 2>/dev/null ;;
    esac
  done
  stride_step_post "$1" claim '{"step":"claim","state":"finished"}' bg "$2"
}

# (W3273) Just before a completion goes out, once after_doing has passed:
# {step: complete, state: started} and the skipped events from payload file $2,
# in one request, in the foreground so it reaches the server while the claim is
# still held (a no-review task is Done once the call succeeds, and a post after
# it would be answered 409 claim_released). $1 is the numeric task id in the
# completion URL, or empty when the URL carries none.
stride_step_post_complete() {
  local _events='{"step":"complete","state":"started"}' _skipped
  # A completion URL with no numeric task id (an identifier or a variable)
  # cannot be matched to the cached claim, so it sends nothing.
  case "${1:-}" in '' | *[!0-9]*) return 0 ;; esac
  _skipped=$(stride_step_skipped_events "${2:-}")
  [ -n "$_skipped" ] && _events="$_events,$_skipped"
  stride_step_post "${1:-}" complete "$_events" fg
}

# --- (W3280) Hook outcomes ---------------------------------------------------
# While the claim is held, the after_doing section and (on a needs_review
# completion) the before_review section report what they did, one event per
# request: {step, state: started, attempt} before the first command,
# {state: finished, attempt, duration_ms} when every command passed, and
# {state: failed, attempt, duration_ms[, reason_code: timed_out],
# failed_command} on the command that failed or ran out of budget, posted before
# the hook returns its failure. Every post is in the foreground, and the
# foreground posts of one hook run share one 2-second budget: the first one
# that gets no answer, or that leaves less than a second of it, stops the rest
# for this hook run (STRIDE_ACTIVITY_DOWN). Never stdout, stderr or any output:
# the command line only, cut to at most 200 code points at a word boundary.
# Nothing here can change the hook's exit code, output or result JSON.

# A duration as the server takes it: a whole number from 0 to 2147483647.
stride_hook_outcome_ms() {
  local _v="${1:-0}"
  case "$_v" in '' | *[!0-9]*) _v=0 ;; esac
  _v=${_v#"${_v%%[!0]*}"}
  [ -n "$_v" ] || _v=0
  if [ "${#_v}" -gt 10 ] || [ "$_v" -gt 2147483647 ]; then
    _v=2147483647
  fi
  printf '%s' "$_v"
}

# One outcome event: step $1, state $2 (started, finished or failed), attempt
# $3, and for a finished or failed one the duration $4; a failed one also takes
# $5 (true when the budget ran out) and the command $6. Keys in a fixed order:
# step, state, attempt, duration_ms, reason_code, failed_command. The command
# reaches jq on stdin, never its argv, and jq cuts it and escapes it, the canon
# the PowerShell twin writes by hand. A command over 200 code points keeps its
# first 200 back to the end of the last whole word in them (a word being a
# run with no space, tab, CR or LF), so a token straddling the cut is dropped
# whole rather than sent in part, where the server's redaction could no longer
# recognise it; with no whole word left, failed_command is left out. Without
# jq the command is left out rather than escaped by hand, so a jq-less host
# sends a failed outcome with no failed_command.
stride_hook_outcome_event() {
  local _step="$1" _state="$2" _attempt="$3" _dur="${4:-0}" _timed="${5:-}" _cmd="${6-}" _ev _fc=""
  _ev="{\"step\":\"$_step\",\"state\":\"$_state\",\"attempt\":$_attempt"
  if [ "$_state" != "started" ]; then
    _ev="$_ev,\"duration_ms\":$(stride_hook_outcome_ms "$_dur")"
  fi
  if [ "$_state" = "failed" ]; then
    [ "$_timed" = "true" ] && _ev="$_ev,\"reason_code\":\"timed_out\""
    if [ -n "$_cmd" ] && { [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1; }; then
      _fc=$(printf '%s' "$_cmd" | jq -Rsc "$STRIDE_JQ_WORD_CUT word_cut" 2>/dev/null) || _fc=""
    fi
    [ "$_fc" = '""' ] && _fc=""
    [ -n "$_fc" ] && _ev="$_ev,\"failed_command\":$_fc"
  fi
  printf '%s}' "$_ev"
}

# The next attempt number for hook $3 of task $1, claim $2: the first n from 1
# whose .stride/.hook-attempt.<task>.<claim>.<hook>.<n> this call creates.
# A name that already exists in any form (a file, a link, even a dangling one,
# a FIFO) is skipped without being opened, and noclobber refuses to write over
# a regular file another run created between that check and the create, so two
# runs racing get different numbers. A name that cannot be created and does not
# exist means .stride/ is unusable: no number, so nothing is posted.
stride_hook_attempt_next() {
  local _dir="$PROJECT_DIR/.stride" _n=1 _f
  stride_dir_make || return 1
  while [ "$_n" -le 999 ]; do
    _f="$_dir/.hook-attempt.$1.$2.$3.$_n"
    if [ -e "$_f" ] || [ -L "$_f" ]; then
      _n=$((_n + 1))
      continue
    fi
    if ( set -C; : > "$_f" ) 2>/dev/null; then
      printf '%s' "$_n"
      return 0
    fi
    [ -e "$_f" ] || [ -L "$_f" ] || return 1
    _n=$((_n + 1))
  done
  return 1
}

# Before section $1's first command: decides whether this run reports, takes
# the attempt number and posts started. after_doing reports on the PreToolUse
# of a completion whose URL names the cached task, as complete started does;
# before_review on the PostToolUse of a completion that left the task held for
# review. Any other hook, route or task posts nothing.
stride_hook_outcome_start() {
  local _section="$1" _want="" _review="" _attempt
  STRIDE_OUTCOME_STEP=""
  STRIDE_OUTCOME_ATTEMPT=""
  STRIDE_OUTCOME_REVIEW=""
  [ "${HOOK_NAME:-}" = "$_section" ] || return 0
  [ "${STRIDE_ROUTE_ENDPOINT:-}" = "complete" ] || return 0
  case "${PHASE:-}:$_section" in
    pre:after_doing) _want="${STRIDE_ROUTE_TASK_ID:-}" ;;
    post:before_review) _want="${STRIDE_REVIEW_HELD_TID:-}"; _review=review ;;
    *) return 0 ;;
  esac
  case "$_want" in '' | *[!0-9]*) return 0 ;; esac
  stride_step_gate "$_want" "" "$_review" || return 0
  _attempt=$(stride_hook_attempt_next "$STRIDE_GATE_TID" "$STRIDE_GATE_CID" "$_section") || return 0
  STRIDE_OUTCOME_STEP=$_section
  STRIDE_OUTCOME_TID=$STRIDE_GATE_TID
  STRIDE_OUTCOME_CID=$STRIDE_GATE_CID
  STRIDE_OUTCOME_ATTEMPT=$_attempt
  STRIDE_OUTCOME_REVIEW=$_review
  stride_step_post "$STRIDE_OUTCOME_TID" "$_section" \
    "$(stride_hook_outcome_event "$_section" started "$_attempt")" fg "$STRIDE_OUTCOME_CID" - "$_review"
}

# After section $1 ended: finished with duration $2, or, given a third
# argument, failed with duration $2, the budget flag $3 and the command $4.
# Only the run stride_hook_outcome_start began reports, once.
stride_hook_outcome_end() {
  local _section="$1" _dur="$2" _state=finished _ev
  [ -n "$STRIDE_OUTCOME_ATTEMPT" ] && [ "$STRIDE_OUTCOME_STEP" = "$_section" ] || return 0
  if [ "$#" -ge 3 ]; then
    _state=failed
    _ev=$(stride_hook_outcome_event "$_section" failed "$STRIDE_OUTCOME_ATTEMPT" "$_dur" "$3" "${4-}")
  else
    _ev=$(stride_hook_outcome_event "$_section" finished "$STRIDE_OUTCOME_ATTEMPT" "$_dur")
  fi
  STRIDE_OUTCOME_STEP=""
  stride_step_post "$STRIDE_OUTCOME_TID" "$_section" "$_ev" fg "$STRIDE_OUTCOME_CID" - "$STRIDE_OUTCOME_REVIEW"
}

# --- (W3274) Explorer, planner and reviewer step events ----------------------
# hooks.json runs `agent-step` before and `agent-step-post` after every Agent
# tool call. While a task is claimed, a dispatch of stride:task-explorer, of the
# generic Plan subagent (the planner, stride-workflow Step 3) or of
# stride:task-reviewer posts {step, state: started} before it runs and
# {state: finished, duration_ms} after it returns. Any other subagent type, or
# a dispatch with no claimed task, posts nothing.
#
# This path and the waiting signal below are the only ones above the Bash path
# that read stdin. The Agent tool input carries the prompt and description,
# which can hold task text and tokens. jq reads stdin itself and prints only tool_input.subagent_type and the
# top-level tool_use_id, each checked against a charset inside jq; nothing else
# ever reaches a shell variable, a file or a request. tool_use_id is only a
# local file key: it is never sent. Without jq the path posts nothing.

# The step a subagent type reports, or failure (1) for any other type: exact,
# case-sensitive matches only.
stride_agent_step_name() {
  case "${1:-}" in
    stride:task-explorer) printf 'explorer' ;;
    Plan) printf 'planner' ;;
    stride:task-reviewer) printf 'reviewer' ;;
    *) return 1 ;;
  esac
}

# One agent step event: step $1, state $2 (started or finished), and $3, the
# duration in ms, only when given. Keys in a fixed order; the PowerShell twin
# writes the same bytes.
stride_agent_step_events() {
  local _ev="{\"step\":\"$1\",\"state\":\"$2\""
  [ -n "${3:-}" ] && _ev="$_ev,\"duration_ms\":$3"
  printf '%s}' "$_ev"
}

# Prints `<subagent_type>/<tool_use_id>` from the hook input on stdin, each
# empty unless it is a string in its charset. Reads stdin with jq only.
stride_agent_step_input() {
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    def ok($re): if type == "string" and test($re) then . else "" end;
    if type == "object" then
      ((if (.tool_input | type) == "object" then .tool_input.subagent_type else null end)
        | ok("^[A-Za-z0-9:_.-]{1,64}$"))
      + "/" + (.tool_use_id | ok("^[A-Za-z0-9_-]{1,64}$"))
    else empty end' 2>/dev/null | head -n 1
  return 0
}

# $1 is pre or post. Every cheap gate runs before stdin is read, so with no
# claimed task the hook input is never parsed and no stamp is written;
# stride_step_post then applies all of its own gates again. Never fails.
stride_agent_step_main() {
  local _mode="$1" _dir="$PROJECT_DIR/.stride" _out _rest _tid _cid _f _seen
  local _in _type _key _step _stamp _taken _start="" _now _dur="" _mark
  [ -f "$STRIDE_MD" ] || return 0
  stride_dir_ok || return 0
  stride_live_reporting_env_off && return 0
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid" in '' | *[!0-9]*) return 0 ;; esac
  case "$_cid" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ] || return 0
  for _f in .heartbeat-stopped .heartbeat-completed; do
    if [ -f "$_dir/$_f" ]; then
      _seen=""
      { IFS= read -r _seen < "$_dir/$_f"; } 2>/dev/null || :
      [ "$_seen" = "$_tid:$_cid" ] && return 0
    fi
  done
  stride_live_reporting_file_off && return 0
  [ -t 0 ] && return 0
  _in=$(stride_agent_step_input)
  case "$_in" in */*) : ;; *) return 0 ;; esac
  _type=${_in%%/*}
  _key=${_in#*/}
  _step=$(stride_agent_step_name "$_type") || return 0
  [ -n "$_key" ] || _key=_
  _stamp="$_dir/.agent-step.$_tid.$_cid.$_step.$_key"
  if [ "$_mode" = "pre" ]; then
    # The start stamp, written before the post: the finished event's duration
    # is measured from it. Without a tool_use_id the last start wins and no
    # sent marker is made, as two such dispatches cannot be told apart.
    _now=$(now_ms)
    case "$_now" in '' | *[!0-9]*) : ;; *) stride_heartbeat_stamp "$_stamp" "$_now" || : ;; esac
    _mark="$_step-s-$_key"
    [ "$_key" = "_" ] && _mark="-"
    stride_step_post "$_tid" "$_step" "$(stride_agent_step_events "$_step" started)" bg "$_cid" "$_mark"
    return 0
  fi
  # Take the stamp with a rename, so of two racing posts only one reads it.
  _taken="$_stamp.taken.$$"
  if [ -f "$_stamp" ] && [ ! -L "$_stamp" ] && [ ! -e "$_taken" ] && [ ! -L "$_taken" ] \
     && mv -f "$_stamp" "$_taken" 2>/dev/null; then
    { IFS= read -r _start < "$_taken"; } 2>/dev/null || _start=""
    rm -f "$_taken" 2>/dev/null
  fi
  _start=${_start%$'\r'}
  case "$_start" in
    '' | *[!0-9]*) _start="" ;;
    *) [ "${#_start}" -le 15 ] || _start="" ;;
  esac
  if [ -n "$_start" ]; then
    _now=$(now_ms)
    case "$_now" in
      '' | *[!0-9]*) : ;;
      *)
        # The server takes 0..2147483647: a clock step back reads 0.
        _dur=$(( _now - 10#$_start ))
        [ "$_dur" -lt 0 ] && _dur=0
        [ "$_dur" -gt 2147483647 ] && _dur=2147483647
        ;;
    esac
  fi
  # No start stamp (a lost PreToolUse): finished with no duration, so the
  # step still shows as done rather than not reached.
  _mark="$_step-f-$_key"
  [ "$_key" = "_" ] && _mark="-"
  stride_step_post "$_tid" "$_step" "$(stride_agent_step_events "$_step" finished "$_dur")" bg "$_cid" "$_mark"
  return 0
}

# $1, optional, is the hook section running now. Only run_stride_section passes
# it, in-process; the `heartbeat` phases pass none, so an inherited HOOK_NAME
# can never name an activity.
stride_heartbeat_main() {
  local _dir="$PROJECT_DIR/.stride" _stamp _sstamp _now _out="" _rest _tid="" _cid="" _agent=""
  local _stopped="" _done="" _url _tok _body _key _activity="" _claimed=false
  [ -f "$STRIDE_MD" ] || return 0
  stride_live_reporting_env_off && return 0
  _stamp="$_dir/.heartbeat-last"
  _sstamp="$_dir/.session-signal-last"
  _now=$(date +%s 2>/dev/null)
  case "$_now" in
    '' | *[!0-9]*) return 0 ;;
  esac
  # Neither post is due: exit before reading anything else.
  stride_heartbeat_due "$_stamp" "$_now" || stride_heartbeat_due "$_sstamp" "$_now" || return 0

  if [ -f "$ENV_CACHE" ]; then
    _out=$(stride_heartbeat_read_cache) || _out=""
    _tid=${_out%%$'\n'*}
    _rest=${_out#*$'\n'}
    _cid=${_rest%%$'\n'*}
    _agent=${_rest#*$'\n'}
    _agent=${_agent%%$'\n'*}
  fi
  # (W3261) The no-claim rule: a claim is held only while the cache names a
  # numeric task:claim pair that no 409 stopped and no successful completion
  # recorded in .stride/.heartbeat-completed.
  case "$_tid:$_cid" in
    *[!0-9:]* | :* | *:) : ;;
    *)
      if [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ]; then
        _claimed=true
        if [ -f "$_dir/.heartbeat-stopped" ]; then
          { IFS= read -r _stopped < "$_dir/.heartbeat-stopped"; } 2>/dev/null || :
          [ "$_stopped" = "$_tid:$_cid" ] && _claimed=false
        fi
        if [ -f "$_dir/.heartbeat-completed" ]; then
          { IFS= read -r _done < "$_dir/.heartbeat-completed"; } 2>/dev/null || :
          [ "$_done" = "$_tid:$_cid" ] && _claimed=false
        fi
      fi
      ;;
  esac

  if [ "$_claimed" = "true" ]; then
    stride_heartbeat_due "$_stamp" "$_now" || return 0
    stride_live_reporting_file_off && return 0
    _url=$(stride_heartbeat_auth_url)
    _tok=$(stride_heartbeat_auth_token)
    [ -n "$_url" ] && [ -n "$_tok" ] || return 0
    # Stamp BEFORE sending, and send nothing when the stamp cannot be written:
    # an unwritable .stride/ must not turn into a post on every tool call.
    stride_heartbeat_stamp "$_stamp" "$_now" || return 0
    _body=$(stride_heartbeat_body "$_cid" "$_agent" "$(stride_plugin_version)")
    # Every fd redirected: a child holding the caller's stdout would make Gemini
    # Code (or a test's $(...)) wait for the post after all.
    ( stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" ) < /dev/null > /dev/null 2>&1 &
    return 0
  fi

  # (W3261) No claim: the session signal, at most once a minute.
  stride_heartbeat_due "$_sstamp" "$_now" || return 0
  stride_live_reporting_file_off && return 0
  _url=$(stride_heartbeat_auth_url)
  _tok=$(stride_heartbeat_auth_token)
  [ -n "$_url" ] && [ -n "$_tok" ] || return 0
  _key=$(stride_session_key)
  [ -n "$_key" ] || return 0
  case "${1:-}" in
    after_review | after_goal) _activity="$1" ;;
  esac
  stride_heartbeat_stamp "$_sstamp" "$_now" || return 0
  _body=$(stride_session_signal_body "$_key" "$_agent" "$_activity" "$(stride_plugin_version)")
  ( stride_session_signal_send "$_body" "$_url" "$_tok" ) < /dev/null > /dev/null 2>&1 &
  return 0
}

# (W3189) hooks.json runs `heartbeat-post` on PostToolUse and `heartbeat` on
# PreToolUse: the phase never reads stdin, so its argument is the only way it
# can know which event fired, and only PostToolUse delivers a stop notice.
if [ "$PHASE" = "heartbeat-post" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_heartbeat_deliver_notice
  stride_heartbeat_main
  exit 0
fi
if [ "$PHASE" = "heartbeat" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_heartbeat_main
  exit 0
fi

# --- (W3333) Gemini overrides for the explorer, planner and reviewer events ---
# The block above is stride's, byte for byte (test 55m holds it). Gemini
# differs in two ways, so these two functions replace stride's after it; bash
# uses the later definition. Neither reads anything but the agent name and the
# tool-use id.
#
# Gemini CLI runs a subagent through its invoke_agent tool, and BeforeTool and
# AfterTool fire around that call (docs/HOOK_RESEARCH.md, measured on CLI
# 0.65.0), so hooks.json runs `agent-step` and `agent-step-post` on that tool.
# A Gemini agent is named by its frontmatter `name`, which in this extension is
# task-explorer and task-reviewer (agents/); the stride:-prefixed names and the
# generic Plan subagent are mapped as well, for parity. Gemini's planner is an
# inline step, so a planner event goes out only if a Plan agent is invoked.
stride_agent_step_name() {
  case "${1:-}" in
    task-explorer | stride:task-explorer) printf 'explorer' ;;
    Plan) printf 'planner' ;;
    task-reviewer | stride:task-reviewer) printf 'reviewer' ;;
    *) return 1 ;;
  esac
}

# The measured hook input names its fields (tool_name, tool_input and the base
# fields) but not the invoke_agent argument that holds the agent's name, and it
# carries no tool-use id. So tool_input.agent_name is read, and
# tool_input.subagent_type when agent_name is not a string; the top-level
# tool_use_id is read too, should a later CLI send one. Without it the key is
# `_`: no sent marker, and the last start stamp wins. jq reads stdin itself and
# prints only those, each checked against its charset inside jq: the prompt,
# the description and tool_response never reach a shell variable, a file or a
# request. Without jq it prints nothing.
stride_agent_step_input() {
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    def ok($re): if type == "string" and test($re) then . else "" end;
    if type == "object" then
      ((if (.tool_input | type) == "object" then
          (if (.tool_input.agent_name | type) == "string" then .tool_input.agent_name
           else .tool_input.subagent_type end)
        else null end)
        | ok("^[A-Za-z0-9:_.-]{1,64}$"))
      + "/" + (.tool_use_id | ok("^[A-Za-z0-9_-]{1,64}$"))
    else empty end' 2>/dev/null | head -n 1
  return 0
}

# (W3333, a port of stride W3274) Silent, exit 0, the post in the background:
# it can never block or fail the dispatch it reports. No redirection on the
# call: bash would keep the caller's stdout open in a saved descriptor, the
# background post would inherit it, and Gemini would wait for the post after
# all. The path writes nothing to stdout or stderr itself.
if [ "$PHASE" = "agent-step" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_step_main pre
  exit 0
fi
if [ "$PHASE" = "agent-step-post" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_step_main post
  exit 0
fi

# --- (W3391) The waiting signal, a port of stride W3378 -----------------------
# hooks.json runs `user-wait Notification` when Gemini CLI is about to ask the
# user something and `user-wait-end <event>` on the events that mean the agent
# went on (docs/HOOK_RESEARCH.md says which, and what they cannot show). While a
# task is claimed the server is told {step: user_wait, state: started, kind}
# when the first prompt opens and {state: finished} when the last is answered.
# `user-wait-stop AfterAgent` runs when a turn ended (W3409): only the user can
# go on then, so a wait of the kind question starts 15 seconds later.
#
# A hook only changes small files under .stride/ and starts a background
# worker. T is the task id and C the claim id:
#   .user-wait.T.C.main      permission or question: a prompt is open. A second
#                            line holds the time it opened, in seconds.
#   .user-wait.T.C.turn      a turn ended: the time, then the stop gate's line
#   .turn-wait.T.C.shell     a shell command was left running, so a turn's end
#                            is no wait; until the session or the claim ends
#   .user-wait-on.T.C        the kind the server was told; no file, no wait
#   .user-wait-lock.T.C      held by one worker for one compare and one post
#   .user-wait-refused.T.C   an older server refused: no more for this claim
# The worker compares the first two under the lock and posts the difference, so
# an end never goes out before its start, prompts opened together send one
# start, and a prompt opened during an end is put right by its own worker.
#
# One record is enough: no hook input names a call or a subagent, so the
# session counts as one agent, and Gemini runs no call of a group before every
# prompt of that group is answered. stride_user_wait_read, _kind, _lock and
# _sync are stride's, byte for byte, and also know the sub-<id> records that
# nothing writes here.
#
# From the input jq takes only names, types and a flag, each compared with fixed
# values, and whether a shell result holds a fixed phrase; never the prompt or
# the agent's answer. Without jq no start is sent. It never prints:
# Gemini reads what a hook prints.

# The first line of $1, or nothing when it is not a plain file.
stride_user_wait_read() {
  local _l=""
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    { IFS= read -r _l < "$1"; } 2>/dev/null || :
  fi
  printf '%s' "${_l%$'\r'}"
}

# How long a turn must have ended before it counts as a wait, in seconds.
# STRIDE_TURN_WAIT_SECS can only shorten it, for tests.
stride_turn_wait_secs() {
  case "${STRIDE_TURN_WAIT_SECS:-}" in
    [1-9] | 1[0-5]) printf '%s' "$STRIDE_TURN_WAIT_SECS" ;;
    *) printf '15' ;;
  esac
}

# True when turn record $1 counts: it is old enough, the gate has refused nothing
# since, and no command was left running (.turn-wait.T.C.shell). The gate deletes
# its line when it permits, so no line is no refusal.
stride_turn_wait_counts() {
  local _l _at _gate _now
  _l=$(stride_user_wait_read "$1")
  case "$_l" in [1-9]*' '*) : ;; *) return 1 ;; esac
  _at=${_l%% *}
  case "$_at" in *[!0-9]*) return 1 ;; esac
  [ "${#_at}" -le 12 ] || return 1
  _now=$(date +%s 2>/dev/null)
  case "$_now" in '' | *[!0-9]*) return 1 ;; esac
  [ "$((_now - _at))" -ge "$(stride_turn_wait_secs)" ] || return 1
  _gate=$(stride_user_wait_read "$PROJECT_DIR/.stride/.stop-gate-blocks")
  [ -z "$_gate" ] || [ "$_gate" = "${_l#* }" ] || return 1
  _l=${1##*/.user-wait.}
  [ ! -e "$PROJECT_DIR/.stride/.turn-wait.${_l%turn}shell" ]
}

# What the open records under prefix $1 add up to: question when any agent asks
# one, else permission, or nothing when no prompt is open. A name with a dot
# after the prefix is a temp file still being written.
stride_user_wait_kind() {
  local _f _a _want=""
  for _f in "$1"*; do
    _a=${_f#"$1"}
    case "$_a" in
      *.*) continue ;;
      turn)
        if stride_turn_wait_counts "$_f"; then _want=question; fi
        continue
        ;;
      main | sub-*) : ;;
      *) continue ;;
    esac
    case "$(stride_user_wait_read "$_f")" in
      question) _want=question ;;
      permission) [ -n "$_want" ] || _want=permission ;;
    esac
  done
  printf '%s' "$_want"
}

# Takes lock file $1 with owner token $2, waiting up to 30 seconds. A holder
# makes one post of at most 2 seconds, so an owner unchanged for 5 is dead.
stride_user_wait_lock() {
  local _seen _prev="" _same=0 _i=0
  while [ "$_i" -lt 150 ]; do
    if [ ! -L "$1" ] && ( set -C; printf '%s\n' "$2" > "$1" ) 2>/dev/null; then return 0; fi
    _seen=$(stride_user_wait_read "$1")
    if [ "$_seen" = "$_prev" ]; then
      _same=$((_same + 1))
    else
      _prev=$_seen
      _same=0
    fi
    if [ "$_same" -ge 25 ]; then
      rm -f "$1" 2>/dev/null || return 1
      _same=0
    fi
    sleep 0.2
    _i=$((_i + 1))
  done
  return 1
}

# The worker, always in the background: task $1, claim $2, after $3 seconds.
stride_user_wait_sync() {
  local _d="$PROJECT_DIR/.stride" _me="$$.$RANDOM" _p _on _lock _refused _want _was _ev
  _p="$_d/.user-wait.$1.$2."
  _on="$_d/.user-wait-on.$1.$2"
  _lock="$_d/.user-wait-lock.$1.$2"
  _refused="$_d/.user-wait-refused.$1.$2"
  [ "$3" = "0" ] || sleep "$3"
  stride_user_wait_lock "$_lock" "$_me" || return 0
  _want=$(stride_user_wait_kind "$_p")
  _was=$(stride_user_wait_read "$_on")
  if [ "$_want" != "$_was" ] && [ ! -e "$_refused" ]; then
    _ev='{"step":"user_wait","state":"finished"}'
    [ -z "$_want" ] || _ev="{\"step\":\"user_wait\",\"state\":\"started\",\"kind\":\"$_want\"}"
    # A start is noted before it goes out: one that got no answer may still
    # have arrived, so its end must be sent too.
    if [ -z "$_want" ] || stride_heartbeat_stamp "$_on" "$_want"; then
      STRIDE_POST_CODE=""
      # In the foreground of this background worker: the lock covers the post.
      stride_step_post "$1" user_wait "$_ev" fg "$2" -
      case "$STRIDE_POST_CODE" in
        404 | 422)
          # A server that does not know the signal. The heartbeats go on.
          stride_heartbeat_stamp "$_refused" 1 || :
          rm -f "$_p"* "$_on" 2>/dev/null
          ;;
        # No answer: an end is tried again at the next ending event.
        '' | 000 | 429 | 5[0-9][0-9]) : ;;
        *) [ -n "$_want" ] || rm -f "$_on" 2>/dev/null ;;
      esac
    fi
  fi
  [ "$(stride_user_wait_read "$_lock")" = "$_me" ] && rm -f "$_lock" 2>/dev/null
  return 0
}

# Prints permission or question from the hook input on stdin, or nothing when it
# is not a prompt. ToolPermission is the one type Gemini CLI has, and it covers
# ask_user too, told apart by details.type.
stride_user_wait_input() {
  command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    if type == "object" and .notification_type == "ToolPermission"
      and (.details | type) == "object"
      and (.details.type | type) == "string" and .details.type != "" then
      (if .details.type == "ask_user" then "question" else "permission" end)
    else empty end' 2>/dev/null | head -n 1
  return 0
}

# True when record $1 was opened less than 2 seconds ago, counted in whole
# seconds, so the guard lasts between 1 and 2 seconds. Gemini runs the
# BeforeTool hooks of one message's tool calls together, so such a hook may
# finish just after the prompt of a call beside it. A record with no readable
# time counts as old.
stride_user_wait_fresh() {
  local _kind="" _at="" _now
  { { IFS= read -r _kind; IFS= read -r _at; } < "$1"; } 2>/dev/null || :
  _now=$(date +%s 2>/dev/null)
  case "$_at:$_now" in *[!0-9:]* | :* | *:) return 1 ;; esac
  [ "${#_at}" -le 12 ] && [ "$_at" -le "$_now" ] && [ $((_now - 10#$_at)) -lt 2 ]
}

# True when stdin says that a shell command runs on in the background: the agent
# asked for that, the user pressed Ctrl+B, or the shell named the processes it
# left behind. jq compares Gemini's own fixed words at the start of a line; no
# part of the command or of its output leaves it.
stride_user_wait_left_running() {
  [ ! -t 0 ] && command -v jq > /dev/null 2>&1 || return 1
  jq -e '
    def said: type == "string" and test("(^|\\n)(Command is running in background\\. PID|Command moved to background \\(PID|Background PIDs): ");
    type == "object" and .tool_name == "run_shell_command"
    and ((.tool_input | type == "object" and .is_background == true)
      or (.tool_response | type == "object" and (((.llmContent | said) or (.returnDisplay | said)))))' > /dev/null 2>&1
}

# True when stdin is the input of an AfterAgent hook. Only the event's name is
# read, never the prompt or the agent's answer beside it.
stride_user_wait_turn_ended() {
  [ ! -t 0 ] && command -v jq > /dev/null 2>&1 || return 1
  jq -e 'type == "object" and .hook_event_name == "AfterAgent"' > /dev/null 2>&1
}

# $1 is start, end or stop, $2 the event. Never fails.
stride_user_wait_main() {
  local _d="$PROJECT_DIR/.stride" _ev="${2:-}" _f _any="" _t _c _p _on _mine _kind _gone="" _after=0 _gate="" _at=""
  case "$1:$_ev" in
    start:Notification) : ;;
    end:BeforeTool | end:AfterTool | end:BeforeAgent | end:SessionEnd | stop:AfterAgent) : ;;
    *) return 0 ;;
  esac
  stride_dir_ok || return 0
  if [ "$1" = "stop" ]; then
    # First of all: the gate runs beside this hook and may refuse at any moment.
    _gate=$(stride_user_wait_read "$_d/.stop-gate-blocks")
    _at=$(date +%s 2>/dev/null)
  elif [ "$1" = "end" ] && [ "$_ev" != "AfterTool" ]; then
    # Nothing open, the usual case: leave before the cache is read.
    for _f in "$_d"/.user-wait.* "$_d"/.user-wait-on.* "$_d"/.turn-wait.*; do
      if [ -e "$_f" ]; then _any=1; break; fi
    done
    [ -n "$_any" ] || return 0
  fi
  if ! stride_step_gate ""; then
    # The claim ended or reporting is off: forget the wait, send nothing.
    [ "$1" != "start" ] && rm -f "$_d"/.user-wait.* "$_d"/.user-wait-on.* "$_d"/.turn-wait.* 2>/dev/null
    return 0
  fi
  _t=$STRIDE_GATE_TID
  _c=$STRIDE_GATE_CID
  _p="$_d/.user-wait.$_t.$_c."
  _on="$_d/.user-wait-on.$_t.$_c"
  _mine="${_p}main"
  if [ "$1" = "start" ]; then
    [ -e "$_d/.user-wait-refused.$_t.$_c" ] && return 0
    [ -t 0 ] && return 0
    _kind=$(stride_user_wait_input)
    [ -n "$_kind" ] || return 0
    stride_heartbeat_stamp "$_mine" "$_kind"$'\n'"$(date +%s 2>/dev/null)" || return 0
    # A second later, so a prompt answered at once is not shown.
    ( stride_user_wait_sync "$_t" "$_c" 1 ) < /dev/null > /dev/null 2>&1 &
    return 0
  fi
  # A command left running keeps the wait after a turn back. Nothing says when it
  # ends, so it does until the session or the claim ends.
  case "$_ev" in
    AfterTool) if stride_user_wait_left_running; then stride_heartbeat_stamp "$_d/.turn-wait.$_t.$_c.shell" 1; fi ;;
    # /clear ends the session too, and leaves such a command running.
    SessionEnd) [ ! -t 0 ] && jq -e '.reason == "clear"' > /dev/null 2>&1 || rm -f "$_d/.turn-wait.$_t.$_c."* 2>/dev/null ;;
  esac
  # Whatever comes after the end of a turn is the agent going on.
  if [ "$1" = "end" ] && [ -e "${_p}turn" ]; then rm -f "${_p}turn" 2>/dev/null && _gone=1; fi
  case "$_ev" in
    BeforeTool) if [ -z "$_gone" ] && [ -e "$_mine" ] && stride_user_wait_fresh "$_mine"; then return 0; fi ;;
    # The `post` phase of the same call runs beside this hook. When the call was
    # the completion, let it record that first: the worker's gate then sends
    # nothing, where a post would be refused and stop a finished task's agent.
    AfterTool) _after=1 ;;
  esac
  [ -e "$_mine" ] && rm -f "$_mine" 2>/dev/null && _gone=1
  # The turn is over and the task is not: only the user can go on. One that
  # counts already is the same wait and keeps its start.
  if [ "$1" = "stop" ] && [ ! -e "$_d/.user-wait-refused.$_t.$_c" ] && stride_user_wait_turn_ended \
     && ! stride_turn_wait_counts "${_p}turn" && stride_heartbeat_stamp "${_p}turn" "$_at $_gate"; then
    # The hook is long gone when this one wakes.
    ( trap '' HUP; sleep "$(stride_turn_wait_secs)"; stride_dir_ok && stride_user_wait_sync "$_t" "$_c" 0 ) < /dev/null > /dev/null 2>&1 &
  fi
  # The record went away, or an earlier end got no answer.
  if [ -n "$_gone" ] || { [ -e "$_on" ] && [ -z "$(stride_user_wait_kind "$_p")" ]; }; then
    ( stride_user_wait_sync "$_t" "$_c" "$_after" ) < /dev/null > /dev/null 2>&1 &
  fi
  return 0
}

# In a subshell with no output, so nothing that goes wrong inside can print or
# change the exit status, and no saved descriptor keeps Gemini waiting for the
# worker.
if [ "$PHASE" = "user-wait" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  ( stride_user_wait_main start "${2:-}" ) > /dev/null 2>&1
  exit 0
fi
if [ "$PHASE" = "user-wait-end" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  ( stride_user_wait_main end "${2:-}" ) > /dev/null 2>&1
  exit 0
fi
if [ "$PHASE" = "user-wait-stop" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  ( stride_user_wait_main stop "${2:-}" ) > /dev/null 2>&1
  exit 0
fi

# --- Per-file diff capture (G148/W719 contract, Option D semantic) ---
# Emits a JSON array of `{path, diff}` entries to stdout, one per file that
# differs between $1 (base ref) and the agent's WORKING TREE at the time the
# function runs. The snapshot captures committed-since-base, staged-but-
# uncommitted, modified-but-unstaged, AND untracked-but-not-gitignored changes
# in a single pass — so reviewers see the agent's full working state at
# completion time, regardless of whether the agent committed before calling
# /complete. Truncates diffs over 500 lines with the contract marker; emits
# the binary placeholder for files git reports as binary in --numstat (tracked)
# or that contain a NUL byte (untracked). Falls back to HEAD~1 when the
# provided base is empty or unresolvable. Returns an empty array (and exit 0)
# for any degraded path (jq missing, git missing, not in a repo, no commits to
# diff) so callers can treat this strictly as "best-effort capture".
capture_changed_files() {
  local base="${1:-}"
  local max_lines=500
  local trunc_marker="[diff truncated at 500 lines]"
  local bin_placeholder="[binary file — no diff captured]"
  # (D603) git reads the path of a per-file diff as a pattern: "*.md" would
  # match the credentials file, and a file replaced by a folder would match
  # everything in it. So each path is passed as literal text, and the
  # credentials file is excluded from every one of those diffs as well. A
  # submodule shows as its commit only (--submodule=short): a user's
  # diff.submodule=diff would write out the files inside it.
  local no_auth=':(exclude,top,icase,glob)**/.stride_auth.md'

  if ! command -v jq > /dev/null 2>&1 || ! command -v git > /dev/null 2>&1; then
    printf '[]\n'
    return 0
  fi

  # (D603) The base can come from the env cache, and git takes one that starts
  # with a dash as an option: --output=<file> writes to that file.
  case "$base" in -*) base="" ;; esac

  if [ -z "$base" ] || ! git rev-parse --verify "$base" > /dev/null 2>&1; then
    if git rev-parse --verify "HEAD~1" > /dev/null 2>&1; then
      base="HEAD~1"
    else
      printf '[]\n'
      return 0
    fi
  fi

  # Tracked files that differ between base and the working tree (committed,
  # staged, and unstaged changes all surface in a single `git diff <base>`).
  local tracked_files
  tracked_files=$(git diff --name-only "$base" 2>/dev/null || printf '')

  # Untracked files not covered by .gitignore.
  local untracked_files
  untracked_files=$(git ls-files --others --exclude-standard 2>/dev/null || printf '')

  # Combine; dedupe by path. Untracked entries should not overlap tracked
  # (git would report a path as one OR the other, not both), but the awk
  # `!seen` guard makes a single-entry-per-path invariant explicit.
  #
  # Exclude the hook's OWN bookkeeping artifacts (D67): the upload-state file
  # and the on-disk snapshot live at the project/repo root and otherwise pass
  # both nets — .stride-diff-upload-state as an untracked entry, and either of
  # them as a tracked diff once a project's after_doing auto-commit has staged
  # them. git's name-only/ls-files output is repo-root-relative, so the exact
  # whole-line match anchors to the ROOT artifacts only; a same-named file in a
  # subdirectory (e.g. sub/.stride-changed-files.json) has a path prefix and is
  # still captured.
  # (W1457) Also hard-exclude by name: .stride.md (the hook script config,
  # routinely dirty in working repos), and the claim-time dirty-baseline and
  # .stride-env-cache state files (hook artifacts like the two above).
  # (D603) The credentials file at ANY depth, in any letter case: a monorepo can
  # hold one per folder, and macOS and Windows open it whatever its case. git
  # quotes a path with special characters, so a closing quote may follow it.
  local all_files
  all_files=$(printf '%s\n%s\n' "$tracked_files" "$untracked_files" \
    | awk 'NF && tolower($0) !~ /(^"?|\/)\.stride_auth\.md"?$/ && $0 != ".stride-env-cache" && $0 != ".stride-diff-upload-state" && $0 != ".stride-changed-files.json" && $0 != ".stride-dirty-baseline" && $0 != ".stride.md" && !seen[$0]++')

  if [ -z "$all_files" ]; then
    printf '[]\n'
    return 0
  fi

  # numstat for tracked changes — used to detect binaries among tracked files
  # via the `- - <path>` marker. Untracked files are not in numstat; their
  # binary detection runs separately on file contents.
  local numstat
  numstat=$(git diff --numstat "$base" 2>/dev/null || printf '')

  local jsonl_file
  jsonl_file=$(mktemp)

  # (W1457) Claim-time dirty baseline: paths that were already modified or
  # untracked when the task was claimed are excluded from the snapshot
  # UNLESS the file changed again after claim (blob hash differs). When in
  # doubt — unhashable, deleted-after-claim, hash mismatch — include: one
  # extra diff beats silently losing task work. A missing/empty baseline
  # (older claim, non-git dir) falls back to the unfiltered behavior.
  local _baseline_file="${PROJECT_DIR:-.}/.stride-dirty-baseline"

  # (D142) Paths that differ between base and HEAD are COMMITTED task work —
  # the task's auto-commit contains them, so the baseline filter below must
  # never drop them. D137 silently lost 4 tracked edits and an untracked
  # migration exactly this way: they were dirty at claim time, the auto-commit
  # committed that same content, and the unchanged-since-claim blob hash then
  # excluded them from the snapshot.
  local committed_range
  committed_range=$(git diff --name-only "$base" HEAD 2>/dev/null || printf '')

  # (D603) A .stride_auth.md can be a link, and what is written there then lands
  # in the file it points at. So that file is left out as well.
  local _auth_files _af file
  _auth_files=$(printf '%s\n' .stride_auth.md; git -c core.quotePath=false ls-files --cached --others 2>/dev/null \
    | grep -iE '(^|/)\.stride_auth\.md$')

  while IFS= read -r file; do
    [ -z "$file" ] && continue
    while IFS= read -r _af; do
      [ "$file" -ef "$_af" ] && continue 2
    done <<< "$_auth_files"

    if [ -s "$_baseline_file" ]; then
      local _bl _bl_hash _bl_path _cur_hash _bl_excluded=0
      while IFS= read -r _bl; do
        _bl_hash="${_bl%% *}"
        _bl_path="${_bl#* }"
        if [ "$_bl_path" = "$file" ]; then
          if [ -f "$file" ]; then
            _cur_hash=$(git hash-object -- "$file" 2>/dev/null || echo "unhashable-now")
          else
            _cur_hash="absent"
          fi
          if [ "$_cur_hash" = "$_bl_hash" ] && [ "$_bl_hash" != "unhashable" ]; then
            _bl_excluded=1
          fi
          break
        fi
      done < "$_baseline_file"
      # (D142) Committed-range override: a path the task's commits contain is
      # task work by definition — never baseline-excluded.
      if [ "$_bl_excluded" -eq 1 ] && [ -n "$committed_range" ]; then
        local _cr
        while IFS= read -r _cr; do
          if [ "$_cr" = "$file" ]; then
            _bl_excluded=0
            break
          fi
        done <<< "$committed_range"
      fi
      [ "$_bl_excluded" -eq 1 ] && continue
    fi

    # Determine whether this path is in the untracked list (membership lookup,
    # not just empty check — tracked_files and untracked_files were merged
    # above with dedupe).
    local is_untracked=0
    if [ -n "$untracked_files" ]; then
      local u
      while IFS= read -r u; do
        if [ "$u" = "$file" ]; then
          is_untracked=1
          break
        fi
      done <<< "$untracked_files"
    fi

    local is_binary=0
    local diff_text=""

    if [ "$is_untracked" -eq 1 ]; then
      # Untracked: synthesize a new-file unified patch by diffing the file
      # against /dev/null. `git diff --no-index` exits 1 when files differ —
      # that is the expected path here, so we ignore the exit code and
      # capture whatever stdout it produced. --no-color guards against
      # pager/color being inherited from the user's git config.
      #
      # Binary detection uses git's own determination: when --no-index sees
      # a binary file, it emits "Binary files /dev/null and <path> differ"
      # instead of a unified patch. Sniffing that prefix is more reliable
      # than a NUL-byte grep (bash truncates $'\0' to an empty pattern,
      # which matches every line and falsely flags text files as binary).
      # (D603) For a folder, or a link to one, git reads the file named "null"
      # inside it, which .stride_auth.md can point at. A folder has no text.
      [ -d "$file" ] || diff_text=$(git diff --no-index --no-color -- /dev/null "$file" 2>/dev/null)
      # For new files, --no-index emits a header (`diff --git`,
      # `new file mode`, `index ...`) BEFORE the "Binary files ... differ"
      # sentinel line, so we have to check anywhere in the output rather
      # than just the prefix.
      if printf '%s\n' "$diff_text" | grep -q '^Binary files .* differ$'; then
        is_binary=1
      fi
    elif [ -n "$numstat" ]; then
      local nl added rest deleted path
      while IFS= read -r nl; do
        added="${nl%%	*}"
        rest="${nl#*	}"
        deleted="${rest%%	*}"
        path="${rest#*	}"
        if [ "$added" = "-" ] && [ "$deleted" = "-" ] && [ "$path" = "$file" ]; then
          is_binary=1
          break
        fi
      done <<< "$numstat"
    fi

    if [ "$is_binary" -eq 1 ]; then
      diff_text="$bin_placeholder"
    else
      if [ "$is_untracked" -eq 0 ]; then
        # Tracked: working-tree diff vs base (committed + staged + unstaged
        # changes all in one diff).
        diff_text=$(git diff --submodule=short "$base" -- ":(literal)$file" "$no_auth" 2>/dev/null || printf '')
      fi
      # diff_text for untracked was already captured above.
      local line_count=0
      if [ -n "$diff_text" ]; then
        local _no_nl="${diff_text//$'\n'/}"
        line_count=$(( ${#diff_text} - ${#_no_nl} + 1 ))
      fi
      if [ "$line_count" -gt "$max_lines" ]; then
        local truncated
        truncated=$(printf '%s\n' "$diff_text" | head -n $((max_lines - 1)))
        diff_text="${truncated}
${trunc_marker}"
      fi
    fi

    # The diff goes in on stdin: other local users can read arguments (D603).
    printf '%s' "$diff_text" | jq -Rs --arg path "$file" '{path: $path, diff: .}' >> "$jsonl_file"
  done <<< "$all_files"

  if [ -s "$jsonl_file" ]; then
    jq -s '.' < "$jsonl_file"
  else
    printf '[]\n'
  fi
  rm -f "$jsonl_file"
}


# Helper: PUT the on-disk snapshot ($PROJECT_DIR/.stride-changed-files.json)
# to /api/tasks/<id>/changed_files. We send the transport-encoded envelope
# {"changed_files":{"encoding":"base64","data":"<b64>"}} rather than the raw
# array so an edge request filter does not misread a code diff as an attack
# and drop the upload (D61). The server decodes it back to the same list. The
# base64 MUST be single-line so the value is valid inside the JSON string
# (strip any wrap newlines). When base64 is unavailable we fall back to the
# raw {"changed_files":[...]} shape — a bare top-level array would land at
# params['_json'] and persist as NULL. Prints the HTTP code on stdout ('000'
# on transport failure), warns on stderr for non-2xx, always returns 0.
# Shared by finalize_after_doing and the before_review self-heal (W1094) —
# callers MUST capture stdout or the code would leak into the hook's
# structured-JSON stdout contract.
# (D603) Neither the token nor the diff is ever a curl argument, which any local
# user can read in the process list: the token goes in on stdin and the body
# from a 0600 temporary file, deleted once curl returns.
upload_changed_files_snapshot() {
  local _task_id="$1" _api_base="$2" _token="$3"
  local _snap="$PROJECT_DIR/.stride-changed-files.json" _b64="" _http_code=000
  _bodyf=""
  if command -v base64 > /dev/null 2>&1; then
    _b64=$(base64 < "$_snap" 2>/dev/null | tr -d '\r\n')
  fi

  # Every caller runs this in a command substitution, so the traps cover that
  # subshell alone: the file goes when it ends, an interrupt included. _bodyf is
  # not local, so that the EXIT trap can still read it.
  trap 'rm -f "$_bodyf" 2>/dev/null' EXIT
  trap 'exit 1' HUP INT TERM
  _bodyf=$(umask 077 && mktemp "${TMPDIR:-/tmp}/stride-upload.XXXXXX" 2>/dev/null) || _bodyf=""
  if [ -n "$_bodyf" ]; then
    if {
      if [ -n "$_b64" ]; then
        printf '{"changed_files":{"encoding":"base64","data":"%s"}}' "$_b64"
      else
        printf '{"changed_files":' && cat "$_snap" && printf '}'
      fi
    } > "$_bodyf" 2>/dev/null; then
      _http_code=$(printf 'Authorization: Bearer %s\n' "$_token" | curl -q -s --globoff $(stride_no_proxy "$_api_base") \
        --proto '=http,https' --connect-timeout 5 --max-time 30 -o /dev/null -w '%{http_code}' \
        -X PUT -H 'Content-Type: application/json' -H @- --data-binary "@$_bodyf" \
        "$_api_base/api/tasks/$_task_id/changed_files" 2>/dev/null) || _http_code=000
    fi
    rm -f "$_bodyf" 2>/dev/null || true
  fi

  # Surface a failed upload instead of dropping it silently. The diff is
  # non-fatal to completion, so we warn rather than abort.
  # (W2993) A 2xx means the server holds the diff, so the local copy in the
  # working tree has done its job and is removed. Any other outcome ('000', a
  # non-2xx) keeps it for the before_review retry.
  case "$_http_code" in
    2*) rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true ;;
    *)
      printf 'stride-hook: changed_files upload failed (HTTP %s) for task %s\n' \
        "$_http_code" "$_task_id" >&2
      ;;
  esac
  printf '%s' "$_http_code"
  return 0
}

# Helper: record the outcome of a changed_files PUT attempt (W1094) so the
# before_review self-heal can verify it on a fresh timeout budget. Task id,
# HTTP code, and (D142) the trust-guard-resolved snapshot base ONLY — never the
# URL or bearer token (the file lives untracked in the project root alongside
# the other .stride artifacts). The base lets the self-heal reuse the
# after_doing-time judgment instead of re-resolving against origin refs the
# section's own `git push` may have moved.
record_diff_upload_state() {
  {
    printf 'task_id=%s\n' "$1"
    printf 'http_code=%s\n' "$2"
    if [ -n "${3:-}" ]; then
      printf 'base=%s\n' "$3"
    fi
  } | stride_state_write "$PROJECT_DIR/.stride-diff-upload-state" || true
}

# (W2993) Should this completion send no diff at all? True only when the
# server said the task needs no review: TASK_NEEDS_REVIEW is "false" (or "0",
# in any case) in the env cache the claim response wrote, or in the server's
# hook env for this phase, which overrides the cache. An ABSENT or empty flag
# is NOT false: an older server never sends it, and treating that as "skip"
# would guess, so it uploads and the server's own discard rule decides. The
# flag is read only from that environment, never from task text. Bash 3.2:
# a case list, no ${v,,}.
#
# $1 is the task being completed (the /complete URL's id). The cache holds ONE
# last-write-wins TASK_NEEDS_REVIEW, written beside TASK_ID by the same claim,
# so after a nested claim or a stale one (D127) the flag may be another
# task's. The skip is honoured only when the cache's TASK_ID is that task;
# otherwise this returns "upload", the safe default.
task_skips_diff_upload() {
  local _target="${1:-}" _v="${TASK_NEEDS_REVIEW:-}"
  [ -n "$_v" ] || return 1
  [ -n "$_target" ] && [ "${TASK_ID:-}" = "$_target" ] || return 1
  # Same normalisation as the ps1 twin: case-insensitive, and blanks and
  # single quotes stripped from both ends only (never from the middle).
  while :; do case "$_v" in [[:space:]\']*) _v=${_v#?} ;; *) break ;; esac; done
  while :; do case "$_v" in *[[:space:]\']) _v=${_v%?} ;; *) break ;; esac; done
  _v=$(printf '%s' "$_v" | tr '[:upper:]' '[:lower:]')
  case "$_v" in
    false | 0) return 0 ;;
  esac
  return 1
}

# (D127) Resolve the authoritative task id for the CURRENT completion from the
# /complete or /mark_reviewed URL in the command, independent of the env cache.
# Those URLs always carry /api/tasks/<id>/<action>, so the changed_files upload
# targets the task the agent is actually completing even when a hidden claim
# response left a STALE TASK_ID in the env cache — the confirmed empty-
# changed_files root cause (G321/D126: the diff was PUT to the previous task).
# Returns empty when the command carries no such URL (e.g. the claim path, whose
# URL has no id); callers fall back to the env-cache TASK_ID in that case.
task_id_from_command() {
  local _rest
  case "$1" in
    */api/tasks/*/complete*|*/api/tasks/*/mark_reviewed*)
      _rest="${1#*/api/tasks/}"
      _rest="${_rest%%/*}"
      case "$_rest" in
        "" | *[!0-9]*) printf '' ;;
        *) printf '%s' "$_rest" ;;
      esac
      ;;
    *) printf '' ;;
  esac
}

# Writes the changed-files snapshot to $PROJECT_DIR/.stride-changed-files.json,
# then fire-and-forget PUTs it to the Stride server. Invoked from every
# after_doing exit path (no-commands branch, all-comments branch, and the
# post-command-loop success branch) so the file exists when the subsequent
# /complete curl reads it inline. The function is a no-op when TASK_BASE_REF
# is unset (e.g. the test harness sources the script without claiming a
# task first). The URL and token for the PUT come from .stride_auth.md only
# (stride_heartbeat_auth_url / stride_heartbeat_auth_token), never from the
# agent's command (D603); without both, nothing is sent.
# (D142) Trust guard for the snapshot base ref. TASK_BASE_REF is supposed to
# be the task branch point — the commit HEAD pointed at right after the
# ## before_doing section finished (post-pull). A value inherited from a
# previous task or session can predate commits that arrived via the
# before_doing pull; diffing from it would span ANOTHER clone's completed
# task (the D132/W1678 incident). Rules, in order:
#   1. empty or unresolvable base            → recompute from the branch point
#   2. base is not an ancestor of HEAD       → recompute (e.g. rebased away)
#   3. base is a STRICT ancestor of the task branch point → recompute — the
#      range base..HEAD would include commits pulled from origin. A plain
#      is-ancestor-of-HEAD check cannot catch this: the D132 stale base WAS
#      an ancestor of HEAD.
# "Task branch point" = merge-base of HEAD and the origin default branch.
# Without an origin branch there is no branch point to judge against (and no
# cross-clone pull is possible), so the base passes through unchanged and
# capture_changed_files keeps its own HEAD~1 fallback. Recomputes are
# announced on stderr — never silently. Prints the base to use on stdout.
resolve_snapshot_base() {
  local _base="${1:-}" _bp="" _remote_head="" _c _reason="" _base_sha=""
  if ! command -v git > /dev/null 2>&1 \
    || ! git rev-parse --verify --quiet HEAD > /dev/null 2>&1; then
    printf '%s' "$_base"
    return 0
  fi
  _remote_head=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
  _remote_head="${_remote_head#refs/remotes/}"
  if [ -z "$_remote_head" ]; then
    for _c in origin/main origin/master; do
      if git rev-parse --verify --quiet "$_c" > /dev/null 2>&1; then
        _remote_head="$_c"
        break
      fi
    done
  fi
  [ -n "$_remote_head" ] && _bp=$(git merge-base HEAD "$_remote_head" 2>/dev/null || true)
  if [ -z "$_bp" ]; then
    printf '%s' "$_base"
    return 0
  fi

  if [ -z "$_base" ] || ! _base_sha=$(git rev-parse --verify --quiet "$_base^{commit}" 2>/dev/null); then
    _reason="empty or unresolvable"
  elif ! git merge-base --is-ancestor "$_base_sha" HEAD 2>/dev/null; then
    _reason="not an ancestor of HEAD"
  elif [ "${TASK_BASE_REF_TRUSTED:-}" != "1" ] \
    && [ "$_base_sha" != "$_bp" ] \
    && git merge-base --is-ancestor "$_base_sha" "$_bp" 2>/dev/null; then
    # Rule 3 judges only INHERITED bases (no trust marker): a base the
    # current claim's post-before_doing capture wrote IS the branch point by
    # construction, and origin/main may legitimately have advanced past it
    # when the workflow pushes its own task commits before completing.
    _reason="older than the task branch point, so the diff would span commits pulled from origin"
  fi
  if [ -z "$_reason" ]; then
    printf '%s' "$_base"
    return 0
  fi
  printf 'stride-hook: TASK_BASE_REF %s is not trustworthy (%s); recomputed the snapshot base from the task branch point: %s\n' \
    "${_base:-<empty>}" "$_reason" "$_bp" >&2
  printf '%s' "$_bp"
}

finalize_after_doing() {
  local snapshot _tid
  # (D127) Target the task id from the /complete URL, not the env cache, so a
  # stale TASK_ID from a hidden claim response cannot route the diff to the
  # wrong task. Fall back to the env-cache TASK_ID only if the URL carries no id.
  # (W2993) Resolved first, because the no-review gate below needs it.
  _tid=$(task_id_from_command "${COMMAND:-}")
  [ -n "$_tid" ] || _tid="${TASK_ID:-}"

  # (W2993) A task that needs no review sends no diff: no base resolution, no
  # capture, no snapshot file, no PUT and no upload-state record. A snapshot
  # left by an earlier attempt is removed too, so nothing in the working tree
  # still holds this diff.
  if task_skips_diff_upload "$_tid"; then
    rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
    return 0
  fi

  if [ -n "${TASK_BASE_REF:-}" ]; then
    # (D142) Run the base through the trust guard ONCE per process and memoize
    # the judgment. The refresh call runs AFTER the section's commands — an
    # ## after_doing that pushes the default branch moves origin/main to HEAD,
    # which would make a CORRECT base look like a strict ancestor of the branch
    # point and recompute it to HEAD (empty snapshot overwriting the good early
    # upload). The early pre-command resolution sees the pre-push origin refs,
    # so it is the authoritative judgment for the whole task window; its
    # recompute notice stays on stderr so it reaches the hook output.
    if [ "${SNAP_BASE_RESOLVED_DONE:-false}" != "true" ]; then
      SNAP_BASE_RESOLVED=$( (cd "$PROJECT_DIR" 2>/dev/null && resolve_snapshot_base "${TASK_BASE_REF:-}") || printf '%s' "${TASK_BASE_REF:-}")
      SNAP_BASE_RESOLVED_DONE=true
    fi
    # (D603) From the project folder: after a `cd` in the section, a link named
    # .stride_auth.md at the root would not be seen, nor what it points at.
    snapshot=$( (cd "$PROJECT_DIR" && capture_changed_files "${SNAP_BASE_RESOLVED:-}") 2>/dev/null || printf '[]')
    # (D603) Not written means nothing to send: what a link of that name points at
    # is never read as the diff.
    printf '%s\n' "$snapshot" | stride_state_write "$PROJECT_DIR/.stride-changed-files.json" \
      || rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true

    # No-op silently if any prerequisite is missing — preserves the on-disk
    # snapshot for legacy --argjson cf consumers.
    if [ "${HAS_JQ:-false}" = "true" ] && command -v curl > /dev/null 2>&1 && [ -n "$_tid" ]; then
      local _api_base _token
      _api_base=$(stride_heartbeat_auth_url)
      _token=$(stride_heartbeat_auth_token)
      if [ -n "$_api_base" ] && [ -n "$_token" ]; then
        # Upload via the shared D61 transport-envelope helper.
        local _http_code
        _http_code=$(upload_changed_files_snapshot "$_tid" "$_api_base" "$_token")
        # (W1094) Record the outcome after EVERY PUT attempt so the
        # before_review self-heal can verify it on a fresh timeout budget.
        # A skipped PUT (missing preconditions) deliberately writes nothing:
        # missing state means "no healthy upload on record" and the retry
        # re-checks the same preconditions itself. (D142) The resolved base
        # rides along so the self-heal reuses this task window's judgment.
        record_diff_upload_state "$_tid" "$_http_code" "${SNAP_BASE_RESOLVED:-}"
      fi
    fi
  fi
}

# --- (W1094) Self-heal for the changed_files upload ---
# The after_doing gate can burn the whole hook budget, killing the process
# before or during the snapshot PUT — or the PUT itself returned non-2xx.
# before_review (AfterTool on the same completion curl) runs on a FRESH
# budget, so it verifies the recorded outcome and re-captures + re-PUTs when
# no healthy upload is on record for the current task. Best-effort: never
# returns non-zero, and never touches the snapshot file unless a retry PUT is
# actually possible (preserves the on-disk snapshot for degraded environments
# and legacy consumers).
self_heal_changed_files_upload() {
  [ "${HOOK_NAME:-}" = "before_review" ] || return 0
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  command -v curl > /dev/null 2>&1 || return 0

  # (D127) Prefer the task id from the /complete URL over the env-cache TASK_ID
  # so the self-heal re-PUTs to the CORRECT task even when a hidden claim left a
  # stale TASK_ID behind. Fall back to the env cache only if the URL has no id.
  local _tid
  _tid=$(task_id_from_command "${COMMAND:-}")
  [ -n "$_tid" ] || _tid="${TASK_ID:-}"
  [ -n "$_tid" ] || return 0
  # (W2993) A task that needs no review sends no diff. Checked once the target
  # task is known, so a flag that belongs to another task never suppresses
  # this one's heal. Not optional: the skipped finalize wrote no state file,
  # and a missing state file would otherwise read as a failed upload and send
  # the diff here instead.
  task_skips_diff_upload "$_tid" && return 0

  # Healthy 2xx recorded for THIS task → do not re-upload (snapshot
  # semantics anchor at after_doing time; avoid pointless API load).
  # Missing file, different task id, or non-2xx/empty code → retry.
  local _state_file="$PROJECT_DIR/.stride-diff-upload-state"
  local _state_task="" _state_code="" _state_base=""
  if [ -f "$_state_file" ]; then
    _state_task=$(grep '^task_id=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    _state_code=$(grep '^http_code=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    _state_base=$(grep '^base=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
  fi
  if [ "$_state_task" = "$_tid" ]; then
    case "$_state_code" in
      2*) return 0 ;;
    esac
  fi

  # Resolve credentials BEFORE overwriting the snapshot — when no PUT is
  # possible the stale on-disk snapshot must be left untouched.
  local _api_base _token
  _api_base=$(stride_heartbeat_auth_url)
  _token=$(stride_heartbeat_auth_token)
  if [ -z "$_api_base" ] || [ -z "$_token" ]; then
    return 0
  fi

  # Re-capture against the claim-time base ref. The subshell cd anchors git
  # to the project repo without disturbing the main script's cwd (the
  # before_review section's own `cd "$PROJECT_DIR"` has not run yet).
  # (D142) Prefer the base finalize_after_doing resolved and persisted for THIS
  # task — re-resolving here would re-judge against origin refs the after_doing
  # section's own `git push` may have moved (a correct base would look stale and
  # recompute to HEAD, emptying the snapshot). Only when no persisted judgment
  # exists (process killed before any PUT) run the trust guard fresh — the retry
  # must never resurrect a stale base the primary capture would have refused.
  local _snapshot _http_code _snap_base
  if [ "$_state_task" = "$_tid" ] && [ -n "$_state_base" ]; then
    _snap_base="$_state_base"
  else
    _snap_base=$( (cd "$PROJECT_DIR" 2>/dev/null && resolve_snapshot_base "${TASK_BASE_REF:-}") || printf '%s' "${TASK_BASE_REF:-}")
  fi
  _snapshot=$( (cd "$PROJECT_DIR" && capture_changed_files "$_snap_base") 2>/dev/null || printf '[]')
  # (D603) Not written means nothing to send: what a link of that name points at
  # is never read as the diff.
  printf '%s\n' "$_snapshot" | stride_state_write "$PROJECT_DIR/.stride-changed-files.json" \
    || rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  _http_code=$(upload_changed_files_snapshot "$_tid" "$_api_base" "$_token")
  record_diff_upload_state "$_tid" "$_http_code" "$_snap_base"
  # (W1658) before_review is the LAST retry. If it still did not land, the diff
  # is definitively lost for this task — surface it LOUDLY (distinct from the
  # per-attempt warning in upload_changed_files_snapshot) and mark the state file
  # unresolved so the failure is actionable and never silently swallowed. A later
  # successful PUT overwrites the state file, clearing the mark.
  case "$_http_code" in
    2*) : ;;
    *)
      printf 'stride-hook: CHANGED_FILES UPLOAD UNRESOLVED for task %s (HTTP %s) after the before_review retry — the review will show NO file diffs. Re-run the changed_files PUT to recover.\n' \
        "$_tid" "$_http_code" >&2
      printf 'unresolved=yes\n' | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
      ;;
  esac
  return 0
}

# --- Parse and execute one .stride.md hook section ---
# Takes a single section name (e.g. "before_doing", "after_goal") and:
#   1. Parses the first `## <section>` block from .stride.md (first-wins,
#      single ```bash fence, identical to the four-hook routes).
#   2. Returns 0 immediately when the section is missing OR the fenced body
#      is empty — back-compat no-op. The finalize_after_doing snapshot
#      write only fires when the section IS "after_doing" so calls for
#      "after_goal" don't trigger an unrelated snapshot.
#   3. Otherwise executes each command sequentially; on the first non-zero
#      exit, emits the structured failed-JSON (or the plain-text fallback
#      when $HAS_JQ=false, routed to stderr per Gemini's JSON-only stdout
#      contract) and returns 2.
#   4. On all-success, emits the structured success-JSON (jq-only) and
#      returns 0.
# Placed alongside capture_changed_files / finalize_after_doing so tests
# can source the script and invoke the function in isolation.

# (W1457) Record the set of paths already modified or untracked at claim time,
# each with its current blob hash, so capture_changed_files can exclude changes
# that predate the claim. Persisted on disk (claim and completion can happen in
# different sessions) and cleaned up with the other hook artifacts. Best-effort:
# any failure leaves an absent/empty baseline, which capture treats as "no
# exclusion".
record_dirty_baseline() {
  local _base="$1"
  local _bl_file="$PROJECT_DIR/.stride-dirty-baseline"
  rm -f "$_bl_file" 2>/dev/null || true
  command -v git > /dev/null 2>&1 || return 0
  [ -n "$_base" ] || return 0
  local _paths _p _h
  _paths=$( (cd "$PROJECT_DIR" 2>/dev/null && {
    git diff --name-only "$_base" 2>/dev/null
    git ls-files --others --exclude-standard 2>/dev/null
  } | awk 'NF && !seen[$0]++') || true )
  [ -n "$_paths" ] || return 0
  while IFS= read -r _p; do
    [ -z "$_p" ] && continue
    if [ -f "$PROJECT_DIR/$_p" ]; then
      _h=$( (cd "$PROJECT_DIR" && git hash-object -- "$_p") 2>/dev/null || echo "unhashable")
    else
      _h="absent"
    fi
    printf '%s %s\n' "$_h" "$_p"
  done <<< "$_paths" | stride_state_write "$_bl_file"
  return 0
}

# (D142) Rewrite TASK_BASE_REF — and re-record the dirty baseline — AFTER the
# ## before_doing section has run. The section's `git pull` moves HEAD, so a
# base captured before it anchors the after_doing diff at the PRE-pull commit
# and the snapshot spans another clone's pulled work (the D132/W1678 incident).
# Called from the main flow right after run_stride_section returns for the
# before_doing route, regardless of the section's exit code (the claim already
# succeeded — AfterTool cannot veto it, and a partially-run section still leaves
# HEAD more accurate than the pre-pull value) and with no jq dependency (the
# identity refresh is jq-gated; this must not be). Skips silently when HEAD is
# unresolvable (not a git repo) — the pre-section strip already removed any
# inherited TASK_BASE_REF in that case.
finalize_before_doing() {
  [ "${HOOK_NAME:-}" = "before_doing" ] || return 0
  local _base_ref _preserved
  _base_ref=$( (cd "$PROJECT_DIR" && git rev-parse HEAD) 2>/dev/null || true)
  [ -n "$_base_ref" ] || return 0
  # TASK_BASE_REF_TRUSTED marks a base written by THIS post-before_doing
  # capture: it is the task branch point by construction, so the trust guard's
  # branch-point rule (rule 3) does not second-guess it — a workflow that
  # pushes its own task commits before completing would otherwise make a
  # correct base look like it predates the branch point. Inherited caches
  # (older plugin, previous session) lack the marker and get the full guard.
  _preserved=$(grep -v -e '^TASK_BASE_REF=' -e '^TASK_BASE_REF_TRUSTED=' "$ENV_CACHE" 2>/dev/null || true)
  {
    [ -n "$_preserved" ] && printf '%s\n' "$_preserved"
    echo "TASK_BASE_REF=$(sq_escape "$_base_ref")"
    echo "TASK_BASE_REF_TRUSTED='1'"
  } | stride_state_write "$ENV_CACHE" || true
  export TASK_BASE_REF="$_base_ref"
  export TASK_BASE_REF_TRUSTED="1"
  # (W1457→D142) The dirty baseline moves with the base capture: post-pull
  # paths hashed against the post-pull tree, so the exclusion set and the diff
  # anchor can never disagree.
  record_dirty_baseline "$_base_ref"
  return 0
}

# (W1456) True when the accumulated LOGICAL line ends in a backslash that
# escapes the newline — i.e. the backslash is unescaped and not inside single
# quotes. Mirrors real shell rules: outside quotes and inside double quotes,
# backslash-newline is a continuation; inside single quotes a backslash is a
# literal character; `\\` at end of line is an escaped backslash, not a
# continuation. Callers pass the accumulated logical line so quote state
# carries across joins.
line_continues() {
  # NOTE: _len must be declared in a SEPARATE local statement — the words of a
  # single `local a=$1 b=${#a}` command are expanded before any assignment
  # lands, so ${#_line} would read the (unset) outer variable and abort under
  # `set -u`.
  local _line="$1"
  local _i=0 _len=${#_line} _state="none" _c
  while [ "$_i" -lt "$_len" ]; do
    _c="${_line:_i:1}"
    if [ "$_state" = "single" ]; then
      [ "$_c" = "'" ] && _state="none"
      _i=$((_i + 1))
    elif [ "$_c" = "\\" ]; then
      # Backslash escapes the next char; with no next char it escapes the
      # newline — that IS the continuation marker.
      [ $((_i + 1)) -eq "$_len" ] && return 0
      _i=$((_i + 2))
    elif [ "$_state" = "double" ]; then
      [ "$_c" = '"' ] && _state="none"
      _i=$((_i + 1))
    else
      case "$_c" in
        "'") _state="single" ;;
        '"') _state="double" ;;
      esac
      _i=$((_i + 1))
    fi
  done
  return 1
}

# --- (W3284) Hook outcomes: this port's side ---------------------------------
# The shared block above builds and posts the events. What differs here: Gemini
# has no section budget, the host kills the hook at its 300-second timeout, and
# the .stride.md lines run in this shell by eval. So timed_out is reported
# without killing anything: while a reporting section runs a command, a
# background reporter waits until the hook is GEMINI_OUTCOME_DEADLINE seconds
# old and then posts failed with reason_code timed_out. The command runs on.
GEMINI_OUTCOME_DEADLINE=290
GEMINI_OUTCOME_SECTION=""
GEMINI_OUTCOME_FLAG=""
GEMINI_OUTCOME_START_MS=0
GEMINI_OUTCOME_CMD=""
GEMINI_OUTCOME_WATCH=""

# The deadline in seconds of hook age. STRIDE_HOOK_TIMEOUT_OVERRIDE may only
# shorten it.
gemini_outcome_deadline() {
  local _o="${STRIDE_HOOK_TIMEOUT_OVERRIDE:-}"
  case "$_o" in '' | *[!0-9]*) _o=$GEMINI_OUTCOME_DEADLINE ;; esac
  [ "${#_o}" -le 3 ] && [ "$((10#$_o))" -lt "$GEMINI_OUTCOME_DEADLINE" ] \
    || _o=$GEMINI_OUTCOME_DEADLINE
  printf '%s' "$((10#$_o))"
}

# Posts started for section $1 when it reports, and arms the EXIT trap: an
# `exit` or `set -e` inside a .stride.md line leaves the hook from within eval.
gemini_outcome_begin() {
  GEMINI_OUTCOME_SECTION=$1
  GEMINI_OUTCOME_CMD=""
  resolve_time_source > /dev/null
  stride_hook_outcome_start "$1"
  [ -n "$STRIDE_OUTCOME_ATTEMPT" ] && [ "$STRIDE_OUTCOME_STEP" = "$1" ] || return 0
  GEMINI_OUTCOME_FLAG=$(mktemp) || GEMINI_OUTCOME_FLAG=""
  GEMINI_OUTCOME_START_MS=$(now_ms)
  trap gemini_outcome_exit EXIT
}

# The background reporter: wait for deadline $1, then report command $2 as timed
# out. It leaves when the hook process is gone.
gemini_outcome_deadline_report() {
  while [ "$SECONDS" -lt "$1" ]; do
    kill -0 "$$" 2>/dev/null || return 0
    sleep 1
  done
  kill -0 "$$" 2>/dev/null || return 0
  printf '1' > "$GEMINI_OUTCOME_FLAG"
  stride_hook_outcome_end "$GEMINI_OUTCOME_SECTION" \
    "$(( $(now_ms) - GEMINI_OUTCOME_START_MS ))" true "$2"
}

# Starts the reporter for command $1. Spawned inside a command substitution so
# the user's $! and job table stay untouched and a bare `wait` in .stride.md
# does not wait for it.
gemini_outcome_watch() {
  GEMINI_OUTCOME_CMD=$1
  GEMINI_OUTCOME_WATCH=""
  [ -n "$GEMINI_OUTCOME_FLAG" ] && [ ! -s "$GEMINI_OUTCOME_FLAG" ] || return 0
  local _deadline
  _deadline=$(gemini_outcome_deadline)
  GEMINI_OUTCOME_WATCH=$(
    ( exec < /dev/null > /dev/null 2>&1
      gemini_outcome_deadline_report "$_deadline" "$1" ) &
    printf '%s' "$!"
  )
}

# Stops the reporter. One that already started its post is let finish (curl
# caps it at 2 seconds), so its event cannot arrive after the real outcome.
gemini_outcome_unwatch() {
  [ -n "$GEMINI_OUTCOME_WATCH" ] || return 0
  if [ -s "$GEMINI_OUTCOME_FLAG" ]; then
    while kill -0 "$GEMINI_OUTCOME_WATCH" 2>/dev/null; do sleep 0.1; done
  else
    kill "$GEMINI_OUTCOME_WATCH" 2>/dev/null || :
  fi
  GEMINI_OUTCOME_WATCH=""
}

# Reports the section's end once: failed when $1, the failing command, is given,
# else finished. A failure past the deadline carries timed_out.
gemini_outcome_end() {
  local _dur _timed=""
  [ -n "$STRIDE_OUTCOME_ATTEMPT" ] && [ "$STRIDE_OUTCOME_STEP" = "$GEMINI_OUTCOME_SECTION" ] || return 0
  _dur=$(( $(now_ms) - GEMINI_OUTCOME_START_MS ))
  [ "$_dur" -lt 0 ] && _dur=0
  if [ "$#" -gt 0 ]; then
    [ -s "$GEMINI_OUTCOME_FLAG" ] && _timed=true
    stride_hook_outcome_end "$GEMINI_OUTCOME_SECTION" "$_dur" "$_timed" "$1"
  else
    stride_hook_outcome_end "$GEMINI_OUTCOME_SECTION" "$_dur"
  fi
  [ -z "$GEMINI_OUTCOME_FLAG" ] || rm -f "$GEMINI_OUTCOME_FLAG"
  GEMINI_OUTCOME_FLAG=""
}

# Never calls exit, so the hook keeps the exit code it was leaving with.
gemini_outcome_exit() {
  local _rc=$?
  gemini_outcome_unwatch
  if [ "$_rc" -eq 0 ]; then
    gemini_outcome_end < /dev/null > /dev/null 2>&1 || :
  else
    gemini_outcome_end "$GEMINI_OUTCOME_CMD" < /dev/null > /dev/null 2>&1 || :
  fi
  return "$_rc"
}

run_stride_section() {
  local _section="$1"
  local _commands=""
  local _found=0
  local _capture=0
  local _line _heading

  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      "## "*)
        [ "$_found" -eq 1 ] && break
        _heading="${_line#\#\# }"
        _heading="${_heading%"${_heading##*[![:space:]]}"}"
        [ "$_heading" = "$_section" ] && _found=1
        continue
        ;;
    esac
    if [ "$_found" -eq 1 ]; then
      case "$_line" in
        '```bash'*) _capture=1; continue ;;
        '```'*)     [ "$_capture" -eq 1 ] && break; continue ;;
      esac
      [ "$_capture" -eq 1 ] && _commands="${_commands}${_line}
"
    fi
  done < "$STRIDE_MD"

  if [ -z "$_commands" ]; then
    [ "$_section" = "after_doing" ] && finalize_after_doing
    return 0
  fi

  local _cmd _trimmed
  local _cmd_list _pending
  _cmd_list=()
  _pending=""
  # (W1456) Physical lines are joined into LOGICAL lines first: a line ending
  # in an unquoted, unescaped backslash continues onto the next physical line
  # (the backslash-newline pair is removed, per shell semantics). Trimming and
  # comment/blank skipping apply to logical lines AFTER joining — a `#` on a
  # continuation line is part of the joined command (where the shell treats it
  # as a trailing comment), never a skip. One command per logical line remains
  # the model.
  while IFS= read -r _cmd; do
    _cmd="${_cmd%$'\r'}"
    if [ -n "$_pending" ]; then
      _cmd="${_pending}${_cmd}"
      _pending=""
    else
      # Comments never continue: `#` lexes to end-of-line in shell, so a
      # trailing backslash on a standalone comment line is inert — skip the
      # line here so it cannot swallow the next command. (A `#` on a
      # continuation body line still joins, handled above.)
      case "${_cmd#"${_cmd%%[![:space:]]*}"}" in
        \#*) continue ;;
      esac
    fi
    if line_continues "$_cmd"; then
      _pending="${_cmd%\\}"
      continue
    fi
    _trimmed="${_cmd#"${_cmd%%[![:space:]]*}"}"
    [ -z "$_trimmed" ] && continue
    case "$_trimmed" in \#*) continue ;; esac
    _cmd_list+=("$_trimmed")
  done <<< "$_commands"
  # A trailing backslash on the section's last line: emit the accumulated
  # command with the continuation marker already stripped — never hang or
  # drop it.
  if [ -n "$_pending" ]; then
    _trimmed="${_pending#"${_pending%%[![:space:]]*}"}"
    if [ -n "$_trimmed" ]; then
      case "$_trimmed" in \#*) : ;; *) _cmd_list+=("$_trimmed") ;; esac
    fi
  fi

  if [ ${#_cmd_list[@]} -eq 0 ]; then
    [ "$_section" = "after_doing" ] && finalize_after_doing
    return 0
  fi

  cd "$PROJECT_DIR"

  # Early per-file diff snapshot (W1093) — the after_doing section runs the
  # full quality gate, and the hook timeout can kill this process mid-loop,
  # silently losing the diff upload. Capture and PUT the snapshot BEFORE the
  # first command executes; the post-loop call below is KEPT as a refresh
  # once the gate succeeds. Gated on $_section like the other call sites so
  # the before_review / after_review / after_goal reuse of this function
  # stays inert. finalize_after_doing is idempotent, emits nothing on stdout,
  # and never returns non-zero — a degraded capture still writes a best-effort
  # [] snapshot. Placed after the cd so capture_changed_files diffs the repo.
  [ "$_section" = "after_doing" ] && finalize_after_doing

  # (W3284) While the claim is held, after_doing and before_review report
  # started here and finished or failed below. Never on stdout or stderr.
  gemini_outcome_begin "$_section" < /dev/null > /dev/null 2>&1 || :

  local _completed_file _output_file
  _completed_file=$(mktemp)
  # Parallel to _completed_file: one JSON object per successful command holding
  # its tail-truncated stdout/stderr, slurped into the success JSON's
  # commands_output array (D65). Keeps passing-gate output off fd 2 so the host
  # does not render it under a false hook-error label.
  _output_file=$(mktemp)
  local _start_secs
  _start_secs=$(date +%s)
  # (W1455) Millisecond wall clock for duration_ms reporting; the seconds clock
  # above stays for any whole-second bookkeeping. Warm the time-source cache in
  # THIS shell first — $(now_ms) runs in a subshell, so without this the probe
  # would repeat on every call.
  local _start_ms
  resolve_time_source > /dev/null
  _start_ms=$(now_ms)
  local _cmd_index=0
  local _cmd_total=${#_cmd_list[@]}
  local _cmd_stdout_file _cmd_stderr_file _cmd_exit _cmd_stdout _cmd_stderr
  local _remaining_file _completed_json _remaining_json _output_json _end_secs _duration _i

  for _trimmed in "${_cmd_list[@]}"; do
    # (W3252, port of stride W3189) No tool call happens while a section runs,
    # so a long section would make a working agent look silent. Between
    # commands -- never before the first -- the heartbeat posts when one is
    # due by the 60-second rule. It never reads stdin or prints, and it never
    # changes the section's output or exit code; a 409 here is delivered on
    # the next tool call.
    if [ "$_cmd_index" -gt 0 ]; then
      stride_heartbeat_main "$_section" < /dev/null > /dev/null 2>&1 || :
    fi
    _cmd_stdout_file=$(mktemp)
    _cmd_stderr_file=$(mktemp)

    # Relax `set -u` and `pipefail` for the user's command so that a reference
    # to an unset env var doesn't silently abort the eval before the actual
    # command runs; restore the strict flags immediately afterward.
    gemini_outcome_watch "$_trimmed"
    set +uo pipefail
    eval "$_trimmed" > "$_cmd_stdout_file" 2> "$_cmd_stderr_file"
    _cmd_exit=$?
    set -uo pipefail
    gemini_outcome_unwatch

    if [ "$_cmd_exit" -eq 0 ]; then
      echo "$_trimmed" >> "$_completed_file"
      # Do NOT cat the passing command's output to fd 2: the host renders any
      # hook stderr under a red hook-error label even on exit 0 (D65), so a
      # passing gate would show its own success output as a scary error.
      # Instead capture a tail-truncated copy — same -50 cap as the failure
      # path — into _output_file as a JSON object, folded into the success
      # JSON's commands_output array below so agents keep visibility.
      if [ "$HAS_JQ" = "true" ]; then
        _cmd_stdout=$(tail -50 "$_cmd_stdout_file")
        _cmd_stderr=$(tail -50 "$_cmd_stderr_file")
        jq -n \
          --arg command "$_trimmed" \
          --arg stdout "$_cmd_stdout" \
          --arg stderr "$_cmd_stderr" \
          '{command: $command, stdout: $stdout, stderr: $stderr}' >> "$_output_file"
      fi
    else
      _cmd_stdout=$(tail -50 "$_cmd_stdout_file")
      _cmd_stderr=$(tail -50 "$_cmd_stderr_file")
      rm -f "$_cmd_stdout_file" "$_cmd_stderr_file"

      # (W3284) Report the failure before this hook returns it.
      gemini_outcome_end "$_trimmed" < /dev/null > /dev/null 2>&1 || :

      _remaining_file=$(mktemp)
      if [ $((_cmd_index + 1)) -lt $_cmd_total ]; then
        for ((_i = _cmd_index + 1; _i < _cmd_total; _i++)); do
          echo "${_cmd_list[$_i]}" >> "$_remaining_file"
        done
      fi

      if [ "$HAS_JQ" = "true" ]; then
        _completed_json=$(jq -R . < "$_completed_file" | jq -s . 2>/dev/null || echo "[]")
        _remaining_json=$(jq -R . < "$_remaining_file" | jq -s . 2>/dev/null || echo "[]")

        jq -n \
          --arg hook "$_section" \
          --arg failed "$_trimmed" \
          --argjson index "$_cmd_index" \
          --argjson exit_code "$_cmd_exit" \
          --arg stdout "$_cmd_stdout" \
          --arg stderr "$_cmd_stderr" \
          --argjson completed "$_completed_json" \
          --argjson remaining "$_remaining_json" \
          '{
            hook: $hook,
            status: "failed",
            failed_command: $failed,
            command_index: $index,
            exit_code: $exit_code,
            stdout: $stdout,
            stderr: $stderr,
            commands_completed: $completed,
            commands_remaining: $remaining
          }'
      else
        # Gemini-specific: plain-text fallback goes to stderr, never stdout.
        echo "HOOK=$_section STATUS=failed COMMAND=$_trimmed EXIT=$_cmd_exit" >&2
      fi

      echo "Stride $_section hook failed on command $((_cmd_index + 1))/$_cmd_total: $_trimmed" >&2
      [ -n "$_cmd_stderr" ] && echo "$_cmd_stderr" >&2
      rm -f "$_completed_file" "$_remaining_file" "$_output_file"
      return 2
    fi

    rm -f "$_cmd_stdout_file" "$_cmd_stderr_file"
    _cmd_index=$((_cmd_index + 1))
  done

  _end_secs=$(date +%s)
  _duration=$((_end_secs - _start_secs))
  # (W1455) duration_ms is the hook-execution.md contract field. Guard against
  # clock weirdness — never emit a negative duration.
  local _duration_ms
  _duration_ms=$(( $(now_ms) - _start_ms ))
  [ "$_duration_ms" -lt 0 ] && _duration_ms=0

  gemini_outcome_end < /dev/null > /dev/null 2>&1 || :

  if [ "$HAS_JQ" = "true" ]; then
    _completed_json=$(jq -R . < "$_completed_file" | jq -s . 2>/dev/null || echo "[]")
    _output_json=$(jq -s . < "$_output_file" 2>/dev/null || echo "[]")

    # duration_seconds is DEPRECATED in favor of duration_ms (the
    # hook-execution.md field name) — kept for one release for any consumer
    # still parsing it.
    jq -n \
      --arg hook "$_section" \
      --argjson duration "$_duration" \
      --argjson duration_ms "$_duration_ms" \
      --argjson completed "$_completed_json" \
      --argjson outputs "$_output_json" \
      '{
        hook: $hook,
        status: "success",
        commands_completed: $completed,
        commands_output: $outputs,
        duration_ms: $duration_ms,
        duration_seconds: $duration
      }'
  fi

  rm -f "$_completed_file" "$_output_file"

  # Snapshot capture is gated on the section being after_doing — matches
  # gemini's pre-W783 convention of guarding at every finalize call site.
  # (W1093) This is the REFRESH of the early pre-loop snapshot — keep it: the
  # gate's commands may modify files, and this re-captures the final tree.
  [ "$_section" = "after_doing" ] && finalize_after_doing

  return 0
}

# Detect an `after_goal` entry in the response's `hooks` array. Handles
# Claude/Gemini-style wrapped form (`tool_response.stdout` is a JSON
# string) and raw-API-JSON form. Returns 0 when an entry with
# name == "after_goal" is found, 1 otherwise. Gated on $HAS_JQ —
# environments without jq cannot parse the response and degrade cleanly.
response_has_after_goal() {
  local _hook_input="$1"
  local _response _payload

  [ "$HAS_JQ" = "true" ] || return 1
  [ -n "$_hook_input" ] || return 1

  _response=$(echo "$_hook_input" | jq -r '.tool_response // ""' 2>/dev/null || echo "")
  [ -n "$_response" ] || return 1

  if echo "$_response" | jq -e 'type == "object" and has("stdout")' > /dev/null 2>&1; then
    _payload=$(echo "$_response" | jq -r '.stdout // ""' 2>/dev/null)
  else
    _payload="$_response"
  fi

  [ -n "$_payload" ] || return 1

  echo "$_payload" \
    | jq -e '(.hooks // []) | map(select(.name == "after_goal")) | length > 0' \
        > /dev/null 2>&1
}

# --- Server-supplied hook env forwarding (W1519, mirrors stride W1453) ---
# The Step 6 env matrix (skills/stride-workflow/SKILL.md) declares the
# server's hook env block the single source of truth for the variables the
# executor exports. The helpers below extract the `env` object from the hook
# entry of an intercepted response (singular `.hook` on claim responses,
# `.hooks[]` on /complete and /mark_reviewed), escape each value, export it
# into the running shell (set -a), and append it to the env cache so
# follow-up agent commands (e.g. the after_goal PATCH) can still read the
# values. Keys the server omits export as empty strings.

# Single-quote a value for a file read back by the shell. Embedded single
# quotes become '\'' and nothing inside single quotes is ever interpreted, so an
# apostrophe in a task title cannot leave a quote open that swallows every cache
# line after it. A later phase reads the file as data and never runs it.
sq_escape() {
  # _q is the 4-char sequence '\'' (close quote, escaped quote, reopen quote).
  local _q="'\\''"
  local _v="${1//\'/$_q}"
  printf "'%s'" "$_v"
}

# (D603) The names .stride-env-cache may hold: what the claim writes and what a
# hook env sends. Any other name in it is ignored.
STRIDE_CACHE_KEYS='TASK_ID TASK_IDENTIFIER TASK_TITLE TASK_DESCRIPTION TASK_STATUS TASK_COMPLEXITY TASK_PRIORITY TASK_NEEDS_REVIEW TASK_CLAIM_ID TASK_BASE_REF TASK_BASE_REF_TRUSTED BOARD_ID BOARD_NAME COLUMN_ID COLUMN_NAME AGENT_NAME GOAL_ID GOAL_IDENTIFIER GOAL_TITLE GOAL_DESCRIPTION'

# Prints the cache's records under those names, one line each: KEY=, then the
# value with \\ for a backslash and \n for a line break. A record is one
# complete quoted value, as sq_escape writes it; any other is left out. A file
# that ends inside a quote prints nothing.
# The records come from $1 when it is given, else from the cache.
filter_cache_records() {
  local _src="$ENV_CACHE"
  if [ -n "${1:-}" ]; then _src=/dev/stdin; else [ -f "$ENV_CACHE" ] || return 0; fi
  LC_ALL=C awk -v q="'" -v allow="$STRIDE_CACHE_KEYS" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    # The value of one record as a single line, with each backslash written as
    # two and each line break as \n. A record is one complete quoted value, as
    # sq_escape writes it, with nothing before or after it; else bad is set.
    function decode(v,   i, c, out) {
      bad = 1; out = ""
      if (substr(v, 1, 1) != q) return ""
      for (i = 2; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == q) {
          if (i == length(v)) { bad = 0; return out }
          if (substr(v, i, 4) != q "\\" q q) return ""
          out = out q
          i += 3
        }
        else if (c == "\\") out = out "\\\\"
        else if (c == "\n") out = out "\\n"
        else out = out c
      }
      return ""
    }
    BEGIN {
      inq = 0; esc = 0; keep = 0; n = 0
      na = split(allow, a, " ")
      for (i = 1; i <= na; i++) if (a[i] != "") ok[a[i]] = 1
    }
    {
      # Outside a quoted value, every line decides its own fate: a record start
      # is admitted on its key, and anything else at this level is junk. Inside
      # one, the start line'"'"'s verdict carries, which is what keeps a
      # multi-line value whole.
      if (!inq) {
        keep = 0; rec = $0
        if (index($0, "=") > 1) {
          key = substr($0, 1, index($0, "=") - 1)
          if (key in ok) keep = 1
        }
      }
      else rec = rec "\n" $0
      scan($0)
      if (keep && !inq) {
        val = decode(substr(rec, length(key) + 2))
        if (!bad) { n++; kept[n] = key "=" val }
      }
    }
    END { if (inq) exit 1; for (i = 1; i <= n; i++) print kept[i] }
  ' "$_src" 2>/dev/null <<< "${1:-}" || {
    # Said aloud: a hook that runs with no TASK_ID looks like a server problem.
    printf 'stride-hook: env cache could not be read (unterminated quote, or awk unavailable); continuing without cached values\n' >&2
    return 0
  }
}

# (D603) Exports the cached values as data: nothing in the cache is ever run as
# shell code. printf %b undoes only the two escapes filter_cache_records wrote.
load_env_cache() {
  local _rec _val
  while IFS= read -r _rec; do
    # For an empty text, printf -v in Bash 3.2 stores what it last printed.
    _val=${_rec#*=}
    [ -z "$_val" ] || printf -v _val '%b' "$_val"
    export "${_rec%%=*}=$_val"
  done < <(filter_cache_records "${1:-}")
}

# Peel the API payload out of the Gemini/Claude hook input: .tool_response may
# wrap the API JSON as {"stdout":"<json>"} (Bash tool) or carry it directly
# (other harnesses). Prints the payload JSON, or nothing when unparseable/no jq.
extract_response_payload() {
  local _hook_input="$1"
  local _response _payload

  [ "$HAS_JQ" = "true" ] || return 0
  [ -n "$_hook_input" ] || return 0

  _response=$(echo "$_hook_input" | jq -r '.tool_response // ""' 2>/dev/null || echo "")
  [ -n "$_response" ] || return 0

  if echo "$_response" | jq -e 'type == "object" and has("stdout")' > /dev/null 2>&1; then
    _payload=$(echo "$_response" | jq -r '.stdout // ""' 2>/dev/null)
  else
    _payload="$_response"
  fi

  printf '%s' "$_payload"
}

# --- (D516) The claim reply inside a claim command's mixed output ---
# A port of stride D511. A claim command can print more than the reply: a
# directory listing before the curl, an `echo` after it, a `-w` status code. The
# claim branch reads this call's output as ONE JSON document, so any other text
# used to lose the claim id, the task file and the attachments without a word.
# These helpers find the reply in that output before anything reads it. They
# read only what THIS call printed (or the file the host itself moved that
# output to), never a response an earlier call saved. claim_json_objects and
# classify_claim_output are stride's functions byte for byte.

# One line, fixed text: it never quotes the reply, the token or the URL. Kept
# byte-identical to $script:StrideClaimWarning in stride-hook.ps1. It names both
# ids because this port has no saved response to take TASK_ID from: with no
# reply, the cache still holds the previous task's.
STRIDE_CLAIM_WARNING="Stride: the hook could not save a claim id from this claim command. If the claim succeeded, it gets no heartbeats and no step events, so it can expire during the work, and its .stride/.task-<IDENTIFIER>.json may be missing. To repair it, append two lines to .stride-env-cache, TASK_ID='<data.id>' and TASK_CLAIM_ID='<claim_id>', with both values from this claim's own reply, only if each is a whole number (digits only). Next time, let the claim command print nothing but the reply."

# Prints every top-level JSON object in the text on stdin, raw, one per line,
# and a line `!cut` when an object is broken or never closes. The text is read
# as records separated by `"`, so string contents are skipped whole and only the
# short runs between strings are walked: linear in the size of the output.
#
# The output is untrusted, and a task's own text can hold JSON shaped like a
# claim reply, so an object INSIDE a broken or cut-off one must never be taken
# for a top-level one. In JSON a nested object always follows `:`, `,` or `[`,
# with nothing but JSON punctuation back to the last string, and is always
# followed by `,`, `]` or `}`. An object with either mark is refused, wherever
# the output starts, so a reply that lost its beginning gives nothing. After one
# refusal only an object at the start of a line counts.
#
# A newline between tokens becomes a space, which JSON treats the same; every
# number and string keeps its own bytes. jq judges the result, not this scan.
claim_json_objects() {
  LC_ALL=C awk '
    BEGIN { RS = "\""; FS = "\001" }
    { P[NR] = $0 }
    # Whether the string part k ends in an escaped quote.
    function escaped(k,   n, t) {
      t = P[k]; n = length(t)
      while (n > 0 && substr(t, n, 1) == "\\") n--
      return (length(t) - n) % 2
    }
    # Walks the object whose first key opens after part i. Returns the part it
    # closes in (and the offset in ENDPOS), 0 when it is not JSON, -1 when the
    # text ends first. k, a global, is left at the last part it read.
    function walk(i,   d, j, n, c, t) {
      d = 1; k = i
      while (1) {
        # A string: parts k+1 on, up to the first quote that is not escaped.
        for (k++; k < N; k++) {
          if (index(P[k], "\n")) return 0
          if (!escaped(k)) break
        }
        if (k >= N) return -1
        k++
        t = P[k]
        if (t !~ /^[ \t\r\n]*[]:,}]/) return (k == N && t ~ /^[ \t\r\n]*$/) ? -1 : 0
        n = length(t)
        for (j = 1; j <= n; j++) {
          c = substr(t, j, 1)
          if (c == "{" || c == "[") d++
          else if (c == "}" || c == "]") { if (--d == 0) { ENDPOS = j; return k } }
          else if (c !~ /[-+0-9.eEtrufalsn:, \t\r\n]/) return 0
        }
        if (k >= N) return -1
        if (t !~ /[{,:[][ \t\r\n]*$/) return 0
      }
    }
    function flat(t) { gsub(/[\r\n]/, " ", t); return t }
    END {
      N = NR; i = 1; strict = 0
      while (i < N) {
        if (match(P[i], /[{][ \t\r\n]*$/)) {
          pre = substr(P[i], 1, RSTART - 1); from = RSTART
          line_start = (pre == "") ? (i == 1) : (substr(pre, length(pre), 1) == "\n")
          nested = (pre ~ /(:|,|\[)[ \t\r\n]*$/ && pre ~ /^[][{},:+0-9.eEtrufalsn \t\r\n-]*$/)
          if (nested) { strict = 1; print "!cut" }
          else if (line_start || !strict) {
            r = walk(i)
            if (r > 0 && substr(P[r], ENDPOS + 1) ~ /^[ \t\r\n]*[]},:]/) {
              strict = 1; print "!cut"
              P[r] = substr(P[r], ENDPOS + 1); i = r
              continue
            }
            if (r > 0) {
              printf "%s", flat(substr(P[i], from))
              for (j = i + 1; j < r; j++) printf "\"%s", flat(P[j])
              printf "\"%s\n", flat(substr(P[r], 1, ENDPOS))
              P[r] = substr(P[r], ENDPOS + 1); i = r
              continue
            }
            strict = 1
            print "!cut"
            # A failed walk may read far, so stop once such walks have read
            # the text 20 times over: it holds no reply worth the time.
            spent += k - i
            if (spent > 20 * N) exit
          }
        }
        i++
      }
    }
  ' 2>/dev/null
}

# Reads a claim command's whole output on stdin. The first line of the result
# is one word, and the raw JSON follows for the first three:
#   reply       a claim reply that carries a claim_id
#   reply-old   a claim reply with none (an older server)
#   refused     the server's error body: nothing was claimed
#   unreadable  no reply, a cut-off one, or two that differ
# A leading `clean ` says the output was that one document and nothing else.
classify_claim_output() {
  local _text _kind
  _text=$(cat)
  # An error member that is null, false or empty reports no error. A bare task
  # (`jq .data`) lost its claim id on the way here; an older server never sent
  # one, but does wrap the task in `data`.
  _kind=$(printf '%s' "$_text" | jq -rs '
    def failed: [.error, .errors] | any(. != null and . != false and . != "" and . != [] and . != {});
    if length != 1 then "mixed"
    else .[0]
      | if type != "object" then "unreadable"
        elif ((.data? | objects | .id) // .id) != null and .claim_id != null then "reply"
        elif ((.data? | objects | .id) // null) != null then "reply-old"
        elif .id == null and .claim_id == null and failed then "refused"
        else "unreadable" end
    end' 2>/dev/null) || _kind="mixed"
  if [ "$_kind" != "mixed" ]; then
    printf 'clean %s\n%s' "$_kind" "$_text"
    return 0
  fi
  # Mixed output is judged more strictly than a lone document: only the
  # envelope a claim answers with counts, so a bare task or another endpoint's
  # response printed beside it does not. The same reply printed twice is one
  # reply. An error body after the reply means the reply is not this call's.
  # Refused needs that body to come last: what follows one may be a retry.
  printf '%s' "$_text" | claim_json_objects | jq -Rnr '
    def failed: [.error, .errors] | any(. != null and . != false and . != "" and . != [] and . != {});
    [inputs | . as $raw
      | if $raw == "!cut" then {cut: true}
        else (try fromjson catch {}) | objects
          | if (.data | type) == "object" and (.data.id | type) == "number"
               and ((.claim_id | type) == "number"
                    or ((.hook | type) == "object" and .hook.name == "before_doing"))
            then {raw: $raw, reply: true, key: [.data.id, .claim_id]}
            elif .claim_id == null and failed then {raw: $raw, err: true}
            else {other: true} end
        end] as $all
    | [$all[] | select(.reply)] as $r
    | ([$all[] | select(.reply or .err)] | last // {}) as $last
    | if ($r | length) > 0 and ($r | map(.key) | unique | length) == 1 and ($last.err | not)
      then (if $r[0].key[1] == null then "reply-old" else "reply" end), $r[0].raw
      elif ($r | length) == 0 and ($all | last // {}).err and ([$all[] | select(.cut)] | length) == 0
      then "refused", $last.raw
      else "unreadable" end' 2>/dev/null || printf 'unreadable\n'
}

# Prints the path of the file the host moved this call's large output to, or
# nothing. Only a notice that OPENS the output is believed: the same words
# further down are something the command printed. The words themselves are read
# as loosely as the claim branch's Shape 4 reads them.
claim_persisted_output_file() {
  local _path
  _path=$(printf '%s\n' "$1" | LC_ALL=C awk '
    /^[ \t\r]*$/ || /^[ \t]*<persisted-output>[ \t\r]*$/ { next }
    { i = index($0, "/")
      if (i && tolower(substr($0, 1, i - 1)) ~ /saved to/) {
        $0 = substr($0, i); sub(/"?[ \t\r]*$/, ""); print }
      exit }' 2>/dev/null)
  [ -n "$_path" ] && [ -f "$_path" ] && printf '%s' "$_path"
  return 0
}

# Replaces this call's output in $INPUT with $1, one JSON document or nothing,
# so every later reader sees that alone. Fails without touching $INPUT. Never
# call it in a pipeline: the subshell would keep the new $INPUT to itself.
set_claim_output() {
  local _new
  _new=$({ printf '%s\n' "$INPUT"; printf '%s' "$1" | jq -Rs .; } | jq -cs \
    'if length == 2 then .[1] as $out | .[0] | .tool_response = {stdout: $out} else error("input") end' 2>/dev/null) || return 1
  [ -n "$_new" ] && INPUT="$_new"
}

# Whether a broken object follows the reply $2 in the text $1. That object may
# be this call's own reply, cut off, and $2 an earlier one printed before it.
claim_cut_after() {
  { printf '%s\n' "$2"; printf '%s' "$1" | claim_json_objects | jq -Rr .; } | LC_ALL=C awk '
    NR == 1 { reply = $0; next }
    $0 == reply { seen = 1; next }
    seen && $0 == "!cut" { cut = 1 }
    END { exit !cut }' 2>/dev/null
}

# Sets CLAIM_OUTPUT_KIND to one of classify_claim_output's words and, when the
# reply was surrounded by other text, leaves $INPUT holding the reply alone.
# The identity gate in the claim branch is untouched and still decides whether
# the reply's task is the one being recorded. A reply read out of a saved-output
# file also sets CLAIM_FROM_FILE, because $INPUT then no longer shows the notice
# that makes the gate ask for an identifier the command itself named.
CLAIM_OUTPUT_KIND=""
CLAIM_FROM_FILE=false
normalize_claim_output() {
  local _text _file _found _kind _raw _known _moved=""
  CLAIM_OUTPUT_KIND="unreadable"
  CLAIM_FROM_FILE=false
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  # Gemini documents tool_response as {llmContent, returnDisplay, error?}
  # (docs/HOOK_RESEARCH.md), with no stdout: the command's output is then inside
  # llmContent, among the host's own words.
  _text=$(printf '%s' "$INPUT" | jq -r '.tool_response | objects
    | if has("stdout") then empty else .llmContent | strings end' 2>/dev/null)
  if [ -n "$_text" ]; then _moved=true; else _text=$(extract_response_payload "$INPUT"); fi
  [ -n "$_text" ] || return 0
  _file=$(claim_persisted_output_file "$_text")
  if [ -n "$_file" ]; then
    CLAIM_FROM_FILE=true
    _moved=true
    _text=$(cat "$_file" 2>/dev/null) || return 0
  fi
  _found=$(printf '%s' "$_text" | classify_claim_output)
  _kind=${_found%%$'\n'*}
  _raw=${_found#*$'\n'}
  case "$_kind" in
    reply | "clean reply")
      # A new claim always has a new id. The id the cache already holds means
      # the command printed an earlier claim's reply and none of its own.
      _known=$(stride_heartbeat_read_cache | sed -n 2p)
      if [ -n "$_known" ] && [ "$(printf '%s' "$_raw" | jq -r .claim_id 2>/dev/null)" = "$_known" ]; then
        _kind="unreadable"
      fi ;;
  esac
  case "$_kind" in
    "clean "*)
      CLAIM_OUTPUT_KIND=${_kind#clean }
      # The whole output is one document already; it moves only when it was not
      # where the claim branch looks.
      [ -z "$_moved" ] || set_claim_output "$_raw" || :
      return 0 ;;
  esac
  case "$_kind" in
    reply | reply-old) if claim_cut_after "$_text" "$_raw"; then _kind="unreadable"; _raw=""; fi ;;
    refused) ;;
    *) _kind="unreadable"; _raw="" ;;
  esac
  # Several documents in one output read as one stream further down, which put
  # two task ids in one cache value: with no reply to keep, nothing is kept.
  set_claim_output "$_raw" || _kind="unreadable"
  CLAIM_OUTPUT_KIND="$_kind"
}

# Whether this claim ends without its id in the env cache. An older server's
# reply has none to save and a refused claim has nothing to report on.
claim_id_was_lost() { # $1 = the claim id read from the reply, or empty
  case "$CLAIM_OUTPUT_KIND" in reply-old | refused) return 1 ;; esac
  [ -n "$1" ] && [ "$(stride_heartbeat_read_cache | sed -n 2p)" = "$1" ] && return 1
  return 0
}

# Prints the section's JSON with the warning added at the root, or the warning
# alone when no section printed. Spliced as text so it also works without jq.
add_claim_warning_json() { # $1 = the section's JSON, or empty
  local _head
  _head='{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"'"$STRIDE_CLAIM_WARNING"'"},"systemMessage":"'"$STRIDE_CLAIM_WARNING"'"'
  case "$1" in
    "{"*) printf '%s,%s' "$_head" "${1#\{}" ;;
    *) printf '%s}' "$_head" ;;
  esac
}

# (W2144) Loop-state helpers, ported from the Claude Code original (W2123).
#
# Structurally keep response bodies, task free text and credentials out of the
# file: every string that reaches it must first match a conservative charset.
# A value that fails this is refused rather than sanitised - the file records
# two identifiers, and anything that is not identifier-shaped does not belong
# in it.
loop_state_safe() {
  [ -n "${1:-}" ] || return 1
  [ "${#1}" -le 64 ] || return 1
  # The character set is ENUMERATED, never written as A-Z / a-z ranges. A glob
  # bracket RANGE is collation-ordered rather than codepoint-ordered on bash
  # < 5.0 (macOS ships 3.2) under a UTF-8 locale, so `A-Z` there also swallows
  # accented Latin letters: an identifier of "We\u0301144" passed this gate on
  # POSIX while the PowerShell twin's codepoint-based -cmatch refused it, and
  # the two halves then recorded different things for one input - a split brain
  # in the very gate this file feeds. An explicit enumeration has no collation
  # order to depend on, so both halves agree on every locale.
  case "$1" in
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-]*) return 1 ;;
  esac
  return 0
}

# A payload describes a SUCCESSFUL completion only when it carries the two
# fields the state file is built from, AT THE RIGHT JSON TYPES. Every
# non-success body the API emits (validation errors, 404s, 422s) lacks `.data`
# entirely, so this is the discriminator - a 422 body lands on stdout exactly
# like a success and would otherwise be indistinguishable from one.
#
# `type ==` is load-bearing, not decoration: `jq -r` prints the STRING "true"
# and the BOOLEAN true identically, so a body carrying `"needs_review":"true"`
# would survive a later text comparison. The PowerShell twin asserts the same
# two types via -isnot [string] / -isnot [bool]; keep the pair in lockstep.
loop_state_payload_ok() {
  printf '%s' "${1:-}" | jq -e '
    try (
      (.data.identifier | type == "string" and length > 0)
      and (.data.needs_review | type == "boolean")
    ) catch false
  ' > /dev/null 2>&1
}

# Atomic and never fatal: the temp file is created in the DESTINATION directory
# so the rename is same-fs, a failure at any point leaves no temp behind, and
# the function still returns 0. This is a gate input, not a correctness
# dependency - a completion must never fail because the loop state could not
# be recorded.
write_loop_state() {
  local _json="$1" _tmp
  # `mv` into a DIRECTORY succeeds by relocating the temp inside it, so the
  # failure branch below would never run: the record would land where no reader
  # looks and the temp would survive indefinitely. Refuse any destination that
  # exists and is not a regular file, rather than assuming mv fails when it is
  # unusable.
  if [ -e "$LOOP_STATE_FILE" ] && [ ! -f "$LOOP_STATE_FILE" ]; then
    printf 'stride-hook: loop-state path is not a regular file; not recording\n' >&2
    return 0
  fi
  # This is the first artifact this port writes into a .stride/ SUBDIRECTORY -
  # every other hook state file is a flat .stride-* dotfile at the project root
  # - so the directory may legitimately not exist yet.
  stride_dir_make || {
    printf 'stride-hook: could not create .stride/ for the loop state; continuing\n' >&2
    return 0
  }
  _tmp=$(mktemp "$PROJECT_DIR/.stride/loop-state.XXXXXX" 2>/dev/null) || {
    printf 'stride-hook: could not stage the loop state; continuing\n' >&2
    return 0
  }
  if printf '%s\n' "$_json" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$LOOP_STATE_FILE" || {
      printf 'stride-hook: could not move the loop state into place; continuing\n' >&2
      rm -f "$_tmp" 2>/dev/null
    }
  else
    printf 'stride-hook: could not write the loop state; continuing\n' >&2
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# --- The claimed task file (W2463, the port of stride W2248) ----------------
# A successful claim leaves the task's `data` object in
# .stride/.task-<stem>.json, so the workflow can hand subagents a path instead
# of retyping the task's fields into every dispatch prompt. A retyped copy
# drifts; a file the hook wrote from the response cannot.
#
# Everything in the file is task free text. Readers treat it as data. Nothing
# here evaluates it, and the file NAME is never taken from free text without
# passing the anchored charset test below.

# The file name stem for a task object: its identifier when that is 1-64
# characters of [A-Za-z0-9_-] (a whole-string \A...\z test - `^...$` in jq lets
# a trailing newline through), otherwise its non-negative integer id, otherwise
# nothing at all.
task_file_stem() { # $1 = task object JSON -> stem on stdout, or empty
  printf '%s' "${1:-}" | jq -r '
    if (.identifier | type) == "string"
       and (.identifier | test("\\A[A-Za-z0-9_-]{1,64}\\z")) then .identifier
    elif (.id | type) == "number" and .id >= 0 and (.id | floor) == .id
       then (.id | tostring)
    elif (.id | type) == "string" and (.id | test("\\A[0-9]{1,20}\\z")) then .id
    else empty end' 2>/dev/null
}

# Does the claim response belong to the claim this command asked for?
#
# The command text arrives on STDIN, never as an argument: it carries the
# Authorization header, and argv is visible to every local process (and is
# length-capped). $1 is the task object; $2 is "require" when the command MUST
# name the identifier it asked for.
#
# The requested identifier is read from the claim body in the command. Two
# spellings are recognised, in order: the plain `"identifier":"W1"` of a
# single-quoted -d body, and the backslash-escaped `\"identifier\":\"W1\"` of a
# double-quoted one. The escaped spelling is consulted only when the plain one
# is absent, because inside a plain body an escaped key is just text inside
# some other string value (a before_doing_result output, say) and must not
# count as a second request. Within the spelling in use, EVERY occurrence of
# the key has to carry a clean string value equal to the response's
# identifier; a null, a number or a value that cannot be read cleanly leaves
# the claim unproven rather than letting it slip through.
#
# When the command names no identifier at all (a next-available claim, or a
# body sent with -d @file) the response itself is the proof, and that holds by
# construction in this port: TASK_JSON is only ever parsed from THIS call's own
# tool_response, and there is no response file that outlives a call. The one
# exception is the persisted-output path, whose file path is read out of
# response text; there the caller passes "require".
claim_identity_proven() {
  local _rid _need="${2:-}"
  _rid=$(printf '%s' "${1:-}" | jq -c '.identifier' 2>/dev/null) || return 1
  [ -n "$_rid" ] || return 1
  jq -Rse --argjson rid "$_rid" --arg need "$_need" '
    def tier(key; val):
      ([scan(key)] | length) as $k
      | if $k == 0 then null
        else ([scan(val) | .[0]]) as $v
          | (($v | length) == $k and ($v | all(. == $rid)))
        end;
    tier("\"identifier\"[ \t\r\n]*:";
         "\"identifier\"[ \t\r\n]*:[ \t\r\n]*\"([^\"\\\\]*)\"") as $plain
    | if $plain != null then $plain
      else
        tier("\\\\\"identifier\\\\\"[ \t\r\n]*:";
             "\\\\\"identifier\\\\\"[ \t\r\n]*:[ \t\r\n]*\\\\\"([^\"\\\\]*)\\\\\"") as $esc
        | if $esc != null then $esc
          else ($need != "require")
          end
      end' > /dev/null 2>&1
}

# Write the task object to .stride/.task-<stem>.json. Same mechanics as
# write_loop_state above - staged beside the destination so the rename stays on
# one filesystem, no temp survives any failure, a destination that is not a
# regular file is refused, and nothing here can fail the claim. Writes nothing
# to stdout: Gemini parses that stream as the hook's control document.
write_task_file() {
  local _json _stem _dest _tmp
  # Compact it. The data-wrapped shapes are already `jq -c`, but a bare task
  # object arrives as the response text exactly as the server sent it.
  _json=$(printf '%s' "${1:-}" | jq -c '.' 2>/dev/null)
  [ -n "$_json" ] || return 0
  _stem=$(task_file_stem "$_json")
  if [ -z "$_stem" ]; then
    printf 'stride-hook: the claimed task has no usable identifier or id; not writing the task file\n' >&2
    return 0
  fi
  _dest="$PROJECT_DIR/.stride/.task-$_stem.json"
  if [ -e "$_dest" ] && [ ! -f "$_dest" ]; then
    printf 'stride-hook: task-file path is not a regular file; not writing the task file\n' >&2
    return 0
  fi
  stride_dir_make || {
    printf 'stride-hook: could not create .stride/ for the task file; continuing\n' >&2
    return 0
  }
  _tmp=$(mktemp "$PROJECT_DIR/.stride/task-file.XXXXXX" 2>/dev/null) || {
    printf 'stride-hook: could not stage the task file; continuing\n' >&2
    return 0
  }
  if printf '%s\n' "$_json" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_dest" || {
      printf 'stride-hook: could not move the task file into place; continuing\n' >&2
      rm -f "$_tmp" 2>/dev/null
    }
  else
    printf 'stride-hook: could not write the task file; continuing\n' >&2
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W2524) Task attachments: download each file the proven claim lists into
# .stride/attachments/<STEM>/, then write manifest.json LAST. A port of
# stride's download_task_attachments (W2522), which is the source of record;
# the contract is stride's docs/porting-attachments.md, and every name, cap,
# reason code and manifest field below comes from it. The two halves of this
# port write byte-identical manifests for the same claim.
#
# Runs only from the claim route, only when THIS call's own response proved the
# task identity (claim_identity_proven, the same gate write_task_file sits
# behind), and only after the ## before_doing section has finished, so a slow download can neither shrink
# that section's budget nor change its blocking result. Never fatal: every
# failure is a manifest entry or one stderr line, the hook's exit code and its
# stdout are never touched, and nothing here prints to stdout.
#
# The bearer token reaches curl on STDIN (`-H @-`, fed by the printf builtin),
# so it never appears in an argv that `ps` can read. It is never logged and
# never written to a file. Redirects are NOT followed (no -L): a 3xx is
# recorded as http_<code>, which is how the token is kept off every other host.
ATTACHMENT_FILE_BYTES=26214400
ATTACHMENT_MAX_FILES=20
ATTACHMENT_TOTAL_BYTES=104857600
ATTACHMENT_BUDGET_SECONDS=120

# The plan: one entry per server entry, in server order, with the five
# pre-download checks applied in the contract's order. count_cap and total_cap
# count ACCEPTED entries only. `pending` marks an accepted entry; the download
# loop settles it. $tid is the claimed task's numeric id as a string, or null.
ATTACHMENT_PLAN_JQ='
def att_name:
  (if type == "string" then . else "" end)
  | (split("/") | last // "") | (split("\\") | last // "")
  | explode
  | map(if (. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122)
           or . == 45 or . == 46 or . == 95 then . else 95 end)
  | implode
  | sub("\\A\\.+"; "")
  | if length > 100 then
      (rindex(".")) as $d
      | if $d != null and $d > 0 and (length - $d) <= 16
        then .[0:(100 - (length - $d))] + .[$d:]
        else .[0:100] end
    else . end
  | if . == "" then "attachment" else . end;
def att_id:
  # A number id must render as plain digits: jq 1.7 prints 1e3 as "1E+3" where
  # the PowerShell half would keep the literal, so anything else is refused in
  # both halves rather than kept in one.
  if type == "number" then (tostring | if test("\\A[0-9]{1,64}\\z") then . else null end)
  elif type == "string" and test("\\A[A-Za-z0-9-]{1,64}\\z") then .
  else null end;
(.id | if type == "number" then (tostring | if test("\\A[0-9]{1,20}\\z") then . else null end)
       elif type == "string" and test("\\A[0-9]{1,20}\\z") then . else null end) as $tid
| (.attachments | if type == "array" then . else [] end) as $list
| reduce range(0; $list | length) as $i ({n: 0, total: 0, seen: {}, names: {}, out: []};
    ($list[$i] | if type == "object" then . else {} end) as $o
    | ($o.id | att_id) as $sid
    | (if $sid == null then null else ($sid + "-" + ($o.filename | att_name)) end) as $local
    | ($o.download_url
       | if $tid != null and type == "string"
            and test("\\A/api/tasks/" + $tid + "/attachments/[0-9]{1,20}\\z")
         then . else null end) as $path
    # A byte_size must be written as plain digits. jq 1.7 keeps the literal
    # of a number, so 64.0 or 64.00000000000000001 (which a double rounds to 64)
    # is refused here exactly as the PowerShell half refuses it (W2524).
    | ($o.byte_size
       | if type == "number" and (tostring | test("\\A[0-9]{1,20}\\z")) then . else null end) as $size
    # An id, or a saved name, already taken by an accepted entry,
    # case-insensitively, would give two entries one local file, so it is
    # refused as unsafe_id (W2524). The name matters on its own: id "a" with
    # "b-x" and id "a-b" with "x" both save as a-b-x.
    | (if $sid == null or (.seen[$sid | ascii_downcase] // false)
          or (.names[$local | ascii_downcase] // false) then "unsafe_id"
       elif $path == null then "unsafe_url"
       elif $size == null or $size > $file_bytes then "too_large"
       elif .n >= $max_files then "count_cap"
       elif .total + $size > $total_bytes then "total_cap"
       else null end) as $reason
    | .out += [{
        id: $o.id, filename: $o.filename,
        local_file: (if $reason == null then $local else null end),
        content_type: $o.content_type, byte_size: $o.byte_size, sha256: $o.sha256,
        comment_id: $o.comment_id, uploaded_at: $o.uploaded_at, download_path: $path,
        status: (if $reason == null then "pending" else "skipped" end), reason: $reason }]
    | if $reason == null then .n += 1 | .total += $size | .seen[$sid | ascii_downcase] = true
        | .names[$local | ascii_downcase] = true else . end)
| .out'

# The wall-clock budget. STRIDE_ATTACHMENT_BUDGET_SECONDS may only SHORTEN it
# (tests use 0); anything else, including a larger value, is ignored, so no
# environment can push the download past the AfterTool timeout.
attachment_budget_seconds() {
  local _b="${STRIDE_ATTACHMENT_BUDGET_SECONDS:-}"
  case "$_b" in
    '' | *[!0-9]*) printf '%s' "$ATTACHMENT_BUDGET_SECONDS"; return 0 ;;
  esac
  if [ "${#_b}" -gt 3 ] || [ "$((10#$_b))" -gt "$ATTACHMENT_BUDGET_SECONDS" ]; then
    printf '%s' "$ATTACHMENT_BUDGET_SECONDS"
  else
    printf '%s' "$((10#$_b))"
  fi
}

# SHA-256 of $1 as 64 lowercase hex characters, or empty when no tool exists.
attachment_sha256() {
  local _out=""
  if command -v shasum > /dev/null 2>&1; then
    _out=$(shasum -a 256 "$1" 2>/dev/null) || _out=""
  elif command -v sha256sum > /dev/null 2>&1; then
    _out=$(sha256sum "$1" 2>/dev/null) || _out=""
  elif command -v openssl > /dev/null 2>&1; then
    _out=$(openssl dgst -sha256 -r "$1" 2>/dev/null) || _out=""
  fi
  _out="${_out%%[!0-9a-fA-F]*}"
  [ "${#_out}" -eq 64 ] || return 0
  printf '%s' "$_out" | tr 'A-F' 'a-f'
}

# A directory this function may write into: absent, or a real directory that
# is not a symlink. Anything else refuses the whole download.
attachment_dir_ok() {
  [ -L "$1" ] && return 1
  [ -e "$1" ] && [ ! -d "$1" ] && return 1
  return 0
}

download_task_attachments() {
  local _task="${1:-}" _stem _root _adir _tdir _plan _count _api _tok _proto _ua
  local _budget _deadline _left _results="" _idx _path _size _sha _local _part
  local _code _codef _rc _reason _got _actual _ok=0 _skip=0 _fail=0 _tmp _tmeta
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "$_task" ] || return 0
  _stem=$(task_file_stem "$_task")
  [ -n "$_stem" ] || return 0
  _root="$PROJECT_DIR/.stride"
  _adir="$_root/attachments"
  _tdir="$_adir/$_stem"
  _count=$(printf '%s' "$_task" | jq -r '.attachments | if type == "array" then length else 0 end' 2>/dev/null)
  case "$_count" in '' | *[!0-9]*) _count=0 ;; esac
  if ! attachment_dir_ok "$_root" || ! attachment_dir_ok "$_adir" || ! attachment_dir_ok "$_tdir"; then
    [ "$_count" -eq 0 ] || printf 'stride: attachments %s: a .stride, .stride/attachments or task directory is a symlink or not a directory; nothing written\n' "$_stem" >&2
    return 0
  fi
  if [ "$_count" -eq 0 ]; then
    # No attachments: create nothing. A directory left by an EARLIER claim of
    # this task is removed, manifest first, so its manifest can never describe
    # this claim.
    if [ -d "$_tdir" ]; then
      rm -f "$_tdir/manifest.json" 2>/dev/null
      rm -rf "$_tdir" 2>/dev/null
    fi
    return 0
  fi
  _plan=$(printf '%s' "$_task" | jq -c \
    --argjson file_bytes "$ATTACHMENT_FILE_BYTES" --argjson max_files "$ATTACHMENT_MAX_FILES" \
    --argjson total_bytes "$ATTACHMENT_TOTAL_BYTES" "$ATTACHMENT_PLAN_JQ" 2>/dev/null)
  if [ -z "$_plan" ]; then
    printf 'stride: attachments %s: could not read the attachment list; nothing written\n' "$_stem" >&2
    return 0
  fi
  # .gitignore first, staged and renamed so a symlinked .gitignore is replaced
  # rather than written through.
  if ! mkdir -p "$_adir" 2>/dev/null || ! attachment_dir_ok "$_adir"; then
    printf 'stride: attachments %s: could not create .stride/attachments; nothing written\n' "$_stem" >&2
    return 0
  fi
  # A .gitignore that is a symlink is removed rather than renamed onto (mv
  # onto a link to a directory would move the temp INTO that directory); one
  # that is a directory refuses the run.
  [ -L "$_adir/.gitignore" ] && rm -f "$_adir/.gitignore" 2>/dev/null
  if [ -e "$_adir/.gitignore" ] && [ ! -f "$_adir/.gitignore" ]; then
    printf 'stride: attachments %s: .stride/attachments/.gitignore is not a regular file; nothing downloaded\n' "$_stem" >&2
    return 0
  fi
  # A staging file an interrupted earlier run left is not ignored until the
  # .gitignore exists, so a later git add -A would commit it: sweep both
  # halves' staging names (regular files only; find -type f skips links).
  find "$_adir" -maxdepth 1 -type f \( -name '.gitignore.??????' -o -name '.stage.????????.???' \) \
    -exec rm -f {} + 2>/dev/null
  # A missing .gitignore is created in place with noclobber (O_EXCL, never
  # through a link), so no staging file exists in the window before it; one
  # that already holds exactly '*' is left alone. Only a wrong one is staged.
  if [ ! -e "$_adir/.gitignore" ] && [ ! -L "$_adir/.gitignore" ]; then
    ( set -C; printf '*\n' > "$_adir/.gitignore" ) 2>/dev/null
  fi
  _tmp=""
  if printf '*\n' | cmp -s - "$_adir/.gitignore" 2>/dev/null && [ ! -L "$_adir/.gitignore" ]; then
    :
  elif ! _tmp=$(mktemp "$_adir/.gitignore.XXXXXX" 2>/dev/null) || ! printf '*\n' > "$_tmp" 2>/dev/null || ! mv -f "$_tmp" "$_adir/.gitignore" 2>/dev/null; then
    [ -n "$_tmp" ] && rm -f "$_tmp" 2>/dev/null
    printf 'stride: attachments %s: could not write .stride/attachments/.gitignore; nothing downloaded\n' "$_stem" >&2
    return 0
  fi
  # A re-claim replaces the directory. The old manifest goes FIRST, so a
  # reader never sees a manifest naming files that are already gone.
  if [ -d "$_tdir" ]; then
    rm -f "$_tdir/manifest.json" 2>/dev/null
    rm -rf "$_tdir" 2>/dev/null
  fi
  if ! mkdir "$_tdir" 2>/dev/null || ! attachment_dir_ok "$_tdir"; then
    printf 'stride: attachments %s: could not create the task directory; nothing downloaded\n' "$_stem" >&2
    return 0
  fi

  # The contract joins download paths to the configured API URL and nothing
  # else. Plain http is allowed only for a loopback API URL; anything else, or
  # no token, fetches nothing.
  _api=$(stride_heartbeat_auth_url)
  _api="${_api%/}"
  _tok=$(stride_heartbeat_auth_token)
  _proto=''
  case "$_api" in
    https://?*) _proto='=https' ;;
    http://*)
      if printf '%s' "$_api" | grep -Eq '^http://(localhost|127\.0\.0\.1)(:[0-9]*)?$'; then
        _proto='=http'
      fi
      ;;
  esac
  [ -n "$_tok" ] || _proto=
  _ua=$(curl -q --version 2>/dev/null | head -n 1)
  _ua="${_ua#curl }"; _ua="${_ua%% *}"
  case "$_ua" in '' | *[!0-9.]*) _ua='8' ;; esac
  _ua="curl/$_ua"

  _budget=$(attachment_budget_seconds)
  # The manifest reports the contract budget; the deadline is ALSO held inside
  # Gemini's 300 s AfterTool timeout (hooks/hooks.json; $SECONDS is this
  # hook's own age), because the before_doing section has no timeout of its
  # own here and may have used most of it, and a hook killed mid-download
  # loses its stdout -- the structured result Gemini reads.
  _left=$(( 285 - SECONDS ))
  [ "$_left" -lt "$_budget" ] || _left="$_budget"
  _deadline=$(( $(date +%s) + _left ))
  while IFS="$(printf '\t')" read -r _idx _path _size _sha _local; do
    [ -n "$_idx" ] || continue
    _left=$(( _deadline - $(date +%s) ))
    if [ "$_left" -le 0 ]; then
      _results="${_results}${_idx} skipped time_budget"$'\n'
      continue
    fi
    _part=$(mktemp "$_tdir/.part.XXXXXX" 2>/dev/null) || _part=""
    if [ -z "$_part" ]; then
      _results="${_results}${_idx} failed transport"$'\n'
      continue
    fi
    # The body goes through `head -c <byte_size + 1>`, so no more than one
    # byte past the declared size ever reaches the disk, whatever curl's
    # version: before curl 8.4.0, --max-filesize does nothing for a body whose
    # length is not announced (chunked). The extra byte is how an over-long
    # body is told from an exact one. -w writes the status to curl's stderr
    # (%{stderr}), captured in its own file because stdout is the body; -s
    # without -S keeps curl's error text out of that file. A 0-byte entry
    # still gets --max-filesize 1, so no entry runs uncapped.
    if [ -z "$_proto" ]; then
      _code=000; _rc=6
    else
      _codef=$(mktemp "$_tdir/.code.XXXXXX" 2>/dev/null) || _codef=""
      if [ -z "$_codef" ]; then
        _code=000; _rc=6
      else
        printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -s --globoff $(stride_no_proxy "$_api") --proto "$_proto" \
          --max-time "$_left" --max-filesize "$(( _size > 0 ? _size : 1 ))" -A "$_ua" -H @- \
          -w '%{stderr}%{http_code}' -o - "$_api$_path" 2> "$_codef" \
          | head -c "$(( _size + 1 ))" > "$_part" 2>/dev/null
        _rc=${PIPESTATUS[1]}
        _code=$(cat "$_codef" 2>/dev/null)
        rm -f "$_codef" 2>/dev/null
      fi
    fi
    # The status decides first, so a 500 whose error body is longer than the
    # file is http_500 rather than size_mismatch (curl's --max-filesize trips
    # on the error body's Content-Length too). Within a 200, a body past
    # byte_size is size_mismatch however curl stopped (exit 63 is its own cap,
    # 23 the write error once head has closed the pipe); then 28 is the
    # per-request limit, which is whatever was left of the budget.
    _reason=""
    case "$_code" in
      200)
        _got=$(wc -c < "$_part" 2>/dev/null | tr -d ' ')
        case "$_got" in '' | *[!0-9]*) _got=0 ;; esac
        if [ "$_rc" -eq 63 ] || [ "$_got" -gt "$_size" ]; then
          _reason=size_mismatch
        elif [ "$_rc" -eq 28 ]; then
          _reason=time_budget
        elif [ "$_rc" -ne 0 ]; then
          _reason=transport
        elif [ "$_got" != "$_size" ]; then
          _reason=size_mismatch
        else
          _actual=$(attachment_sha256 "$_part")
          # No hash tool at all fails closed: an unverified file is never kept.
          [ -n "$_actual" ] && [ "$_actual" = "$_sha" ] || _reason=sha256_mismatch
        fi
        ;;
      [1-9][0-9][0-9]) _reason="http_$_code" ;;
      *)
        if [ "$_rc" -eq 28 ]; then _reason=time_budget; else _reason=transport; fi
        ;;
    esac
    if [ -z "$_reason" ] && mv -f "$_part" "$_tdir/$_local" 2>/dev/null; then
      _results="${_results}${_idx} downloaded -"$'\n'
    else
      rm -f "$_part" 2>/dev/null
      _results="${_results}${_idx} failed ${_reason:-transport}"$'\n'
    fi
  done <<EOF_PLAN
$(printf '%s' "$_plan" | jq -r 'to_entries[] | select(.value.status == "pending")
  | [(.key | tostring), .value.download_path, (.value.byte_size | floor | tostring),
     (.value.sha256 | if type == "string" and test("\\A[0-9a-f]{64}\\z") then . else "-" end),
     .value.local_file] | @tsv' 2>/dev/null)
EOF_PLAN

  # The manifest, LAST: staged in the task directory and renamed into place,
  # so its presence means every entry is settled. Compact, key order fixed by
  # the contract, one trailing LF, no timestamp of its own, no URL, no token.
  _tmeta=$(printf '%s' "$_task" | jq -c '{
      id: (.id | if type == "number" then . else null end),
      identifier: (.identifier | if type == "string" then . else null end)}' 2>/dev/null)
  [ -n "$_tmeta" ] || _tmeta='{"id":null,"identifier":null}'
  _tmp=$(mktemp "$_tdir/.manifest.XXXXXX" 2>/dev/null) || _tmp=""
  if [ -z "$_tmp" ]; then
    printf 'stride: attachments %s: could not stage manifest.json\n' "$_stem" >&2
    return 0
  fi
  if printf '%s' "$_plan" | jq -c \
      --arg results "$_results" --argjson task "$_tmeta" --argjson budget "$_budget" \
      --argjson file_bytes "$ATTACHMENT_FILE_BYTES" --argjson max_files "$ATTACHMENT_MAX_FILES" \
      --argjson total_bytes "$ATTACHMENT_TOTAL_BYTES" '
      ($results | split("\n") | map(select(length > 0) | split(" ")
        | {key: .[0], value: {status: .[1], reason: (if .[2] == "-" then null else .[2] end)}})
        | from_entries) as $r
      | {manifest_version: 1, task: $task,
         caps: {file_bytes: $file_bytes, files: $max_files, total_bytes: $total_bytes,
                budget_seconds: $budget},
         attachments: (to_entries | map(
           (.key | tostring) as $k
           | .value
           | if .status != "pending" then .
             elif $r[$k] then . + $r[$k]
             else . + {status: "failed", reason: "transport"} end
           | if .status == "downloaded" then . else .local_file = null end))}' \
      > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$_tdir/manifest.json" 2>/dev/null; then
    :
  else
    rm -f "$_tmp" 2>/dev/null
    printf 'stride: attachments %s: could not write manifest.json\n' "$_stem" >&2
    return 0
  fi
  _ok=$(jq '[.attachments[] | select(.status == "downloaded")] | length' "$_tdir/manifest.json" 2>/dev/null)
  _skip=$(jq '[.attachments[] | select(.status == "skipped")] | length' "$_tdir/manifest.json" 2>/dev/null)
  _fail=$(jq '[.attachments[] | select(.status == "failed")] | length' "$_tdir/manifest.json" 2>/dev/null)
  printf 'stride: attachments %s: %s downloaded, %s skipped, %s failed\n' \
    "$_stem" "${_ok:-0}" "${_skip:-0}" "${_fail:-0}" >&2
  return 0
}

# (W3264, a port of stride W3261) Writes the SHA-256 hex of this session's id
# to .stride/.session-key, so the heartbeat path (which never reads stdin) can
# send the session signal. Gemini CLI gives every hook `session_id` on its
# stdin, so this shell-tool path is where the key comes from; GEMINI_SESSION_ID
# and then CLAUDE_SESSION_ID are fallbacks, in the recorder's order. Only
# .session_id is read out of $INPUT, which also carries the tool input and so
# possibly a token; agent_id is never read, so a subagent's tool call keeps its
# parent's key and never becomes a session of its own. Only the hash is stored.
# Best-effort and silent: nothing reaches stdout, which Gemini parses as JSON.
write_session_key() {
  local _sid="" _key _file="$PROJECT_DIR/.stride/.session-key" _old="" _tmp _rest
  # Only a Stride project: the heartbeat path needs .stride.md anyway, and a
  # shell call in any other repository must not leave a .stride/ behind.
  [ -f "$PROJECT_DIR/.stride.md" ] || return 0
  # Never write through a symlinked .stride/ or key file.
  { [ -L "$PROJECT_DIR/.stride" ] || [ -L "$_file" ]; } && return 0
  if [ "${HAS_JQ:-false}" = "true" ]; then
    _sid=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  else
    _rest="${INPUT#*\"session_id\"}"
    if [ "$_rest" != "$INPUT" ]; then
      _rest="${_rest#*:}"
      _rest="${_rest#*\"}"
      _sid="${_rest%%\"*}"
    fi
  fi
  [ -n "$_sid" ] || _sid="${GEMINI_SESSION_ID:-}"
  [ -n "$_sid" ] || _sid="${CLAUDE_SESSION_ID:-}"
  stride_session_id_ok "$_sid" || return 0
  _key=$(stride_sha256_text "$_sid")
  [ "${#_key}" -eq 64 ] || return 0
  if [ -f "$_file" ]; then
    { IFS= read -r _old < "$_file"; } 2>/dev/null || :
    [ "$_old" = "$_key" ] && return 0
  fi
  stride_dir_make || return 0
  _tmp=$(mktemp "$_file.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$_key" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_file" || :
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W3264, a port of stride W3261) Records the env cache's task:claim pair in
# .stride/.heartbeat-completed once a completion has succeeded ($1 is the
# success payload, and only when its data.id is the cache's TASK_ID). The
# heartbeat then treats that pair as no claim, so the cache kept for after_goal
# sends a session signal rather than a task heartbeat whose 409 would print the
# stop message. The next claim writes a new claim id, so the marker stops
# matching.
record_completed_claim() {
  local _out _tid _rest _cid _id _tmp _file="$PROJECT_DIR/.stride/.heartbeat-completed"
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid:$_cid" in
    *[!0-9:]* | :* | *:) return 0 ;;
  esac
  _id=$(printf '%s' "${1:-}" | jq -r '.data.id // empty | tostring' 2>/dev/null || echo "")
  [ "$_id" = "$_tid" ] || return 0
  # Never through a symlinked .stride/ (the key writer's rule).
  [ -L "$PROJECT_DIR/.stride" ] && return 0
  stride_dir_make || return 0
  _tmp=$(mktemp "$_file.XXXXXX" 2>/dev/null) || return 0
  if printf '%s:%s\n' "$_tid" "$_cid" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_file" || :
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  # (W3391) After the marker, so a waiting-signal worker still running is
  # stopped by its gate. No end is sent: completing the task ends the wait.
  rm -f "$PROJECT_DIR/.stride/.user-wait.$_tid.$_cid."* \
    "$PROJECT_DIR/.stride/.user-wait-on.$_tid.$_cid" \
    "$PROJECT_DIR/.stride/.turn-wait.$_tid.$_cid."* 2>/dev/null
  return 0
}

# Self-gates on before_review - the hook that fires AFTER a /complete succeeds
# (the routing below maps post + /api/tasks/:id/complete to it). Never writes
# to stdout: Gemini CLI parses this script's stdout as one JSON document, so
# every diagnostic here goes to stderr.
record_loop_state_for_completion() {
  local _payload _ident _needs _sid _json

  [ "${HOOK_NAME:-}" = "before_review" ] || return 0
  [ "${HAS_JQ:-false}" = "true" ] || return 0

  # Reuse the RESPONSE_PAYLOAD already computed for THIS call. The Claude Code
  # original needs its own unwrap_tool_response here because its
  # extract_response_payload is canonical-file-first (D118) and can resolve a
  # PREVIOUS call's snapshot; this port's helper reads .tool_response off
  # $INPUT and nothing else, so it is inherently scoped to this call and there
  # is no staleness to guard against.
  #
  # That is also why the original's Tier 2 snapshot-recovery branch is
  # deliberately NOT ported: this port has neither .stride/.last-api-response
  # .json nor STRIDE_ROUTE_TASK_ID, so there is nothing to fall back to. A
  # harness-truncated success simply records nothing, which is the safe
  # direction and the same miss the original accepts everywhere else.
  _payload="${RESPONSE_PAYLOAD:-}"

  if ! loop_state_payload_ok "$_payload"; then
    # A 422 legitimately records nothing, and announcing every failed
    # completion would be noise. An UNPARSABLE body is the different case: the
    # completion may well have succeeded server-side and the evidence is simply
    # lost, which is indistinguishable from "nothing to record" unless said.
    # `jq empty`, not `jq -e .`: -e sets its exit status from the VALUE, so a
    # body of `false` or `null` - both perfectly well-formed - would be
    # announced as unparsable, and an ABSENT body would exit 4 on no input and
    # be announced as a parse failure that never happened. `empty` fails only
    # on a genuine parse error, and the -n guard keeps "no body at all" out of
    # a channel that claims a body failed to parse.
    if [ -z "$_payload" ]; then
      # W2183 OVERTURNS THE SILENCE HERE, and the comment above is what makes
      # the case: the 422 excuse does not cover an ABSENT body. A 422 arrives
      # WITH a well-formed body that parses and correctly records nothing --
      # nothing failed, so nothing is said. An absent body is the opposite: the
      # response never reached this hook at all, so the completion may well have
      # landed server-side while no loop state exists, and the AfterAgent gate
      # reads a missing file as "nothing to gate on" and PERMITS. A session can
      # then end with claimable work still in Ready and not one line saying why.
      #
      # Order matters: this arm sits BEFORE the `jq empty` test for the reason
      # that test's own comment gives -- `jq empty` exits 4 on no input, so an
      # absent body would otherwise be announced as a parse failure that never
      # happened. Absent and empty are treated alike because they are the same
      # condition reached by two routes, and the operator's fix is identical.
      #
      # The advice is deliberately "let the body print": this port has no tee
      # shape of its own to name, and inventing one would be worse than silence.
      printf 'stride-hook: no completion response reached this hook; no loop state recorded, so the AfterAgent gate cannot tell this task was completed -- send the completion curl with its stdout intact\n' >&2
    elif ! printf '%s' "$_payload" | jq empty > /dev/null 2>&1; then
      printf 'stride-hook: completion response was unparsable; no loop state recorded\n' >&2
    fi
    return 0
  fi

  # (W3264) A successful completion: the cache's claim is no longer held, so
  # the heartbeat sends the session signal during after_goal, not a 409.
  record_completed_claim "$_payload"

  _ident=$(printf '%s' "$_payload" | jq -r '.data.identifier' 2>/dev/null || echo "")
  _needs=$(printf '%s' "$_payload" | jq -r '.data.needs_review' 2>/dev/null || echo "")
  loop_state_safe "$_ident" || return 0
  case "$_needs" in true|false) ;; *) return 0 ;; esac

  # (W3284, a port of stride W3280) A needs_review task waits in Review still
  # held, so its before_review section reports outcomes; a no-review task is Done.
  if [ "$_needs" = "true" ]; then
    STRIDE_REVIEW_HELD_TID=$(printf '%s' "$_payload" | jq -r '.data.id // empty | tostring' 2>/dev/null || echo "")
  fi

  # The session id is the ONLY field read out of $INPUT, which also carries the
  # Bearer token in .tool_input.command - never widen this read. GEMINI_ is
  # preferred over CLAUDE_ for the same reason PROJECT_DIR prefers
  # GEMINI_PROJECT_DIR at the top of this file; the twin uses the same order.
  _sid=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  [ -n "$_sid" ] || _sid="${GEMINI_SESSION_ID:-}"
  [ -n "$_sid" ] || _sid="${CLAUDE_SESSION_ID:-}"
  loop_state_safe "$_sid" || _sid="unknown"

  # --argjson (never --arg) for needs_review: it is already proven to be
  # exactly `true` or `false` above, and --arg would stringify it, which is
  # precisely the cross-half type divergence this task exists to avoid.
  _json=$(jq -nc \
    --arg ident "$_ident" \
    --argjson needs "$_needs" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg sid "$_sid" \
    '{identifier: $ident, needs_review: $needs, completed_at: $ts, session_id: $sid}' \
    2>/dev/null) || return 0
  [ -n "$_json" ] || return 0

  write_loop_state "$_json"
  return 0
}

# Print escaped KEY='value' assignment lines for the env object of the named
# hook entry in the payload. Only the names in STRIDE_CACHE_KEYS are
# taken: any other, PATH or BASH_ENV say, would change how the section runs.
# HOOK_NAME is excluded: the executor routes on
# its own script-global and a cached HOOK_NAME line would misroute every
# later invocation. TASK_BASE_REF is excluded: it is a client-only diff
# anchor owned by the claim branch (W1086). TASK_CLAIM_ID is excluded: only the
# claim branch, which checks it, may set it (D516). Values go through
# jq's @sh so embedded quotes and newlines cannot escape the single-quoting.
extract_hook_env() {
  local _payload="$1" _name="$2"
  [ "$HAS_JQ" = "true" ] || return 0
  [ -n "$_payload" ] || return 0
  printf '%s' "$_payload" | jq -r --arg name "$_name" --arg allow "$STRIDE_CACHE_KEYS" '
    (
      (.hooks // []) + (if (has("hook") and (.hook | type == "object")) then [.hook] else [] end)
      | map(select(type == "object" and .name == $name))
      | (first // {})
      | (.env // {})
    )
    | if type == "object" then . else {} end
    | to_entries[]
    | select(.key | IN($allow | split(" ")[]))
    | select(.key != "TASK_BASE_REF" and .key != "TASK_BASE_REF_TRUSTED" and .key != "TASK_CLAIM_ID")
    | .key + "=" + (.value | tostring | @sh)
  ' 2>/dev/null || true
}

# Export KEY='value' lines (extract_hook_env, sq_escape) and append them to the
# env cache (best-effort) so the values survive for follow-up agent commands.
# (D603) The lines are read as data, as the cache is, and never run. Appending,
# not rewriting, is deliberate: the last record of a key wins, and a line-based
# rewrite would corrupt values with embedded newlines. The next claim truncates
# the cache anyway, bounding growth. Never echoes values to stdout or stderr:
# they may hold task descriptions or other sensitive content.
apply_env_lines() {
  local _lines="$1"
  [ -n "$_lines" ] || return 0
  load_env_cache "$_lines"
  printf '%s\n' "$_lines" | stride_state_append "$ENV_CACHE" || true
}

# after_goal env: export what the server supplied, default every documented
# GOAL_* key it omitted to an empty string (defined-but-empty, never an
# error), and fall back to the completed task's parent_id from the same
# response payload when GOAL_ID itself is missing or empty. The fallback is
# response-local — the executor still never queries the API for goal state.
export_after_goal_env() {
  local _payload="$1"
  local _lines _supplied _key _parent
  _lines=$(extract_hook_env "$_payload" "after_goal")

  # Which keys did the server actually supply? Asked of jq directly (one key
  # name per line) rather than grepped out of the assignment text — a value
  # with an embedded newline could otherwise masquerade as a KEY= line and
  # suppress an omitted key's empty-string default.
  _supplied=""
  if [ "$HAS_JQ" = "true" ] && [ -n "$_payload" ]; then
    _supplied=$(printf '%s' "$_payload" | jq -r '
      (
        (.hooks // []) + (if (has("hook") and (.hook | type == "object")) then [.hook] else [] end)
        | map(select(type == "object" and .name == "after_goal"))
        | (first // {})
        | (.env // {})
      )
      | if type == "object" then . else {} end
      | keys[]
    ' 2>/dev/null || true)
  fi

  for _key in GOAL_ID GOAL_IDENTIFIER GOAL_TITLE GOAL_DESCRIPTION; do
    if ! printf '%s\n' "$_supplied" | grep -qx "$_key"; then
      _lines="${_lines}
${_key}=''"
    fi
  done

  apply_env_lines "$_lines"

  # Parent-id fallback: the server built the after_goal env from the completed
  # child task and omitted GOAL_ID (or sent it empty). The parent id in the
  # same response's data object IS the goal id.
  if [ -z "${GOAL_ID:-}" ] && [ "$HAS_JQ" = "true" ] && [ -n "$_payload" ]; then
    _parent=$(printf '%s' "$_payload" | jq -r '.data.parent_id // .parent_id // empty' 2>/dev/null || true)
    if [ -n "$_parent" ] && [ "$_parent" != "null" ]; then
      apply_env_lines "GOAL_ID=$(sq_escape "$_parent")"
    fi
  fi
}

# =========================================================================
# The stdout-preservation guard (W2183)
# =========================================================================
#
# WHY, IN THIS PORT'S TERMS. `extract_response_payload` above reads
# `.tool_response` and NOTHING ELSE -- this port has no canonical response file
# and no route-id fallback, and says so in as many words. So the stdout of a
# `run_shell_command` call -- this runtime's tool, and the literal matcher the
# BeforeTool entry in hooks.json carries -- is the ONE channel a Stride response
# can arrive on. A command that
# takes it anywhere else leaves the recorder with nothing: no loop state is
# written, the AfterAgent gate cannot see that the task was completed, and
# `changed_files` lands empty. Every part of that is silent.
#
# SO THE RULE HERE IS THE STRICT ONE: every hiding form is refused, with no
# exemption for any target. A sibling port (stride-copilot) is FILE-FIRST and
# therefore permits `--output <its canonical response file>`, and allows a
# transformer after a `tee` into that file. NEITHER EXEMPTION TRANSFERS HERE,
# because there is no such file to read back -- do not import that reasoning,
# and do not copy that port's messages, which name a path this port never
# touches.
#
# (W2524) The one -o this guard allows is unrelated to that reasoning: a GET of
# a task ATTACHMENT, /api/tasks/<id>/attachments/<id>, into this project's
# .stride/attachments/<dir>/<file> (gemini_guard_attachment_exempt). An
# attachment body is not a Stride response the recorder reads, and the
# exemption exists for an operator's manual re-fetch only: the claim hook
# downloads attachments itself, never through this guard.
#
# SCOPE. The routing case further down routes exactly three endpoints:
# /api/tasks/claim, /api/tasks/<id>/complete and /api/tasks/<id>/mark_reviewed.
# All three carry the literal `/api/tasks/`, which is the prefilter. The
# creation POST to `$STRIDE_API_URL/api/tasks` -- no trailing slash, and written
# unquoted in skills/stride-enriching-tasks -- is DELIBERATELY out of scope: it
# is not routed and not recorded, so hiding its response costs this port
# nothing, while widening the prefilter to a bare `/api/tasks` would refuse the
# enrichment calls our own skills document, for no benefit.
#
# THE CONTRACT, stated as honestly as it is known. docs/HOOK_RESEARCH.md
# documents TWO equivalent forms for `BeforeTool`: exit 2 with the message on
# stderr (its "preferred system-block form"), and a stdout document carrying
# `{"decision":"deny",...}`. This handler emits BOTH, because neither has been
# measured against a live Gemini CLI from this repository -- emitting both is
# the hedge, not a claim that either is settled. The token is `deny`; `block`
# belongs to other runtimes in this fleet and would mean no refusal at all here.
# Note the stop gate's own R1 caveat is about `AfterAgent`, a DIFFERENT event,
# and is not restated as though it governed this one.
#
# CROSS-PORT AGREEMENT (W2184, which drove the three hardened guards over one
# corpus rather than trusting three green suites). The three refuse and permit
# the same set of shapes, with SIX deliberate exceptions -- all of them the
# file-first exemption named two paragraphs up, and its mirror: `tee -a` onto
# that canonical file is refused in stride-copilot, because appending corrupts
# the single JSON document its Tier 1 parses, and permitted here, because `tee -a`
# still passes the body through on the stdout this port reads. Those six are
# contract differences, not drift, and stride-codex's guard header carries the
# same record. Everything else agrees on both sides of the scan ceiling, which
# is why the whole-mode scope cut below is written the way the siblings write it.
#
# The command text carries a Bearer token on every call this guard matches, so
# nothing derived from it may reach a message, a log or a file: all four
# messages are fixed literals selected by a `case`.

GEMINI_GUARD_MAX_SCAN=65536

# awk does the quote blanking, the pairing and the redirect walk, so without it
# the guard cannot judge anything. The port's own convention elsewhere is to name
# a missing dependency and take the safe direction (HAS_JQ below, and the stop
# gate's explicit "curl is not available" permit), so this is named rather than
# left to a fallback that would return its input verbatim and quietly permit.
#
# It fails CLOSED: on a Stride call that matches the cheap prefilter, no awk
# means the guard refuses rather than guesses. A refusal is loud and recoverable;
# a guess in the other direction loses the task silently, which is the whole
# failure this guard exists to prevent.
GEMINI_GUARD_HAS_AWK=false
command -v awk > /dev/null 2>&1 && GEMINI_GUARD_HAS_AWK=true

# Join backslash-newline continuations so a command split across lines is read
# as the one command it is. The documented completion call is multi-line.
gemini_guard_join_continuations() {
  printf '%s' "$1" | awk 'BEGIN{RS="\036"} {gsub(/\\\n/, " "); printf "%s", $0}'
}

# Blank quoted spans to spaces, carrying quote state ACROSS NEWLINES.
#
# The whole text is one record deliberately: this port's documented completion
# payload is a multi-line `jq -n` program, and a per-line pass would reset the
# quote state at every newline and read that payload as live shell syntax --
# refusing an ordinary completion whose review prose contains a `>`. A newline
# INSIDE quotes is payload; outside, it is a separator and is preserved as one.
#
# Backslash escapes follow the shell's asymmetry: inside double quotes `\"` does
# not close the run; inside single quotes a backslash is literal.
#
# Length-preserving by construction -- one byte out per byte in -- so the caller
# may cut this view and the raw view at shared offsets. LC_ALL=C on both sides
# keeps awk and bash counting the same units, which matters because the
# documented payload carries em dashes.
gemini_guard_blank() {
  LC_ALL=C printf '%s' "$1" | LC_ALL=C awk '
    BEGIN { RS = "\036" }
    {
      n = length($0); out = ""; q = ""; i = 1
      while (i <= n) {
        c = substr($0, i, 1)
        if (q == "") {
          if (c == "\\") { out = out " "; if (i + 1 <= n) { out = out " "; i += 2 } else { i += 1 }; continue }
          if (c == "\"" || c == "'"'"'") { q = c; out = out " "; i += 1; continue }
          out = out c; i += 1; continue
        }
        if (q == "\"" && c == "\\") { out = out " "; if (i + 1 <= n) { out = out " "; i += 2 } else { i += 1 }; continue }
        if (c == q) { q = ""; out = out " "; i += 1; continue }
        out = out " "; i += 1
      }
      printf "%s", out
    }
  ' 2>/dev/null || printf '%s' "$1"
}

# The command word of a pipeline stage: the first word that is not a leading
# assignment, a wrapper, or a compound-command keyword.
#
# The keyword skips are not decoration. `RESP=$(curl ... -o x)` fuses the
# assignment and the command into one word; `( curl ... > f )` and
# `if curl ... -o f; then ...; fi` put `(` or `if` in command position. Each made
# the stage's command word something other than curl, which skipped the segment
# entirely -- the redirect rule included. The caller additionally neutralises
# the grouping characters.
gemini_guard_cmd_word() {
  local _w
  for _w in $1; do
    case "$_w" in
      '') continue ;;
      *=*) continue ;;
      env|command|builtin|exec|nohup|time) continue ;;
      if|then|elif|else|fi|while|until|do|done|'!') continue ;;
      *) printf '%s' "${_w##*/}"; return 0 ;;
    esac
  done
  return 0
}

# Is this text a Stride API call at all? Judged on RAW text, never the blanked
# copy: the documented calls QUOTE their URL, so asking this of the blanked view
# answers "no" for every real Stride call and the guard would permit exactly
# what it exists to refuse.
gemini_guard_is_stride_call() {
  case "$1" in
    *"/api/tasks/"*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *curl*) return 0 ;;
  esac
  return 1
}

# Stdout redirects. Emits `redirect` or nothing.
#
#   refused  : >  >>  1>  1>>  >|  &>  &>>  >&2
#   permitted: 2>  2>>  2>&1   -- stderr only, so the body still prints, and
#              refusing one would be a false positive
#
# No target exemption and so no `append` kind: unlike a file-first sibling,
# this port has no file to write to in the first place.
gemini_guard_redirect_kind() {
  printf '%s' "$1" | LC_ALL=C awk '
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        if (substr($0, i, 1) != ">") continue
        # The stderr-only exemption is tested FIRST, before the `>&2` rule. The
        # other order refuses `2>&2` -- a stderr-to-stderr redirect that leaves
        # the body on stdout, so refusing it is exactly the false positive the
        # pitfall names. `>&2` with no fd word before it still moves stdout TO
        # stderr and is still refused.
        prev = (i > 1) ? substr($0, i - 1, 1) : " "
        if (prev == ">") continue
        if (prev == "2") {
          before = (i > 2) ? substr($0, i - 2, 1) : " "
          if (before ~ /[ \t]/ || i == 2) continue
        }
        if (substr($0, i, 3) == ">&2") { print "redirect"; exit }
        if (prev == "&") { print "redirect"; exit }
        print "redirect"; exit
      }
    }
  ' 2>/dev/null
}

# A `>` the shell never reads as an operator, neutralised so no rule reads it as
# one either. `--data-urlencode n=a\>` carries a BACKSLASH-ESCAPED `>`: the shell
# passes it to curl as a literal character and redirects nothing. Both walks over
# the operator view used to take it for syntax, and the two failures point in
# opposite directions:
#
#   * the scope pass blanks the word AFTER a redirect operator, so an escaped `>`
#     standing just before the URL blanked the URL out of the scope view. With
#     the only endpoint gone the segment fell out of scope and the call was
#     PERMITTED -- on the one branch this port builds to over-refuse
#   * the redirect rule read the same character as a stdout redirect and REFUSED
#     a command that redirects nothing at all, which is the false positive that
#     teaches an agent to route around the guard.
#
# Both are fixed here rather than in either walk, because one neutralisation
# upstream cannot disagree with itself the way two independent escape tests can.
# ODD/EVEN MATTERS: `\>` is a literal `>`, but `\\>` is an escaped BACKSLASH
# followed by a real operator, so only an odd run of backslashes escapes the `>`.
# Counting the run is the whole difference between this and a `tr`.
#
# Length-preserving like every other pass over this view: the escaping backslash
# and the `>` become two spaces, so the raw/blanked pairing offsets still line up.
# Quote state is untouched -- a backslash is only ever blanked when a `>` follows
# it, never when a quote does.
#
# Fails OPEN to the unchanged text if awk is unavailable, matching the scope
# helper beside it: that restores the previous behaviour rather than inventing a
# new failure mode on a host the guard already could not fully serve.
gemini_guard_blank_escaped_gt() {
  GEMINI_EGT="$1" LC_ALL=C awk '
    BEGIN {
      s = ENVIRON["GEMINI_EGT"]; n = length(s); out = s; i = 1
      while (i <= n) {
        if (substr(s, i, 1) != "\\") { i++; continue }
        k = 0
        while (i + k <= n && substr(s, i + k, 1) == "\\") k++
        if ((k % 2) == 1 && i + k <= n && substr(s, i + k, 1) == ">") {
          out = substr(out, 1, i + k - 2) "  " substr(out, i + k + 1)
        }
        i = i + k
      }
      printf "%s", out
    }
  ' 2>/dev/null || printf '%s' "$1"
}

# Raw text with every REDIRECT TARGET blanked out, for the scope test only.
#
# Without this, `curl https://example.test/x > /tmp/api/tasks/9/complete` is
# refused: the segment carries curl and a redirect, and `/api/tasks/` appears --
# but only inside the redirect's own target, which says nothing about the
# endpoint being called. The endpoint has to appear somewhere a request could
# actually go.
#
# Target spans are located in the BLANKED view (so a path inside a quoted
# payload is not mistaken for one) and blanked in the RAW view at the same
# offsets, which stays sound because every substitution is a space for a byte.
gemini_guard_scope_text() {
  GEMINI_SC_RAW="$1" GEMINI_SC_BL="$2" LC_ALL=C awk '
    BEGIN {
      raw = ENVIRON["GEMINI_SC_RAW"]; bl = ENVIRON["GEMINI_SC_BL"]
      n = length(bl); out = raw
      i = 1
      while (i <= n) {
        if (substr(bl, i, 1) != ">") { i++; continue }
        j = i + 1
        # step over the rest of the operator
        while (j <= n && (substr(bl, j, 1) == ">" || substr(bl, j, 1) == "|" || substr(bl, j, 1) == "&")) j++
        # step over separating blanks
        while (j <= n && substr(bl, j, 1) ~ /[ \t]/) j++
        # blank the target word in the RAW copy
        while (j <= n && substr(bl, j, 1) !~ /[ \t\n;|&]/) {
          out = substr(out, 1, j - 1) " " substr(out, j + 1)
          j++
        }
        i = j
      }
      printf "%s", out
    }
  ' 2>/dev/null || printf '%s' "$1"
}

# Cut both views into segments at ONE set of offsets and emit them paired as
# `<raw>\037<blanked>\036`.
#
# Boundaries are located in the BLANKED view so a separator inside a quoted
# payload cannot split a command; the same offsets then cut the raw view, which
# is sound only because blanking is length-preserving (the caller checks).
#
# Both strings reach awk through the ENVIRONMENT, never `awk -v`, which
# processes backslash escapes in its value -- a command containing `\n` would
# arrive transformed and the offsets would stop lining up.
gemini_guard_split_pairs() {
  GEMINI_SP_RAW="$1" GEMINI_SP_BL="$2" LC_ALL=C awk '
    function emit(s, e,   r, b) {
      if (e < s) return
      r = substr(raw, s, e - s + 1)
      b = substr(bl,  s, e - s + 1)
      printf "%s\037%s\036", r, b
    }
    BEGIN {
      raw = ENVIRON["GEMINI_SP_RAW"]; bl = ENVIRON["GEMINI_SP_BL"]
      n = length(bl); start = 1; i = 1
      while (i <= n) {
        c  = substr(bl, i, 1)
        c2 = substr(bl, i, 2)
        if (c2 == "&&" || c2 == "||") { emit(start, i - 1); i += 2; start = i; continue }
        if (c == ";" || c == "\n")    { emit(start, i - 1); i += 1; start = i; continue }
        i++
      }
      emit(start, n)
    }
  ' 2>/dev/null
}

# (W2524) The ONE exemption from the -o/--output refusal: a GET of a task
# attachment, /api/tasks/<id>/attachments/<id>, whose -o/--output target is an
# absolute path under this project's .stride/attachments/<dir>/<file>. Ported
# from stride's stride_guard_attachment_exempt (W2522) and DELIBERATELY
# NARROWER than it (W2524 exploratory findings): this port also refuses
# -w/--write-out, an @file header value, manifest.json in any letter case, a
# target that is itself a symlink, and a tree with no .gitignore yet. Never
# re-sync it to stride's rules without keeping those five refusals. The
# contract is stride's docs/porting-attachments.md, "Curl-guard exemption". It
# exists for an operator's manual re-fetch only: the claim hook downloads
# attachments itself, and the agent rules forbid an agent from running curl -o
# at all. An attachment body is not a Stride response the recorder reads, so
# sending it to a file hides nothing this guard protects.
#
# Deliberately narrow, and judged on the WHOLE command rather than a segment,
# so nothing else can ride along with it:
#   * one simple command and nothing else: no pipe, redirect, `;`, `&`, `(`,
#     `)`, newline, backtick or command substitution anywhere (even inside
#     double quotes), no unquoted glob or brace character (`* ? [ ] { } ~`),
#     no unquoted `$` (a $NAME base must be double-quoted, so the shell
#     cannot split its value into extra words), no `$` inside double quotes
#     except a plain $NAME or ${NAME} (a quoted "$@", "${a[@]}" or "$*" can
#     expand to zero or several words and re-pair the words after it), and no
#     empty word, so every word judged here is exactly one word the shell will
#     pass. The flag, pipe and redirect rules therefore have nothing left to
#     judge, so returning early cannot hide a pipe or a redirect;
#   * the command word is curl itself, with no wrapper or assignment before it;
#   * every option is on an ALLOWLIST, so an option this code does not know
#     (--location-trusted, --proxy, -K, --next, -v, ...) means no exemption
#     rather than a pass. Flags: -s -S -f -g, --silent --show-error --fail
#     --fail-with-body --globoff --no-progress-meter --compressed
#     --create-dirs. Options with a value: -o/--output, -H/--header (never
#     an @file value), -A/--user-agent, -m/--max-time, --connect-timeout,
#     --retry, --max-filesize, --proto, and -X/--request only as GET.
#     -w/--write-out is NOT allowed: its %output{} directive writes a second
#     file anywhere (W2524 exploratory finding);
#   * exactly one -o/--output, and exactly one other word: the attachments
#     path with no query, fragment or percent-encoding, after a scheme and host
#     (an optional port) or a double-quoted $NAME / ${NAME} base; no other word mentions /api/;
#   * the target is an ABSOLUTE literal path: the project root as this hook
#     sees it, then .stride/attachments/<dir>/<file>, <dir> matching
#     [A-Za-z0-9_-]{1,64} and <file> [A-Za-z0-9_-][A-Za-z0-9._-]{0,163}, not
#     manifest.json in any letter case (APFS and NTFS fold case). A $NAME prefix is refused: the guard cannot know what the
#     shell running the command will expand it to (an unset $GEMINI_PROJECT_DIR
#     writes to /.stride/...), so it cannot say where the file lands;
#   * neither .stride, .stride/attachments, <dir> nor the <file> itself is a
#     symlink, and .stride/attachments/.gitignore already exists as a regular
#     file, so a re-fetch never creates a tree that git would commit.
# Anything that misses a single rule is judged by gemini_guard_reason exactly
# as before. Prints nothing; returns 0 only for an exempt command.
# stride-hook.ps1's Test-GeminiGuardAttachmentExempt is its twin, rule for rule.
#
# The body is a SUBSHELL: it changes IFS and noglob, and its caller runs the
# whole scan under `set -f`, so restoring either by hand on every return path
# would turn globbing back ON for the rest of the guard.
gemini_guard_attachment_exempt() (
  local _cmd="$1" _words _w _expect="" _outs=0 _target="" _api=0 _pos=0 _url_ok=0
  local _root _rest _dir _file _cluster _ch _first=1 _oldifs="$IFS"
  [ "${#_cmd}" -le 4000 ] || return 1
  # Tokenise quote-aware. Exit status 1 means a shape this exemption never
  # admits (an operator, a substitution, a glob, an unterminated quote).
  _words=$(GEMINI_GX="$_cmd" LC_ALL=C awk '
    BEGIN {
      s = ENVIRON["GEMINI_GX"]; n = length(s); w = ""; have = 0; q = ""; bad = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\n" || c == "\r" || c == "`") { bad = 1; break }
        if (q == "s") { if (c == "\047") q = ""; else w = w c; continue }
        if (q == "d") {
          if (c == "\"") { q = ""; continue }
          if (c == "\\" && i < n) { d = substr(s, i + 1, 1)
            if (d == "\"" || d == "\\" || d == "$") { w = w d; i++; continue } }
          # Inside double quotes only a plain $NAME or ${NAME} is one word
          # for certain; "$@", "${a[@]}", "$*" and the rest are refused.
          if (c == "$" && substr(s, i + 1) !~ /^([A-Za-z_]|\{[A-Za-z_][A-Za-z0-9_]*\})/) { bad = 1; break }
          w = w c; continue
        }
        if (c == " " || c == "\t") {
          # An empty word ('' or "") is refused: the loop below could not
          # see it, and curl would treat it as a second URL.
          if (have && w == "") { bad = 1; break }
          if (have) { print w; w = ""; have = 0 }
          continue
        }
        have = 1
        if (c == "\047") { q = "s"; continue }
        if (c == "\"") { q = "d"; continue }
        if (c == "\\") { if (i < n) { w = w substr(s, i + 1, 1); i++ }; continue }
        # An unquoted $ is refused: the shell would split its expansion into
        # words this function never sees. A variable base must be quoted.
        if (index("|&;<>()*?[]{}~$", c) > 0) { bad = 1; break }
        w = w c
      }
      if (q != "") bad = 1
      if (have && w == "") bad = 1
      if (bad) exit 1
      if (have) print w
    }') || return 1
  _root=$(cd "${PROJECT_DIR:-.}" 2>/dev/null && pwd) || return 1
  IFS='
'
  set -f
  for _w in $_words; do
    IFS="$_oldifs"
    if [ "$_first" = "1" ]; then
      _first=0
      [ "$_w" = "curl" ] || return 1
      continue
    fi
    case "$_w" in */api/*) _api=$((_api + 1)) ;; esac
    if [ -n "$_expect" ]; then
      case "$_expect" in
        output) _target="$_w" ;;
        method) [ "$_w" = "GET" ] || return 1 ;;
        # curl reads -H @file as headers FROM that file; never allowed.
        header) case "$_w" in @*) return 1 ;; esac ;;
      esac
      _expect=""
      continue
    fi
    case "$_w" in
      --output) _outs=$((_outs + 1)); _expect=output ;;
      --output=*) _outs=$((_outs + 1)); _target="${_w#--output=}" ;;
      --request) _expect=method ;;
      --request=*) [ "${_w#--request=}" = "GET" ] || return 1 ;;
      --silent | --show-error | --fail | --fail-with-body | --globoff \
        | --no-progress-meter | --compressed | --create-dirs) : ;;
      --header) _expect=header ;;
      --header=@*) return 1 ;;
      --user-agent | --max-time | --connect-timeout \
        | --retry | --max-filesize | --proto) _expect=value ;;
      --header=* | --user-agent=* | --max-time=* | --connect-timeout=* \
        | --retry=* | --max-filesize=* | --proto=*) : ;;
      -) return 1 ;;
      -*)
        _cluster="${_w#-}"
        case "$_cluster" in -*) return 1 ;; esac
        while [ -n "$_cluster" ]; do
          _ch="${_cluster%"${_cluster#?}"}"
          _cluster="${_cluster#?}"
          case "$_ch" in
            s | S | f | g) : ;;
            o) _outs=$((_outs + 1))
               if [ -n "$_cluster" ]; then _target="$_cluster"; else _expect=output; fi
               break ;;
            X) if [ -n "$_cluster" ]; then
                 [ "$_cluster" = "GET" ] || return 1
               else _expect=method; fi
               break ;;
            # A value-taking short option consumes the rest of the cluster, or
            # the next word, so a value is never read as an option.
            H) case "$_cluster" in @*) return 1 ;; esac
               [ -n "$_cluster" ] || _expect=header
               break ;;
            A | m) [ -n "$_cluster" ] || _expect=value
               break ;;
            *) return 1 ;;
          esac
        done
        ;;
      *)
        _pos=$((_pos + 1))
        if printf '%s' "$_w" | grep -Eq '^(https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})/api/tasks/[0-9]{1,20}/attachments/[0-9]{1,20}$'; then
          _url_ok=1
        fi
        ;;
    esac
    IFS='
'
  done
  IFS="$_oldifs"
  [ "$_first" = "0" ] && [ -z "$_expect" ] || return 1
  [ "$_outs" -eq 1 ] && [ "$_api" -eq 1 ] && [ "$_pos" -eq 1 ] && [ "$_url_ok" = "1" ] || return 1
  case "$_target" in
    "$_root"/.stride/attachments/*) _rest="${_target#"$_root"/.stride/attachments/}" ;;
    *) return 1 ;;
  esac
  _dir="${_rest%%/*}"
  _file="${_rest#*/}"
  [ "$_dir" != "$_rest" ] || return 1
  printf '%s' "$_dir" | grep -Eq '^[A-Za-z0-9_-]{1,64}$' || return 1
  printf '%s' "$_file" | grep -Eq '^[A-Za-z0-9_-][A-Za-z0-9._-]{0,163}$' || return 1
  [ "$(printf '%s' "$_file" | tr 'A-Z' 'a-z')" != "manifest.json" ] || return 1
  [ ! -L "$_root/.stride" ] && [ ! -L "$_root/.stride/attachments" ] \
    && [ ! -L "$_root/.stride/attachments/$_dir" ] \
    && [ ! -L "$_root/.stride/attachments/$_dir/$_file" ] || return 1
  [ -f "$_root/.stride/attachments/.gitignore" ] \
    && [ ! -L "$_root/.stride/attachments/.gitignore" ] || return 1
  return 0
)

# The decider. Prints one of flag|remote|pipe|redirect, or nothing.
gemini_guard_reason() {
  local _raw="$1" _joined _scan _seg _seg_raw _pair _stage _rest _word _first _sawcurl _target _next
  local _whole=0

  gemini_guard_is_stride_call "$_raw" || return 0

  # No awk, no judgement. Fail CLOSED rather than let the blanking fallback
  # return its input verbatim and quietly permit -- see GEMINI_GUARD_HAS_AWK.
  #
  # Its OWN kind, not `flag`: reusing that one told the operator the command
  # "writes the Stride response to a file with -o/--output" when it may have done
  # no such thing, and offered a remedy that cannot clear the refusal. A refusal
  # an operator cannot act on is barely better than a silent permit.
  if [ "${GEMINI_GUARD_HAS_AWK:-false}" != "true" ]; then
    printf 'noawk'
    return 0
  fi

  # (W2524) The one sanctioned -o: a manual re-fetch of a task attachment into
  # .stride/attachments/. Judged on the RAW whole command (the blanked view
  # hides a quoted target), and only a single simple curl with no pipe or
  # redirect can pass, so the rules below have nothing left to judge when this
  # returns early. Printing nothing is the permit.
  if gemini_guard_attachment_exempt "$_raw"; then
    return 0
  fi

  _joined=$(gemini_guard_join_continuations "$_raw")

  if [ "$(LC_ALL=C printf '%s' "$_joined" | LC_ALL=C wc -c | tr -d ' ')" -le "$GEMINI_GUARD_MAX_SCAN" ]; then
    _scan=$(gemini_guard_blank "$_joined")
  else
    # Above the ceiling: stateless, AND judged as one unit. Segmenting unblanked
    # text shatters the command on the `;` inside its own payload and drops a
    # hiding flag into a fragment carrying no endpoint -- a false PERMIT, which
    # is the one direction this path must not fail in.
    _scan="$_joined"
    _whole=1
  fi

  # Neutralise the shell's grouping characters in the OPERATOR view only, each
  # replaced by a space so the substitution is length-preserving and the pairing
  # offsets still hold. Quoted spans are already blanked, so a `(` surviving
  # here is real syntax rather than payload. The raw view is untouched, so
  # endpoint scoping is unaffected.
  _scan=$(printf '%s' "$_scan" | LC_ALL=C tr '()`{}' '     ')

  # An escaped `>` goes the same way, but it needs a backslash-run count to tell
  # `\>` from `\\>`, so it cannot ride on the `tr` above. One pass, and both the
  # scope test and the redirect rule inherit it.
  _scan=$(gemini_guard_blank_escaped_gt "$_scan")

  # FAIL CLOSED on any length drift: scan the raw text as its own operator view.
  # Never pad or truncate to "repair" it -- that shifts the very offsets the
  # pairing depends on, turning a loud over-refusal into a silent bypass.
  if [ "$(LC_ALL=C printf '%s' "$_scan" | LC_ALL=C wc -c)" -ne "$(LC_ALL=C printf '%s' "$_joined" | LC_ALL=C wc -c)" ]; then
    _scan="$_joined"
    _whole=1
  fi

  local _segs
  if [ "$_whole" = "1" ]; then
    _segs=$(printf '%s\037%s\036' "$_joined" "$_scan")
  else
    _segs=$(gemini_guard_split_pairs "$_joined" "$_scan")
  fi

  while IFS= read -r -d $'\036' _pair; do
    _seg_raw="${_pair%%$'\037'*}"
    _seg="${_pair#*$'\037'}"
    [ -n "$_seg_raw" ] || continue
    # Raw half decides whether the segment is OURS; the blanked half decides
    # what it does. The scope text is the raw half with redirect targets blanked,
    # which is why `curl https://x/y > /tmp/api/tasks/9/complete` stays
    # permitted: the endpoint appears only where the output was going, never
    # where the request was.
    # ...but only on the SEGMENTED path. In whole mode `$_seg` is the unblanked
    # command, so a `>` inside a live payload reads as a real operator and the
    # token after it -- possibly the URL carrying the only endpoint -- is blanked
    # out of the scope view, which PERMITS the call on the one branch built to
    # over-refuse. Above the ceiling the raw text is the scope text. W2184: all
    # three hardened ports cut here, so an above-ceiling shape cannot be refused
    # in one and permitted in another.
    if [ "$_whole" = "1" ]; then
      case "$_seg_raw" in
        *"/api/tasks/"*) ;;
        *) continue ;;
      esac
    else
      case "$(gemini_guard_scope_text "$_seg_raw" "$_seg")" in
        *"/api/tasks/"*) ;;
        *) continue ;;
      esac
    fi

    _sawcurl=0
    _first=1
    _rest="$_seg"
    while [ -n "$_rest" ]; do
      case "$_rest" in
        *"|"*) _stage="${_rest%%|*}"; _rest="${_rest#*|}" ;;
        *)     _stage="$_rest";       _rest="" ;;
      esac
      _word=$(gemini_guard_cmd_word "$_stage")
      if [ "$_word" = "curl" ] || { [ "$_whole" = "1" ] && case " $_stage " in *" curl "*) true ;; *) false ;; esac; }; then
        _sawcurl=1
        # Rule 1 -- the response is written to a file instead of printed. No
        # target is acceptable here, because no file is read back.
        _next=""
        for _word in $_stage; do
          if [ -n "$_next" ]; then _next=""; printf 'flag'; return 0; fi
          case "$_word" in
            -O|--remote-name) printf 'remote'; return 0 ;;
            # --remote-name-all writes bodies to local files exactly as -O does.
            # It has to be named BEFORE the generic `--*) continue` arm, which is
            # what let it through: a long option is skipped wholesale there, so
            # the `-*O*` cluster arm below never sees it.
            --remote-name-all) printf 'remote'; return 0 ;;
            -o|--output)      _next=1 ;;
            --output=*)       printf 'flag';  return 0 ;;
            --)               break ;;
            --*)              continue ;;
            -*O*)             printf 'remote'; return 0 ;;
            -*o*)             printf 'flag';   return 0 ;;
          esac
        done
        [ -z "$_next" ] || { printf 'flag'; return 0; }
        _first=0
        continue
      fi
      # Rule 2 -- an ALLOWLIST, not a denylist. Anything downstream of curl
      # that is not `tee` consumes the body before the recorder sees it, and a
      # fixed list of known transformers silently permits every consumer nobody
      # thought to name (`python3 -m json.tool`, `xargs`, `cat`). `tee` is the
      # one pass-through, and -- unlike a file-first sibling -- it earns no
      # follow-on exemption here, because nothing reads the file it writes.
      if [ "$_first" = "0" ] && [ "$_sawcurl" = "1" ] && [ -n "$_word" ] && [ "$_word" != "tee" ]; then
        printf 'pipe'; return 0
      fi
      [ "$_first" = "1" ] && _first=0
    done

    [ "$_sawcurl" = "1" ] || continue
    _target=$(gemini_guard_redirect_kind "$_seg")
    [ -n "$_target" ] && { printf '%s' "$_target"; return 0; }
  done < <(printf '%s' "$_segs")

  return 0
}

# (W3284) Sets STRIDE_ROUTE_ENDPOINT=complete and STRIDE_ROUTE_TASK_ID when
# command $1 completes a task: the id in its URL, or the cached one when the URL
# spells it $TASK_ID. Anything else sets nothing.
gemini_route_completion() {
  local _cmd="${1:-}" _out _tid _seg
  STRIDE_ROUTE_ENDPOINT=""
  STRIDE_ROUTE_TASK_ID=""
  case "$_cmd" in
    */api/tasks/*/mark_reviewed*) return 0 ;;
    */api/tasks/*/complete*) : ;;
    *) return 0 ;;
  esac
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  case "$_tid" in '' | *[!0-9]*) return 0 ;; esac
  _seg=${_cmd#*/api/tasks/}
  _seg=${_seg%%/*}
  case "$_seg" in
    '$TASK_ID' | '${TASK_ID}' | '"$TASK_ID"' | '"${TASK_ID}"') : ;;
    '' | *[!0-9]*) return 0 ;;
    *) _tid=$_seg ;;
  esac
  STRIDE_ROUTE_ENDPOINT=complete
  STRIDE_ROUTE_TASK_ID=$_tid
}

# (W3333, a port of stride W3273 by way of stride-codex W3331 and stride-copilot
# W3332) Complete started and the skipped events, posted once ## after_doing has
# passed on a completion call: the post must reach the server while the claim
# is still held (a task with no review is Done once the call succeeds, and a
# later post is answered 409). $1 is the command. The documented completion URL
# carries its task id in a shell variable ($TASK_ID), so the id comes from the
# env cache when the segment is that variable; a literal numeric id must match
# the cache (stride_step_post refuses any other), and any other segment (an
# identifier such as W47, another variable) sends nothing, as the porting
# guide's section 23 says. The skipped events come from
# .stride/.outcomes-<stem>.json, the file the completing skill merges into the
# body as $oc[0]: its workflow_steps are the ones sent. The stem is the cached
# TASK_IDENTIFIER when it is a 1-64 character [A-Za-z0-9_-] token, else the
# numeric id. A symlinked .stride/ or file sends complete started alone. Never
# fails, prints nothing, and is bounded by the step post's 2-second limit.
gemini_step_post_complete() {
  local _tid _ident="" _oc="" _stem _f
  gemini_route_completion "${1:-}"
  [ -n "$STRIDE_ROUTE_TASK_ID" ] || return 0
  _tid=$STRIDE_ROUTE_TASK_ID
  _ident="${TASK_IDENTIFIER:-}"
  case "$_ident" in '' | *[!A-Za-z0-9_-]*) _ident="" ;; esac
  [ "${#_ident}" -le 64 ] || _ident=""
  if [ -d "$PROJECT_DIR/.stride" ] && [ ! -L "$PROJECT_DIR/.stride" ]; then
    for _stem in "$_ident" "$_tid"; do
      [ -n "$_stem" ] || continue
      _f="$PROJECT_DIR/.stride/.outcomes-$_stem.json"
      if [ -f "$_f" ] && [ ! -L "$_f" ]; then
        _oc=$_f
        break
      fi
    done
  fi
  stride_step_post_complete "$_tid" "$_oc"
  return 0
}

# Emit the refusal and stop the call. Both documented BeforeTool forms, for the
# reason given in the header: the stdout document AND exit 2 with the same text
# on stderr.
gemini_guard_refuse() {
  local _kind="$1" _msg _doc
  case "$_kind" in
    flag)
      _msg='Refused by Gemini BeforeTool deny: this writes the Stride response to a file with -o/--output, so it never reaches stdout. This port reads a response off the tool stdout and nowhere else -- there is no canonical response file here to fall back to -- so hiding it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, none of it with an error. Let the body print.'
      ;;
    remote)
      _msg='Refused by Gemini BeforeTool deny: -O/--remote-name writes the Stride response to a local file named after the URL, so it never reaches stdout. This port reads a response off the tool stdout and nowhere else -- there is no canonical response file here to fall back to -- so hiding it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, none of it with an error. Let the body print.'
      ;;
    pipe)
      _msg='Refused by Gemini BeforeTool deny: piping the Stride response into another command consumes it before this hook reads it. This port reads a response off the tool stdout and nowhere else, so a consumer leaves nothing behind: no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, silently. tee is the only pipe permitted here, because it passes stdout through unchanged; every other command is refused rather than matched against a list of known ones. To inspect a field, let the body print and read it from the response you already have.'
      ;;
    redirect)
      _msg='Refused by Gemini BeforeTool deny: this redirect takes the Stride response off stdout. This port reads a response off the tool stdout and nowhere else, so redirecting it means no loop state is recorded, the AfterAgent gate cannot see that the task was completed, and changed_files lands empty, with no error anywhere. A stderr-only redirect (2>, 2>>, 2>&1) is fine and is NOT refused, because it leaves the body where this hook reads it. Let the body print.'
      ;;
    noawk)
      _msg='Refused by Gemini BeforeTool deny: this hook needs awk to tell a Stride API call that hides its response from one that does not, and awk is not available here, so it cannot judge this command either way. It refuses rather than guesses, because this port reads a response off a run_shell_command call'"'"'s stdout and nowhere else -- a wrong guess in the other direction records no loop state and loses the task silently. Install awk, or set the command aside until it is available; nothing about the command itself is wrong.'
      ;;
    *) return 0 ;;
  esac

  if [ "${HAS_JQ:-false}" = "true" ]; then
    _doc=$(printf '%s' "$_msg" | jq -Rsc '{decision:"deny",reason:.}' 2>/dev/null) || _doc=""
  fi
  if [ -z "${_doc:-}" ]; then
    _doc="{\"decision\":\"deny\",\"reason\":\"${_msg//\"/\\\"}\"}"
  fi
  printf '%s\n' "$_doc"
  printf '%s\n' "$_msg" >&2
  exit 2
}

# Exit early if no phase argument or no .stride.md. Placed AFTER the
# capture_changed_files, finalize_after_doing, run_stride_section,
# response_has_after_goal, and hook-env forwarding definitions so tests can
# source this script to use the functions in isolation.
if [ -z "$PHASE" ]; then
  return 0 2>/dev/null || exit 0
fi
if [ ! -f "$STRIDE_MD" ]; then
  return 0 2>/dev/null || exit 0
fi

# Read Gemini CLI hook input from stdin
INPUT=$(cat)

# Detect jq availability once
HAS_JQ=false
command -v jq > /dev/null 2>&1 && HAS_JQ=true

# Extract the Bash command from hook JSON
# Try jq first, fall back to pure bash for environments without jq
if [ "$HAS_JQ" = "true" ]; then
  COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
else
  # Pure bash JSON extraction: find "command" : "value"
  _tmp="${INPUT#*\"command\"}"
  # If the expansion didn't change, the key wasn't found
  if [ "$_tmp" = "$INPUT" ]; then
    COMMAND=""
  else
    _tmp="${_tmp#*:}"
    _tmp="${_tmp#*\"}"
    COMMAND="${_tmp%%\"*}"
  fi
fi

[ -n "$COMMAND" ] || exit 0

# (W3264) Before either phase's guard, so both pre and post refresh the key.
write_session_key

# --- The stdout-preservation guard (W2183) --------------------------------
# BEFORE the routing case, deliberately: routing maps only `pre` + /complete to
# a hook name, so a claim or mark_reviewed curl exits at the `[ -n "$HOOK_NAME" ]`
# gate below and would escape a guard placed after it -- yet both of those
# responses are exactly what the recorder needs.
#
# STDOUT DISCIPLINE: Gemini parses this phase's stdout as one control document.
# The guard writes to fd 1 exactly once, inside the refusal branch, and exits
# immediately -- control never reaches routing, so it cannot collide with
# anything the `pre` path emits later. On the permit path it writes NOTHING.
if [ "$PHASE" = "pre" ]; then
  # Pathname expansion off for the whole scan: word splitting is wanted, but a
  # glob surviving quote blanking must not be expanded against whatever
  # directory the hook happens to run in. A guard's verdict may not depend on
  # the contents of a directory.
  set -f
  _gemini_guard_hit=$(gemini_guard_reason "$COMMAND")
  set +f
  [ -n "$_gemini_guard_hit" ] && gemini_guard_refuse "$_gemini_guard_hit"
fi

# --- Determine which Stride hook to run ---
# Routing:
#   post + /api/tasks/claim        → before_doing
#   pre  + /api/tasks/:id/complete → after_doing  (blocks completion if it fails)
#   post + /api/tasks/:id/complete → before_review
#   post + /api/tasks/:id/mark_reviewed → after_review

HOOK_NAME=""

# (D516) Whether a command only READS text that names the claim endpoint, such
# as a search of the docs. Routed as a claim, it took the held claim's id out of
# the env cache, and now it would also warn about a claim that was never made.
# True only when every command in it is a reader from the list. Quotes are not
# parsed: a separator inside them only makes more pieces to check. A
# parenthesis, a brace or a backtick can run a command inside a reader's own
# arguments, so with one, as with anything else unsure, it is still a claim.
# The twin of Test-ClaimOnlyRead. A subshell: its settings stay in it.
gemini_claim_only_read() (
  set -f
  _nl='
'
  [ "${#1}" -le 4096 ] || exit 1
  case "$1" in *[\(\{\`]* | *'\>'*) exit 1 ;; esac
  # `2>&1` and `&> file` are redirects, not the `&` that ends a command.
  _c=${1//>&/ }
  _c=${_c//&>/ }
  _c=${_c//[;|&]/$_nl}
  while IFS= read -r _s; do
    _s=${_s#"${_s%%[![:space:]]*}"}
    case "${_s%%[[:space:]]*}" in
      '' | cd | echo | grep | egrep | fgrep | rg | ag | git | cat | sed | head | tail | less | wc | sort | ls | Get-Content | Select-String) ;;
      *) exit 1 ;;
    esac
  done <<< "$_c"
  exit 0
)

case "$PHASE" in
  post)
    case "$COMMAND" in
      */api/tasks/claim*)          gemini_claim_only_read "$COMMAND" || HOOK_NAME="before_doing" ;;
      */api/tasks/*/mark_reviewed*) HOOK_NAME="after_review" ;;
      */api/tasks/*/complete*)      HOOK_NAME="before_review" ;;
    esac
    ;;
  pre)
    case "$COMMAND" in
      */api/tasks/*/complete*) HOOK_NAME="after_doing" ;;
    esac
    ;;
esac

# Not a Stride API call — exit cleanly
[ -n "$HOOK_NAME" ] || exit 0

# --- Environment variable caching ---
# After a successful claim (before_doing), extract task metadata from the API
# response and cache it. All subsequent hooks load the cache so .stride.md
# commands can reference $TASK_IDENTIFIER, $TASK_TITLE, etc.

# (W2524) Assigned unconditionally, so a value inherited from the environment
# can never stand in for a proven claim and trigger the attachment download.
ATTACHMENT_TASK_JSON=""

# (W3333, a port of stride W3273) The task:claim pair a claim proved, for the
# claim finished step event. Reset here, so a value inherited from the
# environment can never post one.
_step_tid=""
_step_cid=""
CLAIM_WARNING_DUE=false
CLAIM_PROVEN=false

# (D516) First take the claim reply out of whatever else the command printed, so
# every reader below, the server's hook env included, sees that reply alone.
if [ "$PHASE" = "post" ] && [ "$HOOK_NAME" = "before_doing" ]; then
  normalize_claim_output
fi

if [ "$HOOK_NAME" = "before_doing" ]; then
  # (D142) This block refreshes IDENTITY only. TASK_BASE_REF is deliberately
  # NOT written here: the ## before_doing section has not run yet, and its
  # `git pull` moves HEAD — a base captured now would anchor the diff at the
  # PRE-pull commit and span another clone's pulled work (D132/W1678).
  # finalize_before_doing writes the base (and the dirty baseline) after the
  # section finishes.
  RESPONSE=""
  TASK_JSON=""
  INNER=""
  # (W2463) Set when TASK_JSON came from the persisted-output file (Shape 4).
  _task_from_persisted=""
  # (W3252, port of stride W3188) The root object of THIS call's own response
  # (shapes 1-3), where the claim's claim_id sits beside `data` and `hook`.
  # Shape 4 never sets it. A persisted reply that can be read is moved into
  # stdout before this block (D516, CLAIM_FROM_FILE) and arrives as Shape 1, so
  # it keeps its claim id: the file is this call's own output.
  _claim_src=""
  _claim_id=""

  if [ "$HAS_JQ" = "true" ]; then
  RESPONSE=$(echo "$INPUT" | jq -r '.tool_response // ""' 2>/dev/null || echo "")

  if [ -n "$RESPONSE" ]; then
    # tool_response may come in several shapes depending on the host:
    #   1. {"stdout": "<api-json-string>", ...} — Bash-tool wrapper (Claude Code)
    #   2. "<api-json-string>" — legacy harnesses that stringify the body
    #   3. {"data": {...}} or {"id": ...} — raw API JSON object
    # then a persisted-output file fallback for oversized responses.

    # Shape 1: wrapper object with .stdout key — peel and parse inner
    if echo "$RESPONSE" | jq -e 'type == "object" and has("stdout")' > /dev/null 2>&1; then
      INNER=$(echo "$RESPONSE" | jq -r '.stdout // ""' 2>/dev/null)
      if [ -n "$INNER" ] && echo "$INNER" | jq -e '.data.id' > /dev/null 2>&1; then
        TASK_JSON=$(echo "$INNER" | jq -c '.data' 2>/dev/null)
        _claim_src="$INNER"
      elif [ -n "$INNER" ] && echo "$INNER" | jq -e '.id' > /dev/null 2>&1; then
        TASK_JSON="$INNER"
        _claim_src="$INNER"
      fi
    fi

    # Shapes 2 and 3: response itself is the API JSON
    if [ -z "$TASK_JSON" ] && echo "$RESPONSE" | jq -e '.data.id' > /dev/null 2>&1; then
      TASK_JSON=$(echo "$RESPONSE" | jq -c '.data' 2>/dev/null)
      _claim_src="$RESPONSE"
    elif [ -z "$TASK_JSON" ] && echo "$RESPONSE" | jq -e '.id' > /dev/null 2>&1; then
      TASK_JSON="$RESPONSE"
      _claim_src="$RESPONSE"
    fi

    # Shape 4: persisted-output file fallback (W1086). When the claim response
    # is large (e.g. a task already carrying a previous attempt's changed_files
    # snapshot), the host writes the tool output to a file and leaves only a
    # notice — "Full output saved to: <absolute path>" — in stdout. Recover the
    # API JSON by reading that file. The path is harness-controlled, so we
    # require it to be an existing regular file and parse it with jq only —
    # never source, eval, execute, or write to it.
    if [ -z "$TASK_JSON" ]; then
      _notice="$INNER"
      [ -z "$_notice" ] && _notice="$RESPONSE"
      if printf '%s' "$_notice" | grep -qi 'saved to'; then
        # Keep the path from its first "/" to end of the notice line so a path
        # containing spaces survives; tolerate the notice wrapping it in quotes.
        _persist_line=$(printf '%s\n' "$_notice" | grep -i 'saved to' | head -1)
        _persist_path="/${_persist_line#*/}"
        _persist_path="${_persist_path%\"}"
        if [ -n "$_persist_line" ] && [ -f "$_persist_path" ]; then
          _persist_json=$(cat "$_persist_path" 2>/dev/null || echo "")
          if [ -n "$_persist_json" ] && echo "$_persist_json" | jq -e '.data.id' > /dev/null 2>&1; then
            TASK_JSON=$(echo "$_persist_json" | jq -c '.data' 2>/dev/null)
          elif [ -n "$_persist_json" ] && echo "$_persist_json" | jq -e '.id' > /dev/null 2>&1; then
            TASK_JSON="$_persist_json"
          fi
          [ -n "$TASK_JSON" ] && _task_from_persisted=1
        fi
      fi
    fi
  fi

  fi

  if [ -n "$TASK_JSON" ]; then
    # (W2463) The claimed task file, written only when this response is proven
    # to belong to the claim this command made (see claim_identity_proven). A
    # persisted-output response must also match an identifier the command
    # named, because that file's path was read out of response text. The
    # identity check is this port's counterpart of stride's D226 gate.
    _task_file_need=""
    if [ -n "$_task_from_persisted" ] || [ "$CLAIM_FROM_FILE" = "true" ]; then
      _task_file_need="require"
    fi
    # (W3252, port of stride W3188) The claim's claim_id, kept as TASK_CLAIM_ID
    # for the heartbeat. Taken only from THIS call's own response, and only once
    # the gate below has proved that response is the task TASK_ID will name, so
    # the cached pair can never be one task's id with another claim's id. An
    # older server sends none, and then no key is written and no heartbeat goes
    # out.
    if printf '%s' "$COMMAND" | claim_identity_proven "$TASK_JSON" "$_task_file_need"; then
      CLAIM_PROVEN=true
      write_task_file "$TASK_JSON" > /dev/null
      _claim_id=$(printf '%s' "$_claim_src" | jq -r 'if (type == "object") and ((.claim_id | type) == "number") and .claim_id > 0 and ((.claim_id | floor) == .claim_id) then (.claim_id | tostring) else empty end' 2>/dev/null || true)
      case "$_claim_id" in '' | *[!0-9]*) _claim_id="" ;; esac
      # At most 18 digits, as in the PowerShell twin.
      [ "${#_claim_id}" -le 18 ] || _claim_id=""
      # (W3333) Only this proven branch sets the pair the step event names.
      if [ -n "$_claim_id" ]; then
        _step_tid=$(printf '%s' "$TASK_JSON" | jq -r 'if (.id | type) == "number" then (.id | tostring) else empty end' 2>/dev/null || true)
        case "$_step_tid" in '' | *[!0-9]*) _step_tid="" ;; *) _step_cid=$_claim_id ;; esac
      fi
      # (W2524) The attachment list is read from this same proven object, and
      # only here: a claim whose response is not proven downloads nothing.
      ATTACHMENT_TASK_JSON="$TASK_JSON"
    else
      # (D516) Any other kind gets the claim warning below, which also names the
      # task file: one line for one cause.
      case "$CLAIM_OUTPUT_KIND" in
        reply-old | refused) printf 'stride-hook: the claim response is not proven to be the task this claim asked for; not writing the task file\n' >&2 ;;
      esac
    fi

    # Identity lines ONLY — no TASK_BASE_REF / TASK_BASE_REF_TRUSTED
    # (finalize_before_doing writes those post-section); overwriting the whole
    # cache here also strips any inherited base/trust marker.
    # Every value goes through sq_escape: the title is task-author text, and a
    # quote in it would otherwise end the value early. The cache is read back as
    # data, never run.
    STRIDE_CLAIM_CACHE=$({
      echo "TASK_ID=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.id // empty')")"
      echo "TASK_IDENTIFIER=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.identifier // empty')")"
      echo "TASK_TITLE=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.title // empty')")"
      echo "TASK_STATUS=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.status // empty')")"
      echo "TASK_COMPLEXITY=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.complexity // empty')")"
      echo "TASK_PRIORITY=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.priority // empty')")"
      if [ -n "$_claim_id" ]; then
        echo "TASK_CLAIM_ID=$(sq_escape "$_claim_id")"
      fi
    })
    if stride_dir_ok; then
      printf '%s\n' "$STRIDE_CLAIM_CACHE" | stride_state_write "$ENV_CACHE" || true
      STRIDE_CLAIM_CACHE=""
    else
      # The claim's own commands still get its values, from this text.
      printf 'stride-hook: .stride is a link or not a folder, so it is not used and nothing is recorded\n' >&2
    fi
  elif [ -f "$ENV_CACHE" ]; then
    # (W1086/D142) No parseable response and no usable persisted file: keep the
    # existing TASK_ identity lines (a later completion can still recover
    # TASK_ID) but STRIP the inherited TASK_BASE_REF (and its trust marker) NOW
    # — even if this process dies before finalize_before_doing rewrites it, a
    # base from a previous task or session must never survive a claim.
    _preserved=$(grep -v -e '^TASK_BASE_REF=' -e '^TASK_BASE_REF_TRUSTED=' -e '^TASK_CLAIM_ID=' "$ENV_CACHE" 2>/dev/null || true)
    if [ -n "$_preserved" ]; then
      printf '%s\n' "$_preserved" | stride_state_write "$ENV_CACHE" || true
    else
      rm -f "$ENV_CACHE" 2>/dev/null || true
    fi
  fi

  # (D516) Say so when this claim ends without its id: nothing else shows it.
  if claim_id_was_lost "$_claim_id"; then CLAIM_WARNING_DUE=true; fi

  # A claim always opens a new task window: clear the previous task's snapshot,
  # upload state (W1094 — a stale 2xx would suppress the before_review self-heal
  # retry), and dirty baseline unconditionally. The dirty baseline is re-recorded
  # by finalize_before_doing against the post-pull tree.
  rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-diff-upload-state" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-dirty-baseline" 2>/dev/null || true

  # (W2144) The completion record belongs to the task window too, and the clear
  # is UNCONDITIONAL - it runs on a failed claim, an empty-queue claim and an
  # unparsable claim body alike. The most common failed claim is against an
  # empty Ready queue, which is how essentially every session ends; a record
  # preserved there is byte-identical to one left by an agent that completed
  # and never claimed again, yet a gate must refuse in the second case and must
  # not in the first, and none of the four keys can tell them apart. That is
  # the same false gate this file exists to avoid, reached through the
  # failed-claim branch instead. An over-eager clear costs only a missed gate,
  # and missed is the safe side.
  #
  # The removal is best-effort but NOT silent, unlike the three siblings above:
  # their staleness is benign, whereas a stale loop state is the one direction
  # this design calls dangerous.
  if [ -e "$LOOP_STATE_FILE" ]; then
    rm -f "$LOOP_STATE_FILE" 2>/dev/null || true
    if [ -e "$LOOP_STATE_FILE" ]; then
      printf 'stride-hook: could not clear the loop state at %s; a stale completion record remains\n' \
        "$LOOP_STATE_FILE" >&2
    fi
  fi
fi

# Load cached env vars if available (all hooks benefit from this)
if [ -n "${STRIDE_CLAIM_CACHE:-}" ]; then
  load_env_cache "$STRIDE_CLAIM_CACHE"
elif [ -f "$ENV_CACHE" ]; then
  # (D603) Only the known names, and each value as data: see
  # filter_cache_records and load_env_cache. A broken cache loads nothing.
  load_env_cache
fi

# (W1519) Forward the server-supplied hook env for the routed hook. The
# response's hook entry (singular `.hook` on claim, `.hooks[]` on complete/
# mark_reviewed) carries the authoritative env block. Applied AFTER the cache
# load so server-supplied keys (e.g. TASK_DESCRIPTION, TASK_NEEDS_REVIEW,
# BOARD_*/COLUMN_*/AGENT_NAME on a before_doing claim response) override stale
# cached values; keys the server does not supply keep their cached values.
# The pre phase has no tool_response yet, so this is post-only.
RESPONSE_PAYLOAD=""
AFTER_GOAL_ROUTED=false
if [ "$PHASE" = "post" ]; then
  RESPONSE_PAYLOAD=$(extract_response_payload "$INPUT")
  # A claim reply the identity gate refused sets nothing here either (D516).
  if [ "$HOOK_NAME" != "before_doing" ] || [ "$CLAIM_PROVEN" = "true" ]; then
    apply_env_lines "$(extract_hook_env "$RESPONSE_PAYLOAD" "$HOOK_NAME")"
  fi
fi

# (W1094) Verify-and-retry the changed_files upload before the primary
# before_review section runs — fresh AfterTool budget; TASK_ID and
# TASK_BASE_REF are in scope from the env cache. Self-gates on
# HOOK_NAME=before_review; best-effort, never fails the hook.
self_heal_changed_files_upload || true

# (W3284) Which task this completion names, for the after_doing and
# before_review hook outcomes.
gemini_route_completion "$COMMAND" || true

# (W2144) Record the loop state for a successful completion. Self-gates on
# HOOK_NAME=before_review and is best-effort: a failure to record is logged to
# stderr and swallowed, never fatal to the completion. Placed BEFORE the
# primary section runs because the record is built only from $INPUT and
# $RESPONSE_PAYLOAD - nothing the section produces - so a before_review section
# that fails (and exits below) must not cost us the record. The completion
# already succeeded server-side by then; AfterTool cannot un-complete it.
record_loop_state_for_completion || true

# --- Execute the primary hook ---
# run_stride_section emits structured JSON itself and (for after_doing) writes
# the per-file diff snapshot via finalize_after_doing. Failure exits 2 here
# to preserve the existing PreToolUse blocking semantic for after_doing.
# (W3333, a port of stride W3273) A successful claim reports {step: claim,
# state: finished}, posted in the background before the section runs, so a
# slow `git pull` cannot delay it. Only a claim whose own response proved the
# task identity and carried a claim id posts it; the env cache written above
# must name the same pair. Never fatal and never on stdout, which Gemini parses
# as one JSON document.
if [ "$PHASE" = "post" ] && [ "$HOOK_NAME" = "before_doing" ] \
   && [ -n "$_step_tid" ] && [ -n "$_step_cid" ]; then
  stride_step_post_claim "$_step_tid" "$_step_cid" > /dev/null 2>&1 || :
fi

# (D516) A claim that lost its id adds one fixed line for the agent. Stdout is
# one JSON document, so the line joins the section's, held in a file rather than
# in $(...), which would run the section in a subshell. The host reads that JSON
# only when the hook exits 0, so a failed section also puts the line on stderr,
# and so does one there was no file to hold. It never changes the exit code.
_claim_out=""
[ "$CLAIM_WARNING_DUE" != "true" ] || _claim_out=$(mktemp 2>/dev/null) || _claim_out=""
if [ -n "$_claim_out" ]; then
  run_stride_section "$HOOK_NAME" > "$_claim_out"
  PRIMARY_RC=$?
  printf '%s\n' "$(add_claim_warning_json "$(cat "$_claim_out" 2>/dev/null)")"
  rm -f "$_claim_out" 2>/dev/null || true
else
  run_stride_section "$HOOK_NAME"
  PRIMARY_RC=$?
fi
if [ "$CLAIM_WARNING_DUE" = "true" ] && { [ "$PRIMARY_RC" -ne 0 ] || [ -z "$_claim_out" ]; }; then
  printf 'stride-hook: %s\n' "$STRIDE_CLAIM_WARNING" >&2
fi

# (D142) Capture TASK_BASE_REF only now — AFTER ## before_doing ran its
# `git pull` / branch checkout — so the base is the post-pull branch point.
# Runs even when the section failed: the claim already succeeded (AfterTool
# cannot veto it) and a partially-run section still leaves HEAD more accurate
# than the pre-pull value. No-op for every other hook route.
finalize_before_doing

# (W2524) Download the claimed task's attachments only NOW, after the
# ## before_doing section has finished, so a slow download can neither shrink
# that section's budget nor change its blocking result; and whatever the
# section returned, because AfterTool cannot veto a claim that already
# succeeded. Only a claim whose own response proved the task identity
# (ATTACHMENT_TASK_JSON, set beside write_task_file) downloads. Stdout is
# discarded because Gemini parses this hook's stdout as one JSON document; the
# summary goes to stderr.
if [ "$PHASE" = "post" ] && [ "$HOOK_NAME" = "before_doing" ] \
   && [ -n "${ATTACHMENT_TASK_JSON:-}" ]; then
  download_task_attachments "$ATTACHMENT_TASK_JSON" > /dev/null || true
fi

if [ "$PRIMARY_RC" -ne 0 ]; then
  exit "$PRIMARY_RC"
fi

# (W3333, a port of stride W3273) after_doing passed, so the completion goes
# out next: complete started and the skipped events, in the foreground, so they
# reach the server while the claim is still held. Never fatal, never on stdout.
if [ "$PHASE" = "pre" ] && [ "$HOOK_NAME" = "after_doing" ]; then
  gemini_step_post_complete "$COMMAND" > /dev/null 2>&1 || :
fi

# --- After-goal routing (W783 / mirrors stride v1.17.1 W504) ---
# When the server bundles an `after_goal` entry in the response of /complete
# or /mark_reviewed, run the local `## after_goal` section as a blocking
# hook. Missing `## after_goal` in .stride.md is a clean no-op. Non-zero
# exits surface via the same structured JSON shape as the primary hook;
# we do NOT propagate as a non-zero script exit because the primary curl
# already succeeded — failure is captured in stdout for the agent to
# forward via PATCH /api/tasks/:goal_id/after_goal.
if [ "$PHASE" = "post" ]; then
  case "$COMMAND" in
    */api/tasks/*/complete*|*/api/tasks/*/mark_reviewed*)
      if response_has_after_goal "$INPUT"; then
        AFTER_GOAL_ROUTED=true
        # (W1519) Export GOAL_* (server-supplied, with the parent-id fallback
        # for GOAL_ID) before the section runs. The section observes
        # HOOK_NAME=after_goal per the documented contract; the routed value
        # is restored afterwards because the cleanup gate below keys on it.
        export_after_goal_env "$RESPONSE_PAYLOAD"
        _routed_hook_name="$HOOK_NAME"
        export HOOK_NAME="after_goal"
        run_stride_section "after_goal" || true
        HOOK_NAME="$_routed_hook_name"
      fi
      ;;
  esac
fi

# Clean up env cache and changed-files snapshot after the final hook in the
# lifecycle so the next task starts from a clean slate.
if [ "$HOOK_NAME" = "after_review" ]; then
  # (W1519) Keep the env cache when after_goal rode this response — the agent
  # still needs GOAL_ID from it for the follow-up
  # PATCH /api/tasks/:goal_id/after_goal. The next claim rewrites the cache.
  if [ "$AFTER_GOAL_ROUTED" != "true" ]; then
    rm -f "$ENV_CACHE" 2>/dev/null || true
  fi
  rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-diff-upload-state" 2>/dev/null || true
  # (W1457) Clear the claim-time dirty baseline alongside the other artifacts.
  rm -f "$PROJECT_DIR/.stride-dirty-baseline" 2>/dev/null || true
fi

exit 0
