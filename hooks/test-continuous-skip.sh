#!/usr/bin/env bash
# test-continuous-skip.sh — tests for stride-skip-list.sh / .ps1 and the skip
# list in stride-wait.sh / .ps1 (W3328, a port of stride W3323 and W3324).
#
# Each helper case runs the helper in a fresh temp project and asserts its
# stdout, its exit code and what it left in .stride/.session-skip. The suite
# runs against the bash helper and, when pwsh is on PATH, against the
# PowerShell twin, so both are held to one contract. The clock is fixed with
# STRIDE_SKIP_NOW wherever a case depends on it.
#
# The wait cases run stride-wait.sh (and stride-wait.ps1 when pwsh is on PATH)
# against one python3 HTTP stub on 127.0.0.1, which answers each request from a
# scripted list (`<code> <body>` per line; the last line repeats) and logs the
# path it saw, so the exclude= each script sends is visible.
#
# Run: bash hooks/test-continuous-skip.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKIP_SH="$SCRIPT_DIR/stride-skip-list.sh"
SKIP_PS1="$SCRIPT_DIR/stride-skip-list.ps1"
CONT_SH="$SCRIPT_DIR/stride-continuous.sh"
CONT_PS1="$SCRIPT_DIR/stride-continuous.ps1"
WAIT_SH="$SCRIPT_DIR/stride-wait.sh"
WAIT_PS1="$SCRIPT_DIR/stride-wait.ps1"
CONT_DOC="$SCRIPT_DIR/../skills/stride-workflow/optional-continuous-mode.md"
README_DOC="$SCRIPT_DIR/../README.md"

if [ ! -x "$SKIP_SH" ]; then
  echo "FATAL: $SKIP_SH is not executable" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "FATAL: python3 is needed for the wait cases' HTTP stub" >&2
  exit 1
fi
HAVE_PWSH=0
command -v pwsh >/dev/null 2>&1 && HAVE_PWSH=1

# Hermetic: nothing inherited may steer the script under test.
unset GEMINI_SESSION_ID GEMINI_PROJECT_DIR CLAUDE_SESSION_ID CLAUDE_PROJECT_DIR STRIDE_SKIP_NOW STRIDE_CONTINUOUS \
  STRIDE_WAIT_WINDOW_S STRIDE_WAIT_INTERVAL_S STRIDE_WAIT_JITTER_S STRIDE_WAIT_MAX_TIME_S \
  STRIDE_WAIT_LONG_POLL_S STRIDE_WAIT_NO_JQ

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

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-continuous-skip.XXXXXX")
STUB_PID=''
cleanup() {
  if [ -n "$STUB_PID" ]; then
    kill "$STUB_PID" 2>/dev/null
    wait "$STUB_PID" 2>/dev/null
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

USAGE='usage: stride-skip-list.sh add <IDENTIFIER> <reason> [+seconds|epoch] | list | exclude | clear'
NOW=1800000000
TAB=$(printf '\t')

new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  SKIPF="$PROJ/.stride/.session-skip"
}

# run_skip <session-id|-> <args...> — runs the implementation under test with
# the clock at $NOW (or $T_NOW); sets OUT and RC.
run_skip() {
  local sid="$1"; shift
  local envs=(GEMINI_PROJECT_DIR="$PROJ" STRIDE_SKIP_NOW="${T_NOW:-$NOW}")
  [ "$sid" = "-" ] || envs+=(GEMINI_SESSION_ID="$sid")
  if [ "$IMPL" = ps1 ]; then
    OUT=$(env "${envs[@]}" pwsh -NoProfile -File "$SKIP_PS1" "$@" 2>/dev/null)
  else
    OUT=$(env "${envs[@]}" bash "$SKIP_SH" "$@" 2>/dev/null)
  fi
  RC=$?
}

# line <sid> <ID> <reason> <recheck> <added> — one hand-written entry.
line() { printf '%s\t%s\t%s\t%s\t%s\n' "$@" >> "$SKIPF"; }

