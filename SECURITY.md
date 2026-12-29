# Security Model

This document describes what the **stride-gemini** extension sends over the network, and how it treats the files of a project folder, for a reviewer deciding whether to install it. Every claim is backed by the extension's own code: [`hooks/stride-hook.sh`](hooks/stride-hook.sh), its PowerShell twin [`hooks/stride-hook.ps1`](hooks/stride-hook.ps1), and [`hooks/hooks.json`](hooks/hooks.json).

## Trust boundary

- **What runs on your machine:** the hook scripts above, and the shell commands **you** write in your project's `.stride.md`, which the hook runs around Stride API calls.
- **Where your secret lives:** `.stride_auth.md`, a project-local file you create and never commit. The hooks read its `API URL` and `API Token` lines and never log the token.
- **Where requests go:** only to the API URL in `.stride_auth.md`.

## The claim heartbeat

While a task is claimed, `hooks/stride-hook.sh heartbeat` (on `BeforeTool`, every tool) and `heartbeat-post` (on `AfterTool`, every tool) post at most once a minute, and the section runner posts between a long `.stride.md` section's commands on the same 60-second rule.

- **Request:** `POST /api/tasks/<id>/activity` with `Content-Type: application/json`, `User-Agent: curl/8.0 (stride-heartbeat)`, `Authorization: Bearer <token>` and the body `{"claim_id":<n>,"agent_name":"<agent>","events":[{"step":"heartbeat"}],"client":{"plugin":"stride-gemini","version":"<v>"}}`. `<id>` and `<n>` are digits; `agent_name` is left out unless it is at most 255 characters of `A-Z a-z 0-9 space . _ : ( ) / + -`; `client` is left out unless the version is at most 40 characters of `A-Z a-z 0-9 . + -`.
- **Never sent:** the tool input (the heartbeat never reads the hook's stdin, which carries it), hook output, task text, file contents or diffs.
- **Hosts:** the `.stride_auth.md` API URL only, and only when it is `https`, or plain `http` to exactly `localhost` or `127.0.0.1` with an optional port and path. Anything else sends nothing, because the token rides in every heartbeat. The bash post limits curl to `--proto '=http,https'`; the PowerShell post follows no redirect.
- **The token:** the bash twin hands it to curl on stdin (`-H @-`); the PowerShell twin starts a child process that re-reads `.stride_auth.md` itself. It never appears on a command line or in a log.
- **Limits:** a background post with a 2-second timeout; the hook always exits 0 and never blocks, slows or fails a tool call or a hook.
- **Local files:** `.stride-env-cache` gains `TASK_CLAIM_ID`, written from the claim's own response. Under `.stride/`: `.heartbeat-last` (a timestamp), `.heartbeat-stopped`, `.heartbeat-notice`, `.heartbeat-404`, and `heartbeat.log`, which holds fixed fields only: task id, HTTP status, the client's exit code and a server error code of `[a-z_]{1,40}`. Never the token, a header or a response body.
- **What reaches the model:** after a 409 with `claim_released`, `claim_expired` or `not_claim_holder`, the next `heartbeat-post` prints one fixed line, `this task is no longer yours - stop and run the next-task step`, as `additionalContext` and `systemMessage`. Nothing from the server's response is ever added to it, and it carries no decision, so it blocks nothing. A claim whose command output holds no usable reply prints another fixed line the same way (and to stderr when the `## before_doing` section failed), saying that the hook could not save a claim id and how to repair it. It quotes no output, token or URL. That output is untrusted: an object inside a cut-off reply or a task's own text is never taken for the reply, nor is a whole reply with a cut-off object after it, and only a positive whole number is written as the claim id. The reply's `hook.env` block reaches the `## before_doing` commands only when the reply is proven to be the task the claim asked for, and only its keys that start with `TASK_`, `BOARD_`, `COLUMN_`, `GOAL_` or `AGENT_`; it never sets `TASK_CLAIM_ID` or the diff base.
- **Opt-out:** `STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no`, or a `live_reporting: off` line in `.stride.md` outside a code fence, sends nothing.

## The session signal between tasks

While no task is claimed, the same `heartbeat` and `heartbeat-post` phases, and the section runner between a section's commands, post a session signal at most once a minute (W3264, a port of stride W3261). Every rule of the claim heartbeat above that is not about a claim applies unchanged: the hosts, the token, the limits and the opt-out.

- **Request:** `POST /api/agent_sessions/signal` with the same headers and the body `{"session_key":"<64 hex>","agent_name":"<agent>","activity":"after_goal","client":{"plugin":"stride-gemini","version":"<v>"}}`. `session_key` is 64 lowercase hex; `agent_name` follows the heartbeat's rule; `activity` is only ever `after_review` or `after_goal`, and only while that `.stride.md` section runs.
- **Never sent:** never the raw session id, only its SHA-256. The tool input, hook output, task text, file contents and diffs are never sent either.
- **Where the key comes from:** the `run_shell_command` hook path reads `session_id`, and only that field, from its hook input (falling back to `GEMINI_SESSION_ID`, then `CLAUDE_SESSION_ID`), and stores only its hash, in `.stride/.session-key`, only in a project with `.stride.md` and never through a symlinked `.stride/`. The heartbeat phases still never read stdin.
- **Local files under `.stride/`:** `.session-key` (the hash), `.session-signal-last` (a timestamp), `.session-signal-404` (an empty logged-once marker) and `.heartbeat-completed` (the `<task id>:<claim id>` of the last successful completion, never written through a symlinked `.stride/`). `heartbeat.log` gains `signal` lines with the same fixed fields. Never the key, the token, a header or a response body.
- **What reaches the model:** nothing. A session signal never prints, never writes a stop notice and never stops anything.

## The step events

While a task is claimed, the hooks post step events (W3333, a port of stride W3273 and W3274): `claim` finished after a claim, `complete` started and the skipped steps just before a completion, and `explorer`, `planner` or `reviewer` started and finished around an `invoke_agent` dispatch.

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and 2-second limit, and the body `{"claim_id":<n>,"events":[…],"client":{"plugin":"stride-gemini","version":"<v>"}}`. The body is written to a 0600 `.stride/.heartbeat-body.*` file and passed to curl as `--data-binary @file`, never in its argument list.
- **The prompt is never read.** The `agent-step` phases read only the agent's name (`tool_input.agent_name`, else `tool_input.subagent_type`) and a top-level `tool_use_id`, inside `jq` (in PowerShell, one JSON parse whose text is dropped at once), each checked against a fixed charset; the prompt, any description and `tool_response` never reach a shell variable, a file or a request. The completion's skipped steps are read from `workflow_steps` in `.stride/.outcomes-<stem>.json` (name, `dispatched`, `reason_code` and `reason`, ending at its last whole word within 200 code points and left out when none fits, since half a secret would pass the server's redaction); that `reason` is the only free text a step post carries.
- **Never sent:** the prompt, `tool_use_id`, the tool call's command, the agent name, hook output, file contents or diffs.
- **Hook outcomes send the failing command.** A failed `after_doing` or `before_review` (W3284) posts the failing `.stride.md` line as `failed_command`, cut to 200 characters at a word boundary; the server redacts what it recognises. A command line can hold a secret, so keep secrets out of `.stride.md` lines. Its stdout and stderr are never sent. The attempt counters are empty files, `.stride/.hook-attempt.*`.
- **Local files:** `.stride/.step-sent.*` (empty markers), `.stride/.agent-step.*` (a start time in milliseconds) and `.stride/.heartbeat-body.*` (removed after each post). Neither a symlinked `.stride/` nor a symlinked outcomes file or stamp is read. Log lines are tagged `step=<name>` and carry fixed fields only; never a body, a reason or the token.
- **What reaches the model:** nothing. The phases print nothing and always exit 0.
- **Opt-out:** the heartbeat's opt-outs turn them off too.

## The waiting signal

While a task is claimed, the hooks tell the server when Gemini asks the user something and when the agent goes on (W3391, a port of stride W3378).

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and 2-second limit, and the body `{"claim_id":<n>,"events":[<event>],"client":{"plugin":"stride-gemini","version":"<v>"}}`. `<event>` is one of three fixed texts: `{"step":"user_wait","state":"started","kind":"permission"}`, the same with `"kind":"question"`, and `{"step":"user_wait","state":"finished"}`.
- **What is read:** the event's name is a fixed word in `hooks/hooks.json`. From the `Notification` input the script takes two fields, `notification_type` and `details.type`, inside `jq` (the PowerShell twin's JSON parser), and only compares them with fixed names. That input also holds the message, the command and, for an edit, file contents; nothing of those leaves the parser. Three more hooks read one thing each from their input (W3409), and only the answer leaves the parser: `AfterAgent` whether `hook_event_name` is its own, `SessionEnd` whether `reason` is `clear`, and `AfterTool` whether a `run_shell_command` left something running, from `is_background` and Gemini's own fixed words at the start of a line of the result. `BeforeTool` and `BeforeAgent` read no input.
- **The end of a turn** (W3409): `AfterAgent` can start a wait of the kind `question`. Gemini passes the user's prompt and the agent's answer in that input; the hook never takes them out, so the wait depends on the event alone.
- **Never sent, logged or stored:** the prompt or question, the answer, the notification's message, the command, file contents, the tool's name and the session id.
- **Local files:** `.stride/.user-wait.<task>.<claim>.main` (the kind and the time it opened), `.stride/.user-wait-on.<task>.<claim>` (the kind the server was told), `.stride/.user-wait.<task>.<claim>.turn` (the time of the `AfterAgent` and the stop gate's own counter line, a task identifier and a number), `.stride/.turn-wait.<task>.<claim>.shell` (a marker that a command was left running), `.stride/.user-wait-lock.<task>.<claim>` (a process number and a random value) and `.stride/.user-wait-refused.<task>.<claim>`; the PowerShell twin's child also leaves empty `.stride/.user-wait-child.*` output files. Completing the task removes the records and the marker of the wait, and the next claim removes all of an older claim's. Log lines in `.stride/heartbeat.log` carry `step=user_wait` and fixed fields only.
- **No decision:** the waiting commands print nothing and always exit 0, also on an error of their own, so they never approve, deny or change a request. Gemini's `Notification` hook can only watch.
- **Opt-out:** `STRIDE_LIVE_REPORTING` and `live_reporting: off` turn it off too.

## Other network calls

| Request | When | What it sends |
|---------|------|---------------|
| `PUT /api/tasks/{id}/changed_files` | before and after the `after_doing` section, and once more if that upload failed | the task's per-file diff |
| `GET /api/tasks/{id}/attachments/{id}` | after a claim that lists attachments | nothing |
| `GET /api/tasks/{id}` and `GET /api/tasks/next` | when a turn ends, and in `stride-wait`, the wait for new work or a review | the identifiers to leave out, in the address |
| `GET` of the `stride-gemini-marketplace` catalog on GitHub | once when the agent starts working on tasks (`check-plugin-current`) | nothing, and **no token** |

## Rules for every request with the token

- **The address and the token come from `.stride_auth.md` together.** If either is missing, or holds a character that does not belong in it, nothing is sent. Neither is taken from the text of a command the agent runs or from an environment variable.
- **The address must be `https`.** Plain `http` is accepted only for `localhost` and `127.0.0.1`, spelled exactly so, and such a request does not go through a proxy set in your environment.
- **The hooks and scripts never put the token or the diff in curl's arguments**, which other programs on the computer can read. (The `curl` commands the skills give the agent do hold the token, and the one that completes a task can hold the diff.) Their curl gets the token on standard input, and the diff from a temporary file only you can read. It is deleted after the request, or when the hook is interrupted; only a hook killed outright can leave it behind. PowerShell passes both inside its own process.
- **Your curl settings file is ignored** (`curl -q`), and every request has a time limit.
- **Redirects are not followed**, so the token cannot be carried to another server.
- **A file named `.stride_auth.md` is never in the uploaded diff**, in any folder and in any letter case, whether or not git tracks or ignores it. A submodule appears only as its commit. A file that `.stride_auth.md` links to is left out as well. A copy under another name is an ordinary file, so keep such copies out of the project.

## Project folders made by someone else

The hooks run in every project you open, on every tool call, so the files in a project folder are not trusted.

- **No write follows a link.** The hooks and scripts write their state files (in `.stride/`, plus `.stride-env-cache`, `.stride-changed-files.json`, `.stride-diff-upload-state` and `.stride-dirty-baseline`) to a temporary file and rename it into place, or create them only where nothing exists. A link in the place of one is replaced, or taken as an existing marker, and what it points at is left alone. The end-of-turn check allows the turn to end when its count is a link. `heartbeat.log` and the skip list are appended to only while they are regular files.
- **The agent's own commands** write a few files in `.stride/` as the skills say, with a plain `>` or `tee`. Before every shell command the hook removes the links in `.stride/`, whatever their names, and those one folder down. A download into `.stride/attachments/` through a link is refused instead.
- **A `.stride` that is a link is not used.** The hooks write, delete and send nothing on the strength of it, and the claim says so on standard error. The workflow stops at its first step and asks you to make it a real folder. Your `.stride.md` commands still run.
- **`.stride-env-cache` is data.** Only the names the plugin itself writes are taken, each with one complete quoted value, and no part of the file is run. A file that ends inside a quote loads nothing. A base commit from it that `git` could read as an option is not used.
- **Your `.stride.md` is still yours to read first.** Its commands run when you claim and complete tasks, so review it in a project you did not write.
