# Gemini CLI Hook Research — Skill-Gate Portability

> **Frozen historical record — not live documentation.** This document captured the research that decided whether
> stride 1.10.0's skill gate ports to Gemini CLI, and its "Action plan for downstream tasks" below was executed:
> W301 added the Orchestrator Activation Marker section to `skills/stride-workflow/SKILL.md`, and W302 ported the
> gate as `hooks/stride-skill-gate.sh` with its test harness. It is kept as a record of what was decided and why,
> on the same footing as a CHANGELOG entry, and is deliberately **not** updated as the port evolves.
>
> Read its step numbers against the numbering that was current when it was written, not against this port today.
> The action plan says to clear the marker at "Step 9", and **that was accurate when written**: this document is
> dated 2026-04-29 and mirrors stride 1.10.0, and the canonical `stride` port carried
> `## Step 9: Post-Completion Decision` from 2026-04-13 (`9c2b3e4`) until 2026-07-02, when W1452 (`0109dfb`)
> resolved a missing Step 5 and renumbered it to Step 8. **This port carried `## Step 9` too**, from 2026-04-13
> (`4272c70`) until 2026-07-03, when W1521 (`2021860`) closed its own empty-Step-5 gap — so on the day this document
> was written the citation was accurate against stride-gemini's *own* headings, not merely the canonical port it
> mirrors. Two sibling ports, `stride-codex` and `stride-opencode`, still number it Step 9 today. So the citation
> is a faithful record of a plan made against numbering this port
> has since superseded — correcting it in place would falsify what was actually planned, which is the same reason
> historical CHANGELOG entries citing superseded step numbers are not rewritten. In this port the marker clear now
> lives under `## Step 8: Post-Completion Decision`. For current guidance always read
> `skills/stride-workflow/SKILL.md`, whose own `## Step` headings are the ground truth.
>
> **Two later records are appended at the end:** the W2467 measurement of how a custom-agent invocation and the
> `AfterAgent` input behave, and the measurement that settled risk R1 (whether `AfterAgent` honours the JSON
> decision). Each carries its own date and CLI version, and from that date it is frozen on the same terms as
> everything above it.

Research target: decide whether stride 1.10.0's PreToolUse(Skill) gate
(`stride-skill-gate.sh` + matcher `"Skill"`) ports to Gemini CLI.

## Sources consulted

- Gemini CLI extensions reference: <https://geminicli.com/docs/extensions/reference/>
- Gemini CLI hooks reference: <https://geminicli.com/docs/hooks/reference/>
- Gemini CLI built-in tools reference: <https://geminicli.com/docs/reference/tools>
- `activate_skill` tool documentation: <https://geminicli.com/docs/tools/activate-skill/>
- Local: `stride-gemini/hooks/hooks.json`, `stride-gemini/hooks/stride-hook.sh`
- Reference gate: `stride/hooks/stride-skill-gate.sh`, `stride/hooks/hooks.json`

## Findings

### 1. Hook events Gemini CLI supports

- **Tool hooks:** `BeforeTool`, `AfterTool`
- **Agent hooks:** `BeforeAgent`, `AfterAgent`
- **Model hooks:** `BeforeModel`, `BeforeToolSelection`, `AfterModel`
- **Lifecycle / system hooks:** `SessionStart`, `SessionEnd`, `Notification`, `PreCompress`

`BeforeTool` is the equivalent of Claude Code's `PreToolUse` and is the
event we need.

### 2. `matcher` semantics and tool-name vocabulary

- For `BeforeTool` / `AfterTool`, `matcher` is a **regex** tested against the
  `tool_name`. Example from the docs: `"read_.*"` matches every file-reading
  tool.
- The matcher is honored — the long-standing matcher-ignored bug that Copilot
  CLI had on its `preToolUse` does not apply here.
- Built-in tool names (verified from the tools reference):

  | Category | Tools |
  |---|---|
  | Execution | `run_shell_command` |
  | File system | `glob`, `grep_search`, `list_directory`, `read_file`, `read_many_files`, `replace`, `write_file` |
  | Interaction | `ask_user`, `write_todos` |
  | Task tracker | `tracker_create_task`, `tracker_update_task`, `tracker_get_task`, `tracker_list_tasks`, `tracker_add_dependency`, `tracker_visualize` |
  | MCP | `list_mcp_resources`, `read_mcp_resource` |
  | Memory | `activate_skill`, `get_internal_docs`, `save_memory` |
  | Planning | `enter_plan_mode`, `exit_plan_mode` |
  | System | `complete_task` |
  | Web | `google_web_search`, `web_fetch` |
  | MCP-provided | `mcp_<server>_<tool>` |