run_suite() {
  local tag="$IMPL"

  # --- "add records identifier, reason and recheck time" -------------------
  new_project
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add records identifier, reason and recheck time: stdout" "added" "$OUT"
  assert_eq "[$tag] add: exit" 0 "$RC"
  assert_eq "[$tag] add: one five-field line" "sess-A${TAB}W21${TAB}failed${TAB}0${TAB}$NOW" "$(cat "$SKIPF")"
  assert_eq "[$tag] add: list shows it" "W21 failed 0" "$(run_skip sess-A list; printf '%s' "$OUT")"
  run_skip sess-A add W22 hook_blocked +600
  assert_eq "[$tag] add: +600 is stored as now+600" "W22 hook_blocked $((NOW + 600))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add W23 waiting_external
  assert_eq "[$tag] add: waiting_external defaults to +3600" "W23 waiting_external $((NOW + 3600))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add W24 claim_blocked
  assert_eq "[$tag] add: claim_blocked defaults to +900" "W24 claim_blocked $((NOW + 900))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add w25 review_blocked "$((NOW + 100))"
  assert_eq "[$tag] add: lower case is stored upper case, an absolute epoch kept" "W25 review_blocked $((NOW + 100))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  if [ "$IMPL" = sh ]; then
    assert_eq "[$tag] add: the file is private" "600" "$(stat -f '%Lp' "$SKIPF" 2>/dev/null || stat -c '%a' "$SKIPF")"
  fi
  local before bad
  before=$(cat "$SKIPF")
  for bad in "W2;rm" "W1&x=1" "W1,W2" "W" "123" "W12345678901" "ABCDEFGHIJK1" "W 1" ""; do
    run_skip sess-A add "$bad" failed
    assert_eq "[$tag] add refuses identifier <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  # Under a UTF-8 locale bash's [A-Za-z] matches by collation (W3328): a
  # non-ASCII letter must still be refused, as the server's exclude rule does.
  for bad in "$(printf 'W\xC3\x9F9')" "$(printf '\xC3\x891')" "$(printf '\xEF\xBC\xB71')" "$(printf 'W\xC4\xB11')" "$(printf '\xC5\xBF1')"; do
    LC_ALL=en_US.UTF-8 run_skip sess-A add "$bad" failed
    assert_eq "[$tag] add refuses a non-ASCII identifier under a UTF-8 locale" "$USAGE|2" "$OUT|$RC"
  done
  for bad in "pwned" "FAILED" "dirty_tree" "fai$(printf '\xC2\xAD')led" ""; do
    run_skip sess-A add W30 "$bad"
    assert_eq "[$tag] add refuses reason <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  for bad in "+0" "+abc" "+86401" "-5" "$((NOW - 1))" "$NOW" "$((NOW + 86401))" "soon" "$(printf '\xC2\xAD0')" "$(printf '0\xE2\x80\x8B')"; do
    run_skip sess-A add W30 failed "$bad"
    assert_eq "[$tag] add refuses recheck <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  run_skip sess-A add W30
  assert_eq "[$tag] add refuses too few arguments" "$USAGE|2" "$OUT|$RC"
  run_skip sess-A add W30 failed +5 extra
  assert_eq "[$tag] add refuses too many arguments" "$USAGE|2" "$OUT|$RC"
  for bad in "" "bogus" "list x" "exclude x" "clear x"; do
    # shellcheck disable=SC2086
    run_skip sess-A $bad
    assert_eq "[$tag] bad arguments <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  assert_eq "[$tag] refused calls leave the file unchanged" "$before" "$(cat "$SKIPF")"

  # --- without a project-dir variable the helper uses the working directory ------
  # This port has no .stride.md walk: the helper takes its root as
  # stride-continuous.sh and stride-wait.sh do, so all three agree on one
  # .stride/ whichever directory the call runs from.
  new_project
  : > "$PROJ/.stride.md"
  mkdir -p "$PROJ/sub"
  if [ "$IMPL" = ps1 ]; then
    (cd "$PROJ/sub" && env GEMINI_SESSION_ID=sess-A STRIDE_SKIP_NOW="$NOW" pwsh -NoProfile -File "$SKIP_PS1" add W21 failed >/dev/null 2>&1)
    (cd "$PROJ/sub" && env GEMINI_SESSION_ID=sess-A pwsh -NoProfile -File "$CONT_PS1" on words >/dev/null 2>&1)
  else
    (cd "$PROJ/sub" && env GEMINI_SESSION_ID=sess-A STRIDE_SKIP_NOW="$NOW" bash "$SKIP_SH" add W21 failed >/dev/null 2>&1)
    (cd "$PROJ/sub" && env GEMINI_SESSION_ID=sess-A bash "$CONT_SH" on words >/dev/null 2>&1)
  fi
  assert_eq "[$tag] without a project-dir variable the helper uses the working directory" "W21" "$(cut -f2 "$PROJ/sub/.stride/.session-skip" 2>/dev/null)"
  assert_true "[$tag] the skip list sits beside .continuous-mode (same .stride/)" test -f "$PROJ/sub/.stride/.continuous-mode"
  assert_true "[$tag] no skip file is written at the .stride.md root instead" test ! -e "$SKIPF"

  # --- Gemini's variables come first (W3328) --------------------------------
  # The helper takes its session id and root exactly as stride-continuous.sh
  # does: GEMINI_SESSION_ID, else CLAUDE_SESSION_ID; GEMINI_PROJECT_DIR, else
  # CLAUDE_PROJECT_DIR, else the working directory.
  local gimpl gcont
  if [ "$IMPL" = ps1 ]; then gimpl=(pwsh -NoProfile -File "$SKIP_PS1"); gcont=(pwsh -NoProfile -File "$CONT_PS1")
  else gimpl=(bash "$SKIP_SH"); gcont=(bash "$CONT_SH"); fi
  new_project
  env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=gem-1 CLAUDE_SESSION_ID=cla-1 STRIDE_SKIP_NOW="$NOW" \
    "${gimpl[@]}" add W41 failed >/dev/null 2>&1
  assert_eq "[$tag] GEMINI_SESSION_ID outranks CLAUDE_SESSION_ID" "gem-1" "$(cut -f1 "$SKIPF" 2>/dev/null)"
  OUT=$(env GEMINI_PROJECT_DIR="$PROJ" CLAUDE_SESSION_ID=cla-1 STRIDE_SKIP_NOW="$NOW" "${gimpl[@]}" add W42 failed 2>/dev/null)
  assert_eq "[$tag] CLAUDE_SESSION_ID is the fallback" "cla-1" "$(sed -n 2p "$SKIPF" | cut -f1)"
  env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID='bad id' CLAUDE_SESSION_ID=cla-1 STRIDE_SKIP_NOW="$NOW" \
    "${gimpl[@]}" add W43 failed >/dev/null 2>&1
  assert_eq "[$tag] an invalid GEMINI_SESSION_ID is unknown, as stride-continuous takes it" "unknown" "$(sed -n 3p "$SKIPF" | cut -f1)"
  (cd "$PROJ" && env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=gem-1 CLAUDE_SESSION_ID=cla-1 "${gcont[@]}" on words >/dev/null 2>&1)
  assert_eq "[$tag] the skip list and the mode file carry one session id" \
    "gem-1" "$(jq -r .session_id "$PROJ/.stride/.continuous-mode" 2>/dev/null)"
  local other
  other=$(mktemp -d "$TMP_ROOT/other.XXXXXX")
  env GEMINI_PROJECT_DIR="$PROJ" CLAUDE_PROJECT_DIR="$other" GEMINI_SESSION_ID=gem-1 STRIDE_SKIP_NOW="$NOW" \
    "${gimpl[@]}" add W44 failed >/dev/null 2>&1
  assert_eq "[$tag] GEMINI_PROJECT_DIR outranks CLAUDE_PROJECT_DIR" "W44|absent" \
    "$(tail -n 1 "$SKIPF" | cut -f2)|$([ -e "$other/.stride/.session-skip" ] && echo present || echo absent)"
  env CLAUDE_PROJECT_DIR="$other" GEMINI_SESSION_ID=gem-1 STRIDE_SKIP_NOW="$NOW" \
    "${gimpl[@]}" add W45 failed >/dev/null 2>&1
  assert_eq "[$tag] CLAUDE_PROJECT_DIR is the fallback root" "W45" "$(cut -f2 "$other/.stride/.session-skip" 2>/dev/null)"

  # --- a zero-padded test clock is decimal, never octal ---------------------
  new_project
  if [ "$IMPL" = ps1 ]; then
    (cd "$PROJ" && env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=sess-A STRIDE_SKIP_NOW=01000000000 pwsh -NoProfile -File "$SKIP_PS1" add W31 claim_blocked >/dev/null 2>&1)
  else
    (cd "$PROJ" && env GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID=sess-A STRIDE_SKIP_NOW=01000000000 bash "$SKIP_SH" add W31 claim_blocked >/dev/null 2>&1)
  fi
  assert_eq "[$tag] a zero-padded clock gives a decimal recheck" "1000000900" "$(cut -f4 "$SKIPF" 2>/dev/null)"

  # --- a hand-edited lower-case line is listed in upper case ----------------
  new_project
  mkdir -p "$PROJ/.stride"
  printf 'sess-A\tw21\tfailed\t0\t%s\n' "$NOW" > "$SKIPF"
  run_skip sess-A exclude
  assert_eq "[$tag] exclude prints a lower-case entry in upper case" "W21" "$OUT"

  # --- add reports a failed write as "not added", never as an error ---------
  new_project
  : > "$PROJ/.stride"
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add cannot create .stride/: not added" "not added|0" "$OUT|$RC"
  assert_true "[$tag] add cannot create .stride/: nothing written" test -f "$PROJ/.stride"
  new_project
  mkdir -p "$SKIPF"
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add cannot append to the skip file: not added" "not added|0" "$OUT|$RC"
  assert_true "[$tag] add cannot append: the path is left as it was" test -d "$SKIPF"

  # --- "an entry past its recheck time is dropped" -------------------------
  new_project
  mkdir -p "$PROJ/.stride"
  line sess-A W1 waiting_external $((NOW - 10)) $((NOW - 100))
  line sess-A W2 waiting_external "$NOW" $((NOW - 100))
  line sess-A W3 waiting_external $((NOW + 1)) $((NOW - 100))
  run_skip sess-A exclude
  assert_eq "[$tag] an entry past its recheck time is dropped (recheck == now counts as past)" "W3" "$OUT"
  T_NOW=$((NOW + 1)) run_skip sess-A exclude
  assert_eq "[$tag] the same entry is offered again once its time passes" "" "$OUT"
  assert_eq "[$tag] reads never rewrite the file" 3 "$(wc -l < "$SKIPF" | tr -d ' ')"

  # --- "a malformed line or a non-identifier is ignored" -------------------
  new_project
  mkdir -p "$PROJ/.stride"
  {
    printf 'sess-A\tW1\tfailed\t0\n'
    printf 'sess-A\tW2\tfailed\t0\t%s\textra\n' "$NOW"
    printf '\n'
    printf 'sess-A\tW\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\t123\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW12345678901\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tABCDEFGHIJK1\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW1;x\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW1&x=1\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW3\tpwned\t0\t%s\n' "$NOW"
    printf 'sess-A\tW4\tfailed\tabc\t%s\n' "$NOW"
    printf 'sess-A\tW5\tfailed\t0\t\n'
    printf 'sess-A\tW6\tfailed\t1234567890123\t%s\n' "$NOW"
    printf 'garbage line with no tabs\n'
    printf 'sess-A\tW7\tfailed\t0\t%s\r\n' "$NOW"
    printf 'sess-A\tW8\tabandoned\t0\t%s' "$NOW"
  } > "$SKIPF"
  run_skip sess-A exclude
  assert_eq "[$tag] a malformed line or a non-identifier is ignored" "W7,W8" "$OUT"
  assert_eq "[$tag] malformed lines: exit" 0 "$RC"
  run_skip sess-A list
  assert_eq "[$tag] malformed lines: list shows only the valid entries" "W7 failed 0|W8 abandoned 0" "$(printf '%s' "$OUT" | tr '\n' '|')"

  # --- an explicit recheck of 0: the rest of the session (W3328) -------------
  new_project
  run_skip sess-A add W31 waiting_external 0
  assert_eq "[$tag] add takes an explicit recheck of 0" "added|0" "$OUT|$RC"
  assert_eq "[$tag] recheck 0 is stored as 0" "W31 waiting_external 0" "$(run_skip sess-A list; printf '%s' "$OUT")"

  # --- a non-ASCII identifier in the file is never read (W3328) -------------
  new_project
  mkdir -p "$PROJ/.stride"
  line sess-A "$(printf '\xC3\x891')" failed 0 "$NOW"
  line sess-A W40 failed 0 "$NOW"
  LC_ALL=en_US.UTF-8 run_skip sess-A exclude
  assert_eq "[$tag] a non-ASCII identifier in the file is never excluded" "W40" "$OUT"

  # --- a skip file clear cannot remove prints not cleared (W3328) -----------
  new_project
  run_skip sess-A add W41 failed
  chmod 500 "$PROJ/.stride"
  run_skip sess-A clear
  chmod 700 "$PROJ/.stride"
  assert_eq "[$tag] clear that cannot remove the file prints not cleared" "not cleared|0" "$OUT|$RC"
  # A .session-skip that is a directory is never deleted, and nothing is
  # prompted on stdout (W3328): rm -f refuses it, and so must the ps1 twin.
  new_project
  mkdir -p "$PROJ/.stride/.session-skip"; : > "$PROJ/.stride/.session-skip/keep"
  run_skip sess-A clear <<< $'\n\n'
  assert_eq "[$tag] clear on a directory prints not cleared" "not cleared|0" "$OUT|$RC"
  assert_true "[$tag] clear on a directory leaves it in place" test -f "$PROJ/.stride/.session-skip/keep"
  assert_true "[$tag] Step 0 of continuous mode reads not cleared" \
    grep -q 'If it prints `not cleared`, an earlier session' "$CONT_DOC"
  assert_true "[$tag] a skip that prints not added stops the loop" \
    grep -q 'If it prints `not added`, the task is not excluded' "$CONT_DOC"
  assert_true "[$tag] a stash that leaves a tree dirty stops the loop" \
    grep -q 'If a stash fails, or a tree still has changes, stop rather than go on' "$CONT_DOC"

  # --- "a missing or empty skip file prints nothing" -----------------------
  new_project
  run_skip sess-A list
  assert_eq "[$tag] a missing or empty skip file prints nothing (list, no .stride/)" "|0" "$OUT|$RC"
  run_skip sess-A exclude
  assert_eq "[$tag] missing file: exclude prints nothing" "|0" "$OUT|$RC"
  run_skip sess-A clear
  assert_eq "[$tag] missing file: clear still prints cleared" "cleared|0" "$OUT|$RC"
  mkdir -p "$PROJ/.stride"; : > "$SKIPF"
  run_skip sess-A list
  assert_eq "[$tag] empty file: list prints nothing" "|0" "$OUT|$RC"
  run_skip sess-A exclude
  assert_eq "[$tag] empty file: exclude prints nothing" "|0" "$OUT|$RC"

  # --- "two adds at once keep both entries" --------------------------------
  new_project
  run_skip sess-A add W1 failed &
  run_skip sess-A add W2 failed &
  wait
  run_skip sess-A exclude
  assert_eq "[$tag] two adds at once keep both entries" "2" "$(printf '%s' "$OUT" | tr ',' '\n' | grep -c .)"
  if [ "$IMPL" = sh ]; then
    local i
    for i in $(seq 1 20); do run_skip sess-A add "C$i" failed & done
    wait
    assert_eq "[$tag] twenty adds at once keep twenty whole lines" 22 "$(grep -c "^sess-A${TAB}[A-Z]*[0-9]*${TAB}failed${TAB}0${TAB}[0-9]*\$" "$SKIPF")"
  fi

  # --- "a new session starts with an empty skip list" ----------------------
  new_project
  run_skip sess-A add W1 failed
  run_skip sess-B list
  assert_eq "[$tag] a new session starts with an empty skip list (another session)" "" "$OUT"
  run_skip - list
  assert_eq "[$tag] an unset session id does not read another session's entries" "" "$OUT"
  run_skip - add W2 failed
  run_skip - exclude
  assert_eq "[$tag] two unknown sessions match, which is why Step 0 clears" "W2" "$OUT"
  run_skip sess-A clear
  assert_eq "[$tag] clear: stdout" "cleared" "$OUT"
  assert_true "[$tag] clear removes the file" test ! -e "$SKIPF"
  run_skip sess-A list
  assert_eq "[$tag] after clear the same session's list is empty" "" "$OUT"
  assert_true "[$tag] Step 0 of continuous mode clears the skip list" \
    grep -q 'stride-skip-list.sh" clear' "$CONT_DOC"

  # --- "exclude prints a comma list of live entries" -----------------------
  new_project
  run_skip sess-A add W3 failed
  run_skip sess-A add W1 abandoned
  run_skip sess-A add W3 hook_blocked
  T_NOW=$((NOW - 100)) run_skip sess-A add W9 waiting_external +50
  run_skip sess-A exclude
  assert_eq "[$tag] exclude prints a comma list of live entries" "W1,W3" "$OUT"
  assert_true "[$tag] exclude: one line of identifiers and commas" \
    sh -c "printf '%s\n' '$OUT' | grep -qE '^[A-Z]{1,10}[0-9]{1,10}(,[A-Z]{1,10}[0-9]{1,10})*\$'"
  # --- a UTF-8 byte-order mark on the first line (W3324) --------------------
  # Windows PowerShell 5.1's Out-File writes one; both halves must read past it.
  new_project
  mkdir -p "$PROJ/.stride"
  printf '\xEF\xBB\xBF' > "$SKIPF"
  line sess-A W300 failed 0 "$NOW"
  line sess-A W301 failed 0 "$NOW"
  run_skip sess-A exclude
  assert_eq "[$tag] a byte-order mark on the first line is not part of the session id" "W300,W301" "$OUT"
  # An ignorable character in the session id or the reason is a different
  # value on both halves: PowerShell compares them ordinally, as bash does.
  new_project
  mkdir -p "$PROJ/.stride"
  line "sess-A$(printf '\xE2\x80\x8B')" W310 failed 0 "$NOW"
  line sess-A W311 "fai$(printf '\xC2\xAD')led" 0 "$NOW"
  line sess-A W312 failed 0 "$NOW"
  run_skip sess-A exclude
  assert_eq "[$tag] an ignorable character in the session id or reason is not a match" "W312" "$OUT"
  if [ "$IMPL" = sh ]; then
    new_project
    for i in $(seq 1 55); do run_skip sess-A add "K$i" failed; done
    run_skip sess-A exclude
    assert_eq "[$tag] exclude caps at the server's 50" 50 "$(printf '%s' "$OUT" | tr ',' '\n' | grep -c .)"
    assert_true "[$tag] the cap keeps the most recent entries" sh -c "printf '%s' '$OUT' | grep -q '^K6,K7,.*,K55\$'"
  fi
}

