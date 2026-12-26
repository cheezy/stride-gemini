# Security Model

This document describes what the **stride-gemini** extension sends over the network for its claim heartbeat, session signal, step events and waiting signal, for a reviewer deciding whether to install it. Every claim is backed by the extension's own code: [`hooks/stride-hook.sh`](hooks/stride-hook.sh), its PowerShell twin [`hooks/stride-hook.ps1`](hooks/stride-hook.ps1), and [`hooks/hooks.json`](hooks/hooks.json).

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
- **The prompt is never read.** The `agent-step` phases read only the agent's name (`tool_input.agent_name`, else `tool_input.subagent_type`) and a top-level `tool_use_id`, inside `jq` (in PowerShell, one JSON parse whose text is dropped at once), each checked against a fixed charset; the prompt, any description and `tool_response` never reach a shell variable, a file or a request. The completion's skipped steps are read from `workflow_steps` in `.stride/.outcomes-<stem>.json` (name, `dispatched`, `reason_code` and `reason`, cut to 200 code points); that `reason` is the only free text a step post carries.
- **Never sent:** the prompt, `tool_use_id`, the tool call's command, the agent name, hook output, file contents or diffs.
- **Hook outcomes send the failing command.** A failed `after_doing` or `before_review` (W3284) posts the failing `.stride.md` line as `failed_command`, cut to 200 characters at a word boundary; the server redacts what it recognises. A command line can hold a secret, so keep secrets out of `.stride.md` lines. Its stdout and stderr are never sent. The attempt counters are empty files, `.stride/.hook-attempt.*`.
- **Local files:** `.stride/.step-sent.*` (empty markers), `.stride/.agent-step.*` (a start time in milliseconds) and `.stride/.heartbeat-body.*` (removed after each post). Neither a symlinked `.stride/` nor a symlinked outcomes file or stamp is read. Log lines are tagged `step=<name>` and carry fixed fields only; never a body, a reason or the token.
- **What reaches the model:** nothing. The phases print nothing and always exit 0.
- **Opt-out:** the heartbeat's opt-outs turn them off too.

## The waiting signal

While a task is claimed, the hooks tell the server when Gemini asks the user something and when the agent goes on (W3391, a port of stride W3378).

- **Request:** `POST /api/tasks/<id>/activity` with the heartbeat's headers, hosts, token handling and 2-second limit, and the body `{"claim_id":<n>,"events":[<event>],"client":{"plugin":"stride-gemini","version":"<v>"}}`. `<event>` is one of three fixed texts: `{"step":"user_wait","state":"started","kind":"permission"}`, the same with `"kind":"question"`, and `{"step":"user_wait","state":"finished"}`.
- **What is read:** the event's name is a fixed word in `hooks/hooks.json`. From the `Notification` input the script takes two fields, `notification_type` and `details.type`, inside `jq` (the PowerShell twin's JSON parser), and only compares them with fixed names. That input also holds the message, the command and, for an edit, file contents; nothing of those leaves the parser. The hooks that end a wait never read their input.
- **Never sent, logged or stored:** the prompt or question, the answer, the notification's message, the command, file contents, the tool's name and the session id.
- **Local files:** `.stride/.user-wait.<task>.<claim>.main` (the kind and the time it opened), `.stride/.user-wait-on.<task>.<claim>` (the kind the server was told), `.stride/.user-wait-lock.<task>.<claim>` (a process number and a random value) and `.stride/.user-wait-refused.<task>.<claim>`; the PowerShell twin's child also leaves empty `.stride/.user-wait-child.*` output files. Completing the task removes the first two, and the next claim removes all of an older claim's. Log lines in `.stride/heartbeat.log` carry `step=user_wait` and fixed fields only.
- **No decision:** the waiting commands print nothing and always exit 0, also on an error of their own, so they never approve, deny or change a request. Gemini's `Notification` hook can only watch.
- **Opt-out:** `STRIDE_LIVE_REPORTING` and `live_reporting: off` turn it off too.

## Other network calls

The claim's attachment download, the changed-files upload, the Stop gate and the continuous-mode wait script also call the same API URL; the README describes each. Not all of them keep the token off the command line yet: the changed-files upload in `hooks/stride-hook.sh` and the Stop gate in `hooks/stride-stop-gate.sh` pass it as a curl `-H` argument, so it is visible in the process list while that bounded call runs. The PowerShell twins make their calls in-process.