- **Crucial:** `activate_skill` is a documented built-in tool that fires
  every time the agent activates a skill (either via auto-discovery from the
  description or via an explicit user request). Quote from the activate_skill
  doc: *"`activate_skill` takes one argument: `name` (enum, required): The
  name of the skill to activate."*
- Therefore a matcher of `"activate_skill"` on `BeforeTool` reliably fires
  exactly once per skill activation. This is the exact event the stride
  1.10.0 gate needs.

### 3. Hook stdin JSON shape

All hooks receive these base fields on stdin:

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "string",
  "timestamp": "string"
}
```

Tool-specific additions for `BeforeTool` / `AfterTool`:

- `tool_name` — string, e.g. `"activate_skill"` or `"run_shell_command"`
- `tool_input` — object with the model-generated arguments
- `tool_response` — `AfterTool` only; `{llmContent, returnDisplay, error?}`
- `mcp_context` — present for MCP tools
- `original_request_name` — populated when a tool is tail-called

For an `activate_skill` invocation, `tool_input` shape is therefore:

```json
{"name": "<skill-name>"}
```

This is the load-bearing detail. Compare to Claude Code's
`tool_input.skill` for the `Skill` tool — the field name differs (`name` vs
`skill`). The gate needs a one-line adapter:

- **Claude Code:** `jq -r '.tool_input.skill'`
- **Gemini CLI:** `jq -r '.tool_input.name'`

Project directory is exposed via the stdin `cwd` field (Gemini does not set
a `GEMINI_PROJECT_DIR` environment variable). The existing
`stride-gemini/hooks/stride-hook.sh` already falls back through
`${GEMINI_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}`; the gate should prefer
the stdin `cwd` value and fall back to that env chain so it works both
in-process and from CLI testing.

### 4. Block / deny semantics

Two equivalent contracts, per the hooks reference:

1. **Exit code 2 + stderr message** (preferred system-block form): *"System
   Block. The action is blocked; `stderr` is used as the rejection reason."*
2. **Stdout JSON** with `{"decision": "deny", "reason": "..."}`.

`BeforeTool` denials surface to the agent as a tool-error message. Stride
1.10.0's gate already exits 2 and writes a structured-JSON-on-stdout +
human-readable-stderr, which fits both Gemini contracts simultaneously
(exit 2 + stderr is the primary signal; the stdout JSON is harmless extra).

### 5. Plugin-namespaced skill names

The stride 1.10.0 gate's protected-name list includes both bare names
(`stride-claiming-tasks`) and Claude-Code-namespaced forms
(`stride:stride-claiming-tasks`). On Gemini, skills are activated by their
`SKILL.md` `name:` value as it appears in `tool_input.name` — that is the
bare name, not a plugin-namespaced one. The gate's bare-name list is
correct; the namespaced variants are harmless extras that simply won't
match on Gemini. No protected-name list change is needed.

## Decision

**PATH A: gate IS portable.**

Three load-bearing facts:

1. `BeforeTool` with regex `matcher` honors tool-name filtering on Gemini CLI.
2. `activate_skill` is a real, documented built-in tool that fires on every
   skill activation — there IS an event the gate can intercept.
3. `tool_input.name` carries the skill name, exit 2 + stderr blocks with the
   reason becoming a tool error to the model. Both contracts the stride
   1.10.0 gate uses are honored.

## Action plan for downstream tasks

### W301 — marker lifecycle docs (skip is unnecessary)

Add an "Orchestrator Activation Marker" section to
`stride-gemini/skills/stride-workflow/SKILL.md` mirroring stride 1.10.0:
path `<cwd>/.stride/.orchestrator_active`, JSON shape with
`session_id`/`started_at`/`pid`, 4-hour freshness window,
`STRIDE_ALLOW_DIRECT=1` override. Update Step 0 with the marker write
command and Step 9 with the clear command. The marker contract is byte-
identical to stride 1.10.0 so cross-plugin tooling works.

### W302 — port the gate

Port `stride/hooks/stride-skill-gate.sh` and `.ps1` (and the test
harnesses) to `stride-gemini/hooks/`. Two adapters required:

- **Skill-name extraction:** change `jq -r '.tool_input.skill'` to
  `jq -r '.tool_input.name'`. Also update the pure-bash fallback to look
  for the `"name"` field instead of `"skill"`.
- **Project-dir resolution:** prefer stdin `cwd` over the
  `GEMINI_PROJECT_DIR` / `CLAUDE_PROJECT_DIR` env chain (the existing
  stride-hook.sh keeps the env fallback for compatibility with manual hook
  testing).

Add a new entry to `stride-gemini/hooks/hooks.json` under `BeforeTool`:

```json
{
  "matcher": "activate_skill",
  "hooks": [
    {
      "name": "stride-skill-gate",
      "type": "command",
      "command": "${extensionPath}/hooks/stride-skill-gate.sh",
      "timeout": 10000
    }
  ]
}
```

### W303 — release stride-gemini

Bump version, CHANGELOG entry under "Added": gate scripts + marker
section + STOP preambles + INTERNAL descriptions. Note Layer-1 enforcement
is now active on Gemini.

## What stays in effect regardless

Layers 2 (INTERNAL descriptions, W299) and 3 (STOP preamble, W298) are
runtime-independent and remain the always-available enforcement.

## Custom-agent invocation and the `AfterAgent` input — measured (W2467, 2026-10-25)

stride 1.81.0 shipped two fixes whose value rests on host behaviour: W2254 (read the `key_files` while
the explorer runs) and W2255 (let a held-claim stop through while a subagent is still running, which
reads the running-agent list Claude Code puts on its `Stop` input). Each port has to measure its own
host before porting either. This section is that measurement for Gemini CLI.

### How it was measured

- **CLI version: 0.65.0** — the `latest` npm tag of `@google/gemini-cli` on the day, fetched with
  `npm pack` (no install scripts run) and executed from the package's own `bundle/gemini.js`, whose
  `--version` printed `0.65.0`.
- **Throwaway everything.** A scratch project and a scratch `HOME`, headless (`-p` with `--yolo`). The
  model endpoint was a local mock reached through `GOOGLE_GEMINI_BASE_URL`, with a placeholder API key:
  no real credential existed in the session, and none was needed, because the mock scripted the model.
- **The script.** The main model's first response asked for two calls at once — `invoke_agent` naming a
  throwaway user-level agent, and `read_file`. The agent ran `sleep 6` through `run_shell_command` and
  then called `complete_task`. Project-local hooks on `BeforeAgent`, `BeforeTool`, `AfterTool` and
  `AfterAgent` appended the event name, a millisecond clock and the sorted top-level field names of
  their stdin to a log. **The raw log is not committed**; only the field names and timings below are.
- **Two runs.** The second set `experimental.adk.agentSessionSubagentEnabled: true`, which selects the
  other invocation class in the agent tool's source. Both runs gave the same ordering. Whether that
  setting was honoured in headless mode was not separately confirmed; the source check below covers
  both classes either way.

### What the hooks saw (first run; milliseconds after the `invoke_agent` `BeforeTool`)

| Event | Tool | ms |
|---|---|---:|
| `BeforeTool` | `read_file` | 0 |
| `BeforeTool` | `invoke_agent` | 0 |
| `AfterTool` | `read_file` | 69 |
| `BeforeTool` | `run_shell_command` (inside the agent) | 70 |
| `AfterTool` | `run_shell_command` | 6,186 |
| `BeforeTool` / `AfterTool` | `complete_task` | 6,234 / 6,275 |
| `AfterTool` | `invoke_agent` | 6,321 |
| `AfterAgent` | — | 6,373 |

The mock recorded the main model's second request at 6,327 ms — after the invocation's `AfterTool`,
never during the sleep.

Field names on stdin:

- `BeforeAgent`: `cwd`, `hook_event_name`, `prompt`, `session_id`, `timestamp`, `transcript_path`
- `BeforeTool`: those base fields without `prompt`, plus `tool_name` and `tool_input`
- `AfterTool`: the `BeforeTool` set plus `tool_response`
- `AfterAgent`: `cwd`, `hook_event_name`, `prompt`, `prompt_response`, `session_id`,
  `stop_hook_active`, `timestamp`, `transcript_path`

Two side observations: the agent's own tool calls fired the session's `BeforeTool` / `AfterTool` hooks
like any other call, and `AfterAgent` fired exactly once per run — for the main turn, after the agent had
already returned. The agent's own turns did not fire it.

### Source cross-check (0.65.0 `@google/gemini-cli-core`, `dist/src`)

- `hooks/types.d.ts`: `AfterAgentInput` declares exactly `prompt`, `prompt_response` and
  `stop_hook_active` over the base fields. No agent or task list.
- `agents/agent-tool.js`: the invocation's `execute` awaits the child invocation. Both child classes
  await the finished result — `agents/local-invocation.js` awaits `executor.run`, and
  `agents/local-session-invocation.js` awaits `session.getResult()`.
- `scheduler/scheduler.js` with `utils/tool-utils.js` (`isParallelizable`): contiguous calls from one
  model response run as one batch, unless they are edits or set `wait_for_previous`. That is why
  `read_file` finished beside the invocation. Each result goes back to the model only when the batch
  is done.
- `docs/core/subagents.md`, bundled with the package, describes no background or asynchronous mode for
  subagents, so this version's own docs promise no background mode that its code then lacks.

### Answers

1. **Does the invocation block? Yes.** The main model takes no turn until the agent returns. Read-only
   calls in the same response can run beside it (an edit, or a call that sets `wait_for_previous`,
   waits for the calls ahead of it instead), but the model chose them before seeing anything, and their
   results arrive with the agent's.
2. **Does the `AfterAgent` input list running agents? No.** None of its eight fields is an agent or task
   list. `prompt_response` is the model's final text, not a list. And because the invocation holds the
   turn, `AfterAgent` cannot fire while an agent is running on this version.

### Decisions

- **W2254 — disclosed rather than ported.** `skills/stride-workflow/SKILL.md` Step 3 Branch C item 1 now
  says there is nothing to overlap. It gives no instruction to read files during the wait, which the
  host does not allow. It also gives no instruction to batch reads beside the invocation: the saving
  would be the reads' own milliseconds.
- **W2255 — not applicable.** `hooks/stride-stop-gate.sh` and `.ps1` are unchanged, and no
  running-agent marker was invented to stand in for a list the host does not provide.

Not applicable on this port, for the release entry:

- the W2255 running-agent permit at the stop gate and its 30-minute `since_epoch` bound — `AfterAgent`
  carries no running-agent list, and the gate never runs while an agent does;
- the W2254 instruction to read `key_files` while the explorer runs — the invocation holds the turn.

**Re-measure** when a Gemini CLI release documents a background subagent mode or adds an agent list to
the `AfterAgent` input. Test Group 37 in `hooks/test-stride-hook.sh` pins this record, the Branch C
wording and the unchanged gates, so a change to any of them shows up as a failing group.

## Does `AfterAgent` honour the JSON decision? — measured (risk R1, 2026-10-26)

Risk R1 (W2145) said the stop gate's blocking contract was confirmed for `BeforeTool` but not for `AfterAgent`.
If `AfterAgent` honoured only exit 2, the gate's `{"decision":"deny"}` at exit 0 would never block. This record
settles it.

### How it was measured

- **CLI version: 0.65.0**, run the same way as the W2467 record above: the `npm pack` tarball's own
  `bundle/gemini.js`, a scratch project and a scratch `HOME`, headless, with the model replaced by a local mock
  reached through `GOOGLE_GEMINI_BASE_URL` and a placeholder API key.
- A project-local `AfterAgent` hook logged its stdin and a call count. On its first call it did one of three
  things, and on any later call it permitted (exit 0, no output):
  - **Run A:** printed `{"decision":"deny","reason":"R1-PROBE-A please continue"}` and exited 0.
  - **Run B:** wrote `R1-PROBE-B` to stderr and exited 2.
  - **Run C:** permitted (the control).
- The mock counted model requests and kept their bodies. **The raw logs are not committed**; the counts and
  the fields below are.

### What happened

| Run | First call | Model requests | `AfterAgent` calls | `stop_hook_active` |
|---|---|---:|---:|---|
| A | JSON `deny`, exit 0 | 2 | 2 | `false`, then `true` |
| B | stderr, exit 2 | 2 | 2 | `false`, then `true` |
| C | permit | 1 | 1 | `false` |

In runs A and B the second model request carried the hook's reason as a new user turn after the model's first
answer. Run C ended after one request.

### Source cross-check (0.65.0 `@google/gemini-cli-core`, `dist/src`)

- `core/client.js`, `sendMessageStream`: after a turn with no pending tools it fires `AfterAgent`. If the output
  is a blocking decision, it sends the reason as the next request and calls itself again with
  `stopHookActive` set to `true`.
- `hooks/types.js`: `isBlockingDecision()` is true for `'block'` and for `'deny'`. So the `block` spelling other
  ports use would block here too. `deny` is this port's spelling, not the only one that works.

### Decision

**R1 is settled: the gate's contract holds.** `hooks/stride-stop-gate.sh` and `.ps1` are unchanged apart from
their headers, which now record this result in place of the unconfirmed-contract warning. **Re-measure** when a
Gemini CLI release changes how `sendMessageStream` handles an `AfterAgent` decision.

---

## Addendum (W3006): how continuous mode waits on Gemini CLI — unmeasured

stride 1.90.0 added continuous mode: when the Ready column is empty, or a completed task is waiting for human
review, the agent waits for more work instead of stopping. The waiting is done by `hooks/stride-wait.sh` (and its
PowerShell twin), which polls the server without spending model turns. The porting guide
(`stride/docs/PORTING-continuous-mode.md`) asks each port to use the host's own way of waiting: a background command
that wakes the agent when it exits, if the host has one; otherwise the script in the foreground, run again after
each `no task yet` or `no decision yet`. It also warns never to make the wait window longer than the host's command
time limit. This addendum records which way this extension uses, and why.

### CLI version: unmeasured

**No Gemini CLI was available to observe**: no `gemini` on `PATH` on the machine this was written on. No wait was
timed against a real `run_shell_command`, and the manual test the task names (explore the host's command time limit
with the wait window) could not be run. Nothing below is a runtime observation.

### What this repository records

- **A stop hook: yes.** `hooks/hooks.json` registers `AfterAgent` to `hooks/stride-stop-gate.sh`, which refuses
  with a `{"decision":"deny"}` document on stdout (measured above, risk R1). So the porting guide's waiting record
  and terminal state 5 apply here.
- **A background command that wakes the agent: no, by default** (read in 0.74.1's source for W3409, see "The end of a
  turn" below). The custom-agent measurement above found a
  custom-agent invocation blocks the turn and has no background mode.
- **The shell tool's time limit: not recorded.** The only timeouts recorded here are hook budgets (the entries'
  timeouts in `hooks/hooks.json`), not the limit on a command the agent runs.
- **Whether `GEMINI_SESSION_ID` reaches the agent's shell: not recorded.** The claim hook reads the hook payload's
  `session_id` first; the continuous-mode writers run in the agent's shell and never see a payload.

### Decisions

- **The wait runs in the foreground** through `run_shell_command`, and the agent runs it again after each
  `no task yet` or `no decision yet` (`skills/stride-workflow/optional-continuous-mode.md` § The Wait Loop). Each
  window costs one model turn and nothing in between, which is what the porting guide allows when the host has no
  background wake-up.
- **The window default is 90 seconds, set in the scripts themselves** (`STRIDE_WAIT_WINDOW_S`; stride's default is
  540). One window plus one request (`STRIDE_WAIT_MAX_TIME_S`, 15 seconds) is at most about 105 seconds, which stays
  under a two-minute command limit if Gemini CLI has one. Setting it in the script means the agent never has to
  type the variable for the default to hold. Every output line and exit code is stride's byte for byte.
- **The activation marker is refreshed on every poll**, as stride does: this extension's skill gate refuses a
  marker older than 4 hours, and a loop that waits for long stretches would otherwise lose the right to activate
  its own sub-skills at the next claim. The script never creates the marker.
- **The waiting record is written before every foreground run**, because a turn can still end between two windows
  or when the host kills a run, and the AfterAgent gate would otherwise answer it with a `deny`.
- **Session ids.** The helper and the waiting record carry `GEMINI_SESSION_ID`, else `CLAUDE_SESSION_ID`, when it is
  identifier-shaped, else `unknown`. The gate reads the AfterAgent payload's `session_id`, else the same two
  variables. When the writers recorded `unknown`, the gate's `unknown` rule (a waiting record at most 900 seconds
  old) is the path that applies.
- **`stop` removes the loop-state file instead of writing a halt record**, as in stride-copilot: this gate has no
  terminal-state records (stride's states 1–4), and with no loop state and no held claim it permits a turn end.

**Re-measure** when a Gemini CLI can be run, in a throwaway project with a test board and no real credentials:

1. Run `STRIDE_WAIT_WINDOW_S=300 bash hooks/stride-wait.sh ready` against an empty Ready column through
   `run_shell_command`, time it, and note whether the call returns, is killed, or is detached. Then set the default
   to the longest window that returned, minus the 15-second request timeout. If the host limit is shorter than
   105 seconds, lower `STRIDE_WAIT_WINDOW_S` until a window returns.
2. Check whether `run_shell_command` can start a command in the background and wake the agent when it exits. If it
   can, switch the wait loop to that and drop the per-window model turn.
3. Check whether `printenv GEMINI_SESSION_ID` prints a value in the agent's shell, and whether it equals the
   AfterAgent payload's `session_id`.
4. Run the end-to-end check: run `/stride:work-continuously` with an empty Ready column, add a task, and confirm the
   agent claims it without user input; then complete a `needs_review` task, approve it on the board, and confirm the
   loop carries on.

# Addendum (W3391): when Gemini CLI waits for the user — read, not measured

stride W3378 reports `user_wait` while the agent waits for the user: a start when a prompt opens and an end when the
agent goes on. This addendum records which Gemini CLI hooks can stand in for Claude Code's, what this port does with
them, and what it cannot see.

## CLI version: 0.74.1, read and not run

`gemini` was not installed on the machine this was written on, so nothing below was seen in a running session. It is
from the source of the newest stable release on 2026-12-26,
[v0.74.1](https://github.com/google-gemini/gemini-cli/tree/v0.74.1). File names below are under `packages/core/src`
there, unless they start with `packages/`.

## The three open questions

1. **Does the notification come before or after the prompt, and also for a request settled by a rule?** Before, and
   not for a rule. The order for one call is `BeforeTool`, the policy check, `Notification`, the prompt, the tool,
   `AfterTool`. The scheduler waits for the notification hooks and only then marks the call as awaiting approval
   (`scheduler/confirmation.ts`), and it gets there only when the policy's decision is to ask the user
   (`scheduler/scheduler.ts`). A call that a rule allows or denies, or an edit that auto-edit mode accepts, sends none.
2. **Do the tool hooks run for `ask_user`?** `BeforeTool` does. `AfterTool` does only when the question was answered.
   `ask_user` also sends the `ToolPermission` notification, with `details.type` set to `ask_user` (`tools/ask-user.ts`).
3. **What runs after a no?** No hook for that call: it is cancelled and never executed, and the calls still queued
   behind it are cancelled too. If other calls of the message were allowed, their `AfterTool` follows and the turn goes
   on. If all were refused, the turn stops without an `AfterAgent`
   (`packages/cli/src/ui/hooks/useGeminiStream.ts`), so the next event is `BeforeAgent` at the user's next prompt, or
   `SessionEnd`. A dismissed question behaves the same.

## Decisions

### What starts a wait

| Hook | Condition | Kind |
|---|---|---|
| `Notification` | `notification_type` is `ToolPermission` and `details.type` is `ask_user` | `question` |
| `Notification` | `notification_type` is `ToolPermission` and `details.type` is any other text | `permission` |
| `AfterAgent` | the turn ended 15 seconds ago (W3409, below) | `question` |

`ToolPermission` is the only notification type in 0.74.1. The other detail types are `edit`, `exec`, `mcp`, `info`,
`exit_plan_mode` and `sandbox_expansion`: each asks for leave to go on. The entry has no matcher, because Gemini
ignores one on this event; the script checks the type itself. `BeforeTool` starts nothing: it runs before the policy
decides, and the notification covers `ask_user`.

### What ends a wait

| Hook | When |
|---|---|
| `AfterTool`, any tool | a tool finished, so every prompt of its group was answered |
| `BeforeTool`, any tool | the agent's next tool call, once the wait has been open for 1 to 2 seconds |
| `AfterAgent` | the turn ended |
| `BeforeAgent` | the user's next prompt, the first event after a no that stopped the turn |
| `SessionEnd` | the session ended |

- **Several prompts.** Gemini runs the calls of a message in parallel groups. It sends the notification of every call in
  a group up front, shows the prompts one at a time and runs none of the calls until all are answered. The first answer
  therefore runs no hook, and the first `AfterTool` comes after the last answer. One record per claim is enough. An edit
  (`replace`, `write_file`) or a call with `wait_for_previous` is a group of its own: it is asked, run and ended before
  the next one, so each is a wait of its own.
- **The 1 to 2 seconds.** The `BeforeTool` hooks of one group's calls run together, so the hook of a call beside the
  one that needs permission may finish just after the prompt was reported. It must not end that prompt. The scripts
  compare whole seconds and leave a record alone while the difference is below 2.
- **An `AfterTool` end goes out a second later.** The hooks of one event run in parallel. When the call that needed
  permission was the completion, the entry that records the completion runs beside this one, and the server refuses a
  report on a claim that is over. The second lets the record be written, and then nothing is sent.
- **`BeforeTool` and `BeforeAgent` read no input.** The event name is an argument of each command in
  `hooks/hooks.json`. Since W3409 the others read one thing each, below.
- **Output.** Gemini waits until a hook's output is closed, not only until it exits, so the background worker is
  started with its standard output and standard error redirected.

### What stays undetected

- **The answer itself.** After a yes the wait lasts until a tool finishes, so a command that runs for ten minutes shows
  as ten minutes of waiting.
- **Which agent asked.** A subagent's calls run the same hooks with the main session's id, and no field names the
  subagent. The session counts as one agent, so when subagents run in parallel, the work of one can end the wait of
  another. `BeforeAgent` and `AfterAgent` do not run for a subagent.
- **A turn stopped at the prompt.** The wait lasts until the user's next prompt, the end of the session or the next
  claim.
- **A tool that throws** has no `AfterTool`; the agent's next event ends the wait.
- **A second question about one call.** When a command fails in the sandbox, Gemini asks again while a call beside it
  may finish, which ends the wait early.

### The end of a turn (W3409)

A question written as plain text ends the turn, and only the user can start the agent again, so `AfterAgent` starts a
wait too, with the kind `question`. Its input holds the prompt and the agent's answer; the hook takes out only whether
`hook_event_name` is `AfterAgent`. All of this was read in the source of 0.74.1.

- **Once per prompt.** Only the outermost call of `core/client.ts` runs `AfterAgent`, and only with no tool call
  pending. A subagent (`invoke_agent`) is a tool call that the turn waits for, and runs no `AfterAgent` of its own.
- **The stop gate.** The two `AfterAgent` hooks run in parallel. A refusal makes Gemini run `BeforeAgent` at once, which
  ends the pending wait. The hook also notes the gate's counter line first, and 15 seconds later sends nothing when
  that line has changed.
- **Esc and errors.** Esc closes the stream before the hook, so a stopped turn starts no wait. An API error that ends
  the turn does run `AfterAgent`, and shows as waiting.
- **A shell command in the background** outlives the turn. `AfterTool` of `run_shell_command` notes it when
  `is_background` is true, or when a line of the result starts with one of the shell tool's own phrases
  (`tools/shell.ts`): `Command is running in background. PID`, `Command moved to background (PID` (Ctrl+B) or
  `Background PIDs` (left behind by the shell itself). The last is never written on Windows. A
  command that prints such a line itself is taken as running too.
- **Its end has no event.** By default the end of such a command is silent (`backgroundCompletionBehavior`); the other
  settings only add a text to a later turn, unless the experimental model steering is on, which starts one. So the
  marker lasts until `SessionEnd`, the completion or the next claim. `/clear` runs `SessionEnd` with the reason `clear`
  and leaves the command running, so it keeps the marker.
- **Not seen:** a program left behind with `& disown` or inside another shell, one started before the current claim,
  and whether the last message asked anything.

**Re-measure** when a Gemini CLI can be run, in a throwaway project with a test board and no real credentials. Record
`gemini --version`, then:

1. Register a hook on each event above that writes only its event name, `notification_type`, `details.type` and the
   tool name, with a timestamp, to a local file. Never the whole input.
2. Ask for a command that needs permission and say yes, then no, then press Esc. Note which events follow each.
3. Allow a command by a rule and confirm that no notification arrives.
4. Ask for two commands in one message, and note whether both notifications come before the first prompt. Then ask
   for two edits, and note whether the second is asked only after the first has run.
5. Have the agent call `ask_user`; answer one question and dismiss another.
6. Start a command in the background, move another one with Ctrl+B, let the turn end, and note which events follow.
7. Claim a test task, repeat step 2, and watch the agent's card on `/agents`.