IMPL=sh run_suite
if [ "$HAVE_PWSH" = 1 ]; then
  IMPL=ps1 run_suite
else
  echo "-- pwsh not on PATH: the PowerShell twin was not run"
fi

# --- the README and the mode doc name the same dispositions -----------------
readme_para=$(grep '^- \*\*When a task cannot be finished\.\*\*' "$README_DOC")
cont_table=$(sed -n '/^#### A task the loop cannot finish/,/^### /p' "$CONT_DOC")
for d in failed review_blocked abandoned hook_blocked not_implementable claim_blocked waiting_external; do
  assert_true "README names the skip disposition <$d>" sh -c 'printf "%s" "$1" | grep -q "\`$2\`"' _ "$readme_para" "$d"
  assert_true "optional-continuous-mode.md skips <$d> (its Reason column)" sh -c 'printf "%s" "$1" | grep -q "| \`$2\` | "' _ "$cont_table" "$d"
done
for f in "$CONT_DOC" "$SKIP_SH" "$SKIP_PS1"; do
  assert_true "$(basename "$f") never names the dispatcher-only dirty_tree reason" \
    sh -c '! grep -q dirty_tree "$1"' _ "$f"
done

# --- the wait scripts and the skip list (W3328) ------------------------------
CTL="$TMP_ROOT/ctl"
mkdir -p "$CTL"
cat > "$TMP_ROOT/stub.py" <<'STUBEOF'
import http.server, os, sys
ctl = sys.argv[1]
def path(n): return os.path.join(ctl, n)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        try:
            n = int(open(path('n')).read().strip() or 0)
        except Exception:
            n = 0
        n += 1
        open(path('n'), 'w').write(str(n))
        with open(path('log'), 'a') as f:
            f.write(self.path + '\n')
        lines = [l for l in open(path('responses')).read().split('\n') if l]
        line = lines[n - 1] if n <= len(lines) else lines[-1]
        code, _, body = line.partition(' ')
        data = body.encode()
        self.send_response(int(code))
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(path('port.tmp'), 'w').write(str(srv.server_address[1]))
os.rename(path('port.tmp'), path('port'))
srv.serve_forever()
STUBEOF
: > "$CTL/responses"
python3 -I "$TMP_ROOT/stub.py" "$CTL" >/dev/null 2>&1 &
STUB_PID=$!
for _i in $(seq 1 50); do [ -f "$CTL/port" ] && break; sleep 0.1; done
PORT=$(cat "$CTL/port" 2>/dev/null)
if [ -z "$PORT" ]; then
  fail "the wait cases' HTTP stub did not start"
  echo
  echo "test-continuous-skip.sh: $PASS passed, $FAIL failed"
  exit 1
fi

FAKE_TOKEN='FAKE_skip_wait_token_123'
new_wait_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/wproj.XXXXXX")
  SKIPF="$PROJ/.stride/.session-skip"
  mkdir -p "$PROJ/.stride"
  {
    echo '# Stride API Authentication'
    echo "- **API URL:** \`http://127.0.0.1:$PORT\`"
    echo "- **API Token:** \`$FAKE_TOKEN\`"
  } > "$PROJ/.stride_auth.md"
}
# respond <line>... — the scripted answers; resets the request log and count.
respond() { printf '%s\n' "$@" > "$CTL/responses"; : > "$CTL/log"; echo 0 > "$CTL/n"; }
# run_wait <impl> <session-id> — the ready wait with short knobs, run from the
# project root with GEMINI_PROJECT_DIR set (or, with T_NO_PDIR=1, unset; with
# T_CLAUDE_PDIR, CLAUDE_PROJECT_DIR set to it as well); sets
# OUT, RC, CALLS.
run_wait() {
  local impl="$1" sid="$2"
  local envs=(STRIDE_SKIP_NOW="${T_NOW:-}" STRIDE_WAIT_INTERVAL_S=1 STRIDE_WAIT_JITTER_S=0
    STRIDE_WAIT_WINDOW_S="${T_WINDOW:-4}" STRIDE_WAIT_LONG_POLL_S=0 GEMINI_SESSION_ID="$sid")
  [ "${T_NO_PDIR:-0}" = 1 ] || envs+=(GEMINI_PROJECT_DIR="$PROJ")
  [ -z "${T_CLAUDE_PDIR:-}" ] || envs+=(CLAUDE_PROJECT_DIR="$T_CLAUDE_PDIR")
  if [ "$impl" = ps1 ]; then
    OUT=$(cd "$PROJ" && env "${envs[@]}" pwsh -NoProfile -File "$WAIT_PS1" ready 2>"$CTL/stderr")
  else
    OUT=$(cd "$PROJ" && env "${envs[@]}" bash "$WAIT_SH" ready 2>"$CTL/stderr")
  fi
  RC=$?
  CALLS=$(cat "$CTL/n" 2>/dev/null || echo 0)
}
wait_skip() {   # <session-id> <ID> <reason> [recheck] — through the bash helper
  GEMINI_PROJECT_DIR="$PROJ" GEMINI_SESSION_ID="$1" STRIDE_SKIP_NOW="${T_NOW:-}" \
    bash "$SKIP_SH" add "$2" "$3" ${4:+"$4"} 2>/dev/null
}
no_exclude_sent() { ! grep -q 'exclude=' "$CTL/log"; }

run_wait_suite() {
  local W="$1" tag="[$1]"

  # "the wait script sends exclude from the skip list"
  new_wait_project
  wait_skip sess-A W21 failed > /dev/null
  wait_skip sess-A W30 hook_blocked > /dev/null
  respond '200 {"data":{"identifier":"W42","type":"work"}}'
  run_wait "$W" sess-A
  assert_eq "$tag the wait script sends exclude from the skip list: stdout" "W42|0" "$OUT|$RC"
  assert_true "$tag the wait script sends exclude from the skip list: exclude=W21,W30 on the request" \
    grep -q '^/api/tasks/next?response_view=slim&exclude=W21,W30$' "$CTL/log"

  # "an empty skip list sends no exclude"
  new_wait_project
  respond '200 {"data":{"identifier":"W42","type":"work"}}'
  run_wait "$W" sess-A
  assert_eq "$tag an empty skip list sends no exclude (no file): stdout" "W42" "$OUT"
  assert_true "$tag an empty skip list sends no exclude (no file)" no_exclude_sent
  new_wait_project
  wait_skip sess-B W21 failed > /dev/null
  respond '200 {"data":{"identifier":"W21","type":"work"}}'
  run_wait "$W" sess-A
  assert_eq "$tag an empty skip list sends no exclude (only another session's entries): stdout" "W21" "$OUT"
  assert_true "$tag an empty skip list sends no exclude (only another session's entries)" no_exclude_sent

  # Recheck time: before it the task stays excluded, after it it is offered.
  new_wait_project
  T_NOW=$((NOW - 100)) wait_skip sess-A W21 waiting_external +50 > /dev/null
  respond '200 {"data":{"identifier":"W21","type":"work"}}'
  T_NOW=$((NOW - 60)) T_WINDOW=2 run_wait "$W" sess-A
  assert_eq "$tag before its recheck time the task is not offered" "no task yet|0" "$OUT|$RC"
  assert_true "$tag before its recheck time exclude is sent" grep -q 'exclude=W21$' "$CTL/log"
  respond '200 {"data":{"identifier":"W21","type":"work"}}'
  T_NOW=$NOW run_wait "$W" sess-A
  assert_eq "$tag recheck time passes: the task is offered again" "W21|0" "$OUT|$RC"
  assert_true "$tag recheck time passes: no exclude is sent" no_exclude_sent

  # "a failed task is skipped and the loop goes on"
  new_wait_project
  assert_eq "$tag a failed task is skipped and the loop goes on: add" "added" "$(wait_skip sess-A W21 failed)"
  respond '200 {"data":{"identifier":"W21","type":"work"}}' '200 {"data":{"identifier":"W22","type":"work"}}'
  T_WINDOW=10 run_wait "$W" sess-A
  assert_eq "$tag a failed task is skipped and the loop goes on: the next task is offered" "W22|0" "$OUT|$RC"
  assert_eq "$tag a failed task is skipped and the loop goes on: two polls" "2" "$CALLS"

  # Every Ready task skipped: the wait ends as an empty queue, never naming one.
  new_wait_project
  wait_skip sess-A W21 failed > /dev/null
  wait_skip sess-A W22 hook_blocked > /dev/null
  respond '200 {"data":{"identifier":"W21","type":"work"}}' '200 {"data":{"identifier":"w22","type":"work"}}'
  T_WINDOW=3 run_wait "$W" sess-A
  assert_eq "$tag every Ready task skipped: the wait ends with no task" "no task yet|0" "$OUT|$RC"

  # A server that refuses exclude= (422): the wait polls on without it.
  new_wait_project
  wait_skip sess-A W21 failed > /dev/null
  respond '422 {"error":"bad exclude"}' '200 {"data":{"identifier":"W42","type":"work"}}'
  T_WINDOW=10 run_wait "$W" sess-A
  assert_eq "$tag a 422 to exclude= drops it and the wait goes on" "W42|0" "$OUT|$RC"
  assert_eq "$tag a 422 to exclude=: the second request has no exclude=" "0" \
    "$(sed -n 2p "$CTL/log" | grep -c 'exclude=')"
  assert_true "$tag a 422 to exclude=: the wait says so on stderr" grep -q 'refused exclude' "$CTL/stderr"
  # A 422 with no exclude= sent is still an error.
  new_wait_project
  respond '422 {"error":"bad"}'
  run_wait "$W" sess-A
  assert_eq "$tag a 422 with no exclude= sent is an error" "error (422)|5" "$OUT|$RC"

  # Without a project-dir variable the wait and the helper agree on one root.
  new_wait_project
  wait_skip unknown W21 failed > /dev/null
  respond '200 {"data":{"identifier":"W42","type":"work"}}'
  T_NO_PDIR=1 run_wait "$W" unknown
  assert_eq "$tag the skip list sits beside the mode file: stdout" "W42|0" "$OUT|$RC"
  assert_true "$tag the skip list sits beside the mode file: exclude sent from the working directory" \
    grep -q 'exclude=W21$' "$CTL/log"
}

run_wait_suite_gemini() {
  local W="$1" tag="[$1]"
  # GEMINI_PROJECT_DIR is the root; an inherited CLAUDE_PROJECT_DIR elsewhere
  # does not move the skip list away from it (W3328).
  new_wait_project
  wait_skip sess-A W21 failed > /dev/null
  respond '200 {"data":{"identifier":"W42","type":"work"}}'
  T_CLAUDE_PDIR="$TMP_ROOT" run_wait "$W" sess-A
  assert_eq "$tag GEMINI_PROJECT_DIR outranks an inherited CLAUDE_PROJECT_DIR: stdout" "W42|0" "$OUT|$RC"
  assert_true "$tag GEMINI_PROJECT_DIR outranks an inherited CLAUDE_PROJECT_DIR: exclude sent" \
    grep -q 'exclude=W21$' "$CTL/log"
}

run_wait_suite sh
run_wait_suite_gemini sh
if [ "$HAVE_PWSH" = 1 ]; then
  run_wait_suite ps1
  run_wait_suite_gemini ps1
else
  echo "-- pwsh not on PATH: stride-wait.ps1 was not run"
fi

echo
echo "test-continuous-skip.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
