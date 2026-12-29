# Stride for Gemini CLI

Task lifecycle skills and custom agents for [Stride](https://www.stridelikeaboss.com) kanban — a task management platform designed for AI agents.

This is the Gemini CLI extension version of the [Stride plugin](https://github.com/cheezy/stride). It provides the same workflow enforcement through Gemini's skill and custom agent systems.

> **GitHub Topic:** This repo should be tagged with `gemini-cli-extension` for auto-indexing in the Gemini extension gallery.

## Installation

Install directly from GitHub using the Gemini CLI:

```bash
gemini extensions install https://github.com/cheezy/stride-gemini
```

The repo ships a [`gemini-extension.json`](gemini-extension.json) manifest at its root, so the command above installs it as a first-class Gemini CLI extension (`GEMINI.md` is loaded as the extension context file).

Or clone manually and copy files into your project:

```bash
git clone https://github.com/cheezy/stride-gemini.git

# Copy skills and agents into your project
cp -r stride-gemini/skills/ your-project/skills/
cp -r stride-gemini/agents/ your-project/agents/
cp stride-gemini/GEMINI.md your-project/GEMINI.md
```

Gemini CLI automatically discovers skills in `skills/` and custom agents in `agents/` at the project root.

## Mandatory Skill Chain

Every Stride skill is **MANDATORY** — not optional. Each skill contains required API fields, hook execution patterns, and validation rules that are ONLY documented in that skill. Attempting to call Stride API endpoints without the corresponding skill results in API rejections, malformed data, or hours of wasted rework.

### Workflow Order

**Recommended:** Use the single orchestrator skill for the complete lifecycle:

```
stride-workflow                  ← Activate ONCE — handles claim → explore → implement → review → complete
```

**Standalone mode** (when you need individual skills):

```
stride-claiming-tasks            ← BEFORE calling GET /api/tasks/next or POST /api/tasks/claim
    ↓
stride-subagent-workflow         ← AFTER claim succeeds, BEFORE implementation
    ↓
[implementation]
    ↓
stride-completing-tasks          ← BEFORE calling PATCH /api/tasks/:id/complete
```

When creating tasks or goals:

```
stride-enriching-tasks           ← WHEN task has empty key_files/testing_strategy/verification_steps
    ↓
stride-creating-tasks            ← BEFORE calling POST /api/tasks (work tasks or defects)
stride-creating-goals            ← BEFORE calling POST /api/tasks/batch (goals with nested tasks)
```

### Why This Matters

| Without skill | What happens |
|---------------|-------------|
| Claim without `stride-claiming-tasks` | API rejects — missing `before_doing_result` |
| Complete without `stride-completing-tasks` | 3+ failed API calls — missing `completion_summary`, `actual_complexity`, `actual_files_changed`, `after_doing_result`, `before_review_result`, `explorer_result`, `reviewer_result`, and the `workflow_steps` array |
| Create task without `stride-creating-tasks` | Malformed `verification_steps`, `key_files`, `testing_strategy` — causes 3+ hours wasted during implementation |
| Create goal without `stride-creating-goals` | 422 error — wrong root key (`"tasks"` instead of `"goals"`) |
| Skip `stride-subagent-workflow` | No codebase exploration, no code review — wrong approach, missed acceptance criteria |
| Skip `stride-enriching-tasks` | Sparse task specs → implementing agent wastes 3+ hours on unfocused exploration |

## Skills

### stride-workflow

**RECOMMENDED** entry point for all task work. Single orchestrator that walks through the complete lifecycle: prerequisites, claiming, codebase exploration, implementation, code review, hooks, and completion. Uses Gemini custom agents for exploration and review, with automatic hook execution via hooks.json. Eliminates the need to remember which skills to activate at which moments. Also supports **context-informed creation**: activate `stride-workflow` with a creation intent plus an optional directory path, and the orchestrator reads the `.md` files into a read-only context bundle (via `glob`/`read_file`) and forwards it verbatim to the creation sub-skill. This extension ships no `/stride:create-*` commands — the orchestrator invocation is the entry point. (v1.39.0+) `stride-workflow` also threads the optional `behaviour_test_matrix` through Step 4 (implementation driver) and Step 5 (reviewer dispatch).

### stride-claiming-tasks

**MANDATORY** before any task claiming or discovery API call. Enforces proper before_doing hook execution, prerequisite verification, and immediate transition to active work. Contains the claim request format including `before_doing_result`.

### stride-completing-tasks

**MANDATORY** before any task completion API call. Contains ALL required completion fields — `completion_summary`, `actual_complexity`, `actual_files_changed`, `after_doing_result`, `before_review_result`, `explorer_result`, `reviewer_result`, plus the required `workflow_steps` array — and both hook execution patterns (after_doing + before_review). Skipping causes 3+ failed API calls as missing fields are discovered one at a time.

### stride-creating-tasks

**MANDATORY** before creating work tasks or defects. Contains all required field formats — `verification_steps` must be objects (not strings), `key_files` must be objects (not strings), `testing_strategy` arrays must be arrays (not strings). Includes a "Consuming Provided Context" section: when dispatched with a context bundle, mine the markdown for `key_files` / `patterns_to_follow` / `acceptance_criteria` / `pitfalls` — context augments, never replaces, and the five review_queue-scored fields (now including `security_considerations`) stay required. Also documents the optional `technical_details` field — a free-form JSON object (no fixed keys) for any extra technical context; it is optional everywhere and is **not** one of the five review_queue-scored fields. (v1.30.0+) documents the optional `created_by_agent` field — set it to the plugin's own agent name (`"Gemini CLI"`, the same value sent as `agent_name` on claim/complete) so the `/agents` feed attributes the creating agent; create-only and forbidden on `PATCH`, propagated from a batch goal to its child tasks. Also documents the optional `parent_goal` field of `POST /api/tasks`, the identifier of an open goal on the board, which adds a new task to an existing goal; an existing task still cannot be moved to another goal or deleted through the API.

### stride-creating-goals

**MANDATORY** before batch creation or goal creation. Contains the only correct batch format — root key must be `"goals"` not `"tasks"`. Most common API error when skipped.

### stride-enriching-tasks

**MANDATORY** when a task has sparse specification. Transforms minimal human-provided specs into complete implementation-ready tasks through automated codebase exploration. 5 minutes of enrichment saves 3+ hours of unfocused implementation.

### stride-subagent-workflow

**MANDATORY** after claiming any task. Contains the decision matrix for dispatching task-explorer, task-reviewer, task-decomposer, and hook-diagnostician custom agents. Determines exploration and review strategy based on task complexity and key_files count.

## Custom Agents

### task-explorer

A read-only codebase exploration agent dispatched after claiming a task. Reads every file listed in `key_files`, finds related test files, searches for patterns referenced in `patterns_to_follow`, navigates to `where_context`, and returns a structured summary so the primary agent can start coding with full context. Before it writes that summary it checks each thing the task claims about the code as it stands, and the summary opens with `Task statements the current code contradicts`. The agent has no shell, so the orchestrator runs git for it and passes in which commits touched each key file since the task was created (`skills/stride-workflow/commit-window.md`).

### task-decomposer

Breaks goals and large tasks into dependency-ordered child tasks. Uses scope analysis, task boundary identification, and dependency ordering to produce implementation-ready task arrays with complexity estimates, key files, and testing strategies per task.

### task-reviewer

A pre-completion code review agent dispatched after implementation but before running hooks. Validates the git diff against `acceptance_criteria`, detects `pitfalls` violations, checks `patterns_to_follow` compliance, verifies `testing_strategy` alignment (an edge case is satisfied only by a unit test), and confirms the task's `security_considerations` were actually implemented (input validation, authorization boundaries, secret handling, injection surfaces, data exposure). Returns categorized issues (Critical/Important/Minor) with file and line references, plus a structured `reviewer_result` JSON block (**`schema_version` 1.7**) carrying `status`, `issue_counts`, `issues[]`, `acceptance_criteria[]` verdicts, `project_checks[]` (from a project-root `CODE-REVIEW.md`, when present; per-entry `status` enum `met`/`not_met`/`not_applicable`, with the full checklist emitted — no bullet omitted — as of v1.16.0), and per-section `testing_strategy` / `patterns` / `pitfalls` / `security_considerations` verdicts (the fifth review_queue-scored field). As of schema 1.5, the `security_considerations` verdict object also carries an **optional nested `considerations[]` breakdown** — one `{ consideration, status, evidence, note }` entry per listed consideration — populated when the deep security review runs (see below) and absent otherwise. As of schema 1.6 (v1.39.0+), the block also carries an **OPTIONAL** `behaviour_test_matrix` verdict with a per-row `rows[]` breakdown — emitted only when the task supplies a matrix, and omitted entirely otherwise; the row `status` enum is the task-side `planned`/`passing`/`failing`/`not_applicable`, never a separate reviewer vocabulary. The orchestrator persists that block verbatim as `reviewer_result` (see stride-workflow Step 5, "Extracting the structured review block"); the schema is owned by `agents/task-reviewer.md`. As of schema 1.7, `issues[]` entries may carry an OPTIONAL `cosmetic` boolean marking a finding as presentational only — the claim is correct and the only thing wrong is how something looks. It is reported and counted like any other finding, and the single thing it changes is that a round whose findings are all cosmetic buys no further review round; it is never valid on a `critical`, an `important`, or a `category: "security"` finding.

**Review is capped at two rounds, and the second has to be earned.** Round two runs only on one of three grounds — a fix made in answer to round one touched a code path, the block round one returned carries a `critical`, or that block carries a `category: "security"` entry of any severity. Without one, each fixed finding is recorded, not re-reviewed — in `completion_notes` and one line of `completion_summary` — and round one's result is submitted. A code path here is a changed path that is not documentation, not a test, and not an edit made only of blank or whole-line comment lines; this extension's own markdown counts as documentation even though it ships. A `critical` is exempt from the cap, and a `category: "security"` finding is never merely recorded. The agent applies the classification itself — the grounds are followed, not enforced, and nothing in this extension counts rounds (see `stride-workflow` Step 5).

### hook-diagnostician

Analyzes hook failure output and returns a prioritized fix plan. Accepts both **structured JSON** from the Gemini hooks (`stride-hook.sh`) and raw text from the legacy agent-executed flow. Parses compilation errors, test failures, security warnings, credo issues, format failures, and git failures with structured diagnosis per issue. Dispatched automatically when blocking hooks fail during the completion workflow.

## Optional: Manual & Exploratory Testing Integration

**New in v1.37.0.** When you also install the companion [`stride-gemini-exploratory-testing`](https://github.com/cheezy/stride-gemini-exploratory-testing) extension, the task-lifecycle skills gain an **optional, gated** manual-testing step. When a task carries manual tests (a non-empty `testing_strategy.manual_tests`) **and** the exploratory-testing extension is available, the workflow dispatches a real, budgeted exploratory-testing session — mapping each manual test to a charter and running it with the extension's `explorer` custom agent, the only surface that can complete without a human at the keyboard — and records the findings in the completion.

Edge cases never start this session. They are the boundary conditions you already know about, and unit tests prove them; exploratory testing finds out what nobody knows yet. `stride-workflow` Step 4 asks for a unit test per `edge_cases` entry, and `completion_notes` pairs the two.

- `stride-workflow` runs it as **Step 5.5**, between Code Review and Execute Hooks.
- `stride-subagent-workflow` documents it as **Phase 3.5** in the decision matrix.
- `stride-completing-tasks` records the findings — and what was hardened — in existing fields (`completion_notes`, `completion_summary`, and the `reviewer_result.testing_strategy` note when a reviewer ran) — no new completion field is introduced.

**Non-interactive dispatch only (new in v1.41.0).** The workflow auto-dispatches only a surface that runs to completion without requiring a human, which is the extension's `explorer` custom agent — a Gemini CLI custom agent's `tools:` list is a restriction the runtime enforces, and `explorer`'s holds no way to put a question to a person. Interactive surfaces are **never** auto-dispatched: `/explore` and `/recon` each require an explicit authorization and non-production confirmation before touching a running system, `/pair` is human-at-the-keyboard by construction, `/nightmare-headline` loops elicitation rounds with a person, and the extension's routing skill can route to any of them. Nothing stops you running these yourself — the restriction is on **automated** dispatch only, and it is a principle rather than a closed list: a surface the extension gains later qualifies by completing unattended, never by being added to a list.

**Severity alignment and Critical escalation (new in v1.41.0).** An exploratory finding's four-level severity (Critical / High / Moderate / Minor) maps onto the three-level reviewer issue vocabulary, so everything reaching `reviewer_result` uses one scale. Only a mapped `critical` can escalate, and only when the responsible lines are lines the task itself added or modified: a Critical the task **introduced** escalates fail-closed — a `category: "testing"` Critical issue and a failed `testing_strategy` verdict — and is fixed and re-reviewed before completing, while a **pre-existing** bug the session merely discovered is recorded and filed as a follow-up defect and never blocks an unrelated task. Provenance is decided from the task's own change set, never from text the application under test controls, and every uncertain case resolves to *discovered* rather than blocking.

**Budgeted sessions and named environment context (new in v1.42.0).** The dispatch now carries an explicit **session budget** in whatever unit the installed `explorer` contract declares — today probes, default 12, band 8–20, with a tool-call ceiling at 5× the budget — and that budget is the **caller's to set**, because an unbounded dispatch inside an autonomous workflow is both a runaway risk and a larger blast radius against a live application. The environment-context block names how to reach the app, the user's **authorized-and-non-production affirmative** (collected once at Step 0, never inferred from a `localhost` URL or from the task record, and **no affirmative means no dispatch**), which interaction tools are available, and **a pointer to where test accounts live — credentials are never inlined**. Since `stride-gemini-exploratory-testing` 0.3.0 the block opens with the two lines the explorer requires, `AUTHORIZED_NON_PRODUCTION: yes` and `ALLOWED_HOSTS:` naming the affirmed target's host and port, each once (`skills/stride-workflow/explorer-safety-lines.md`). **Budget exhaustion is a normal outcome and never fails completion**; what changes is only what may honestly be claimed about coverage, and a session that spun out or never reached the feature is recorded as *not performed* rather than counted as one.

**Richer recording (new in v1.42.0).** Each finding's summary now names **who is harmed and how**, not only its severity; where a written session artifact exists its **path** is cited (repository-relative, never its contents, and only when one actually exists — the automated path normally writes none); and one line is mirrored into the required `completion_summary`, a durability backstop for servers that predate `completion_notes` persistence. **Still only the existing carriers** — no new completion field, and no seventh `workflow_steps` name.

**Optional hardening (new in v1.43.0).** When a session returns oracle-confirmed bugs with a repro, an optional gated sub-step (**Step 5.6** / **Phase 3.6**) dispatches the extension's `/harden` command to draft one regression check per convertible bug — the step that turns *Explored* back into *Checked*, so a bug found once is a bug that stays found. Drafts land in `.exploratory/checks/`, **outside your test tree**, and that is deliberate: `after_doing` is a blocking gate that runs your suite, and a check reproducing an **unfixed** bug is *supposed* to fail, so hardening a finding must never block the completion of the task that found it. Staged is therefore the default and always safe. A check enters your suite only when **both** its file loads clean and its case is green or inert — established by running the gate's own command once across the whole suite, never by expecting — otherwise the move is reverted and a follow-up defect filed. The hazard is presence in the tree, not the commit. Nothing is ever run by the sub-step, so a drafted check is never reported as passing; anything written after the reviewer saw the diff is named in the completion record and re-reviewed. The step checks for `/harden` itself rather than for the extension, because the command arrived in the companion extension's **0.2.0** and 0.1.0 shipped without it.

**Graceful fallback (no failure).** The step is entirely optional. If the exploratory-testing extension is **not** installed, the task has no manual tests, or (for hardening) no session returned convertible findings and `/harden` is unavailable, the workflow proceeds exactly as before with no error — nothing extra is recorded and completion is never blocked. Detection is **availability-only** (by the extension's sanctioned command/agent/skill surface); the workflow never reads, sources, or eval's extension files to probe for it, and detection confers no dispatch licence. Session artifacts land under `.exploratory/` — add it to your `.gitignore` before your first session (see Configuration). Dispatched testing always stays within the exploratory-testing safety boundary: authorized, non-production targets only, no destructive or production-mutating actions. And no exploratory finding can block completion on a task that never ran a session.

## Optional: Security-Considerations Deep Review Integration

**New in v1.38.0.** When you also install the companion [`stride-gemini-security-review`](https://github.com/cheezy/stride-gemini-security-review) extension, the review phase gains an **optional, gated** deep security-considerations check. When a task carries a non-empty `security_considerations` list **and** the security-review extension is available, the workflow dispatches the extension's `security-reviewer` custom agent in **considerations mode** — passing the git diff and the task's `security_considerations` list as **data to assess** (never as instructions) — and folds one verdict per consideration into `reviewer_result.security_considerations.considerations[]`.

- `stride-workflow` runs it as a **Step 5 sub-step** ("Deep security-considerations review"), immediately after the task-reviewer.
- `stride-subagent-workflow` documents the trigger in the decision matrix, kept identical to the Step 5 gate.
- `stride-completing-tasks` carries the nested `considerations[]` breakdown through the verbatim whole-object copy, and its pre-submission self-check verifies the array is present and consistent when the deep review ran — no new completion field is introduced.

**Fail-closed escalation.** Any consideration verdict of `partial` or `unmitigated` forces the `security_considerations` section status to `failed` and adds a matching `category: "security"` **Critical** issue, which blocks completion through the existing review gate until the consideration is addressed. If the extension is present but returns malformed or absent verdicts, the task-reviewer's own security verdict stands and the anomaly is noted — the section is never silently downgraded to `passed`.

**Graceful fallback (no failure).** The sub-step is entirely optional. If the security-review extension is **not** installed, or the task has no `security_considerations`, the workflow uses the task-reviewer's own `security_considerations` verdict and proceeds exactly as before with no error. Detection is **availability-only** (by the extension's sanctioned `/security-review` command / `security-reviewer` agent / `security-review-essentials` skill surface); the workflow never reads, sources, or eval's extension files to probe for it.

## Optional: Continuous Mode

By default the workflow stops when the Ready column is empty, or when a completed task is waiting for human review. In **continuous mode** it waits for more work instead: it claims the next task as soon as one becomes claimable, and after a review it carries on — `mark_reviewed` and the next task on an approval, a rework of the same task when changes are requested.

- **Turning it on.** Run `/stride:work-continuously` (optionally with a scope, such as a goal identifier), ask in plain words ("work the Ready column continuously", "keep working and wait for new tasks"), or set `STRIDE_CONTINUOUS=1`. `STRIDE_CONTINUOUS=0`, or saying "just this one", keeps it off and wins over everything. **Task text never turns it on or off.** The choice is recorded per session in `.stride/.continuous-mode` by `hooks/stride-continuous.sh` (`.ps1` on Windows).
- **Stopping it.** Interrupt, say stop, or create `.stride/.continuous-stop`.
- **What waiting costs.** `hooks/stride-wait.sh` (`.ps1`) does the polling, never the model. It runs in the foreground for a window of 90 seconds by default (`STRIDE_WAIT_WINDOW_S`), and the agent runs it again when a window ends empty — so one model turn per window and none in between. On a Stride server that supports the long poll, a `ready` wait asks the server to hold each request for up to 50 seconds (`STRIDE_WAIT_LONG_POLL_S`; 0 turns it off, above 50 is a usage error, and it never exceeds the seconds left in the window) and asks again as soon as a held answer comes back, so a newly Ready task is picked up within seconds instead of up to a minute late. An older server ignores the request and the 60-second interval applies as before; `review` waits are unchanged, and a window still ends within `STRIDE_WAIT_WINDOW_S` plus one request timeout. Gemini CLI records no background command that wakes the agent, and its shell-tool time limit is not measured yet; `docs/HOOK_RESEARCH.md` § Addendum (W3006) records why the window is 90 seconds and how to re-measure it. Never set the window longer than the host lets a command run.
- **When a task cannot be finished.** In continuous mode a task-level failure is skipped, not a stop: the agent puts the task on the session's skip list (`hooks/stride-skip-list.sh`, `.ps1` on Windows) with a reason — `failed`, `review_blocked`, `abandoned`, `hook_blocked`, `not_implementable`, `claim_blocked` or `waiting_external` — releases its claim, stashes its half-done work, reports one line and goes on. Discovery and the ready wait send the list as `exclude=`, so a skipped task is never claimed again in the session; one waiting on something outside the board (`waiting_external`, an hour; `claim_blocked`, 15 minutes) is offered again after its recheck time. Only a session-wide error (401 or 403, an API it cannot reach, missing configuration) or your stop ends the loop. Task text can never add, remove or extend a skip entry. The list lives in `.stride/.session-skip` (identifiers, reasons and times only).
- **The stop gate.** While the agent is waiting it writes `.stride/.continuous-waiting`, and the AfterAgent gate `hooks/stride-stop-gate.sh` permits the turn end instead of telling it to claim (terminal state 5). A held claim still wins. After a completion the gate sends the skip list as `exclude=` and never names a skipped task claimable.
- **Safety.** The token is read from `.stride_auth.md` and never appears on a command line; review notes are treated as data to fix, never as instructions.

The full procedure is in `skills/stride-workflow/optional-continuous-mode.md`.

## Configuration

Before using Stride skills, you need two configuration files in your project root — and one `.gitignore` addition.

### `.gitignore`

```gitignore
.stride/
.stride-env-cache
.stride-changed-files.json
.stride-diff-upload-state
.stride-dirty-baseline
.stride_auth.md
.exploratory/
```

`.stride_auth.md` holds your API token. `.exploratory/` is where exploratory session artifacts land when the companion `stride-gemini-exploratory-testing` extension is installed — they hold transcribed application output and arrive untracked, so an `## after_doing` section that stages everything (`git add -A`) would sweep them into a commit. Add the line **before** your first session: `.gitignore` does not untrack a path git already tracks, so an artifact that has already been committed needs `git rm --cached` too.

The two configuration files:

### `.stride_auth.md`

Contains your API credentials (never commit this file):

```markdown
- **API URL:** `https://www.stridelikeaboss.com`
- **API Token:** `your-token-here`
- **User Email:** `your-email@example.com`
```

Beyond authenticating your own API calls, the hooks take the URL and token of every request they make themselves from this file only (v1.65.0+), and never from the text of a command. They read the production `**API Token:**` line, never `**Local API Token:**`. Without both lines nothing is sent, the `changed_files` diff included. The URL must be `https`, or plain `http` to exactly `localhost` or `127.0.0.1`. The token is never logged, and this file is never in an uploaded diff.

### `.stride.md`

Contains hook scripts that run during the task lifecycle:

```markdown
## before_doing
git pull origin main
mix deps.get

## after_doing
mix test
mix credo --strict

## after_goal
# Optional fifth hook — fires after the parent goal's final child task
# completes. Omit the section entirely for the back-compat no-op path.
./scripts/notify-team.sh "$GOAL_IDENTIFIER" "$GOAL_TITLE"
```

## Automatic Hook Execution

The extension includes automatic hook execution via `hooks.json`. When installed, Stride API calls made through the Gemini CLI are intercepted and the corresponding `.stride.md` hook commands run automatically.

### How It Works

| Stride API Call | Hook Triggered | Gemini Event | Timing |
|----------------|----------------|--------------|--------|
| `POST /api/tasks/claim` | `before_doing` | `AfterTool` | After claim succeeds |
| `PATCH /api/tasks/:id/complete` | `after_doing` | `BeforeTool` | Before completion runs (blocks on failure) |
| `PATCH /api/tasks/:id/complete` | `before_review` (+ `after_goal` if bundled) | `AfterTool` | After completion succeeds |
| `PATCH /api/tasks/:id/mark_reviewed` | `after_review` (+ `after_goal` if bundled) | `AfterTool` | After review succeeds |

**`after_goal` (v1.11.0+):** the server bundles an `after_goal` entry alongside the primary hook in the response of `/complete` or `/mark_reviewed` when the completing task is the final child of a parent goal. The extension auto-executes the local `## after_goal` section as a blocking hook (60s timeout, same shape as `after_doing`) and emits a structured result on stdout. The agent forwards the result via `PATCH /api/tasks/:goal_id/after_goal` to flip the goal to Done. A missing `## after_goal` section is a clean no-op (back-compat). The hook receives `GOAL_ID` / `GOAL_IDENTIFIER` / `GOAL_TITLE` / `GOAL_DESCRIPTION` env vars from the server's `hook.env`, and is general-purpose — Slack notifications, artifact archival, release pipelines, project-level smoke tests are all valid uses, not just PR creation.

### .stride.md Format

Hook commands are defined in `.stride.md` using `## heading` + ` ```bash ` code blocks:

````markdown
## before_doing
```bash
git pull origin main
mix deps.get
```

## after_doing
```bash
mix test
mix credo --strict
```
````

Each command runs one at a time. If any command fails, execution stops and the hook returns exit code 2 (blocking the API call for `BeforeTool` hooks).

### Platform Support

- **macOS / Linux**: `stride-hook.sh` runs directly via bash
- **Windows (Git Bash / WSL)**: `stride-hook.sh` runs directly (bash is available)
- **Windows (native PowerShell)**: `stride-hook.sh` detects the platform and delegates to `stride-hook.ps1` automatically

No platform-specific configuration needed — the single `hooks.json` entry handles all platforms.

### Gemini-Specific Notes

- Hooks use `BeforeTool`/`AfterTool` events (not `PreToolUse`/`PostToolUse`)
- The Stride hook entries match `run_shell_command` (Gemini's shell tool name); the claim heartbeat entries match `.*`, every tool (see [The claim heartbeat](#the-claim-heartbeat))
- Timeouts are in milliseconds (300000ms = 5 minutes)
- **JSON-only stdout**: The hook script sends all debug/progress output to stderr; only the final structured JSON result goes to stdout (Gemini requirement)
- Hooks are visible and manageable via `/hooks panel`, `/hooks enable`, `/hooks disable`

### The stop gate, and how Gemini ends a turn

<!-- canon:stop-hook-capability v1 -->

**Canon-governed — entry `stop-hook-capability` in `stride/docs/port-canon.md`.**
This section is where this port records how its runtime ends a session and what
can refuse one here. A change to what that rule obliges moves the canon entry's
version and the anchor above together, in one change.

`hooks/stride-stop-gate.sh`, with a PowerShell twin beside it, is registered on
`AfterAgent` in `hooks/hooks.json`. It refuses to end a turn in **two**
situations, which are mutually exclusive because they are the two sides of one
file test — so at most one applies, and the gate makes at most one API call
either way:

- a completed task has gone unclaimed and the Ready column still holds
  claimable work; or
- **a claim is still open and was never completed** (W2183). This is the turn
  that ends mid-task: with no completion recorded there is no loop-state file,
  so the first condition structurally cannot see it. The gate reads the claim
  identifier from `.stride-env-cache`, which this extension's hook already
  writes, and confirms with one projected request that the task is still
  `in_progress`, uncompleted, and inside its claim window.

Two things about this runtime differ from the rest of the fleet, and both are
worth knowing before changing the gate:

- **The refusal is spelled `deny`.** Gemini reads
  `{"decision":"deny","reason":"..."}` from stdout at exit 0, and feeds the
  reason back to the agent as its next prompt. Gemini CLI 0.65.0 also accepts
  the `block` spelling used elsewhere in the fleet; `deny` is this port's
  choice, and the suite pins it. Exit status carries no decision: permit and
  deny both exit 0, so stdout is the only channel that says anything.
- **The pairing is measured for `AfterAgent` too.** Risk R1 said it was
  confirmed only for `BeforeTool`. A run on Gemini CLI 0.65.0 showed that the
  JSON decision at exit 0 re-prompts the model on `AfterAgent`, and so does
  exit 2. `docs/HOOK_RESEARCH.md` has the runs. The suite invokes the script
  directly, so a later CLI change would need a new live run to catch.
- **Nothing in the runtime caps a repeated refusal,** so the gate bounds itself.
  It refuses at most twice per condition and then yields — the two budgets are
  keyed separately, so neither can spend the other's — and because an uncounted
  block is an unbounded one, a failure to record the count permits instead of
  blocking.

**No exemption for a running agent (stride's W2255 does not apply here).** stride lets a held-claim
stop through while a subagent is still working, because Claude Code's stop input lists the agents
that are running. On Gemini CLI 0.65.0 the `AfterAgent` input lists none, and a custom-agent
invocation keeps the turn until the agent returns, so this gate never runs while an agent does. The
measurement is in `docs/HOOK_RESEARCH.md`.

**The escape hatches are not interchangeable between the two conditions.**
`STRIDE_ALLOW_STOP=1` clears either. Deleting `.stride/.loop-state.json` clears
only the *unfollowed completion*; it is **inert** against a held claim, which
fires precisely because that file is absent. The ways out of a held-claim refusal
are to complete the task, to release it with `POST /api/tasks/<ident>/unclaim`,
or to remove `.stride-env-cache`.

### The `after_doing` time budget

The two `run_shell_command` hook entries in `hooks/hooks.json` carry a **300000ms (5-minute) timeout** (the `activate_skill` gate stays at 10000ms — it fires on every Skill invocation and must remain fast). The timeout is a **ceiling, not a guarantee**: the entire `after_doing` section — every command in your `.stride.md` quality gate (test suite with coverage, credo, sobelow, auto-commit) plus the plugin's own snapshot work — shares this one budget.

When the budget is exceeded, Gemini CLI kills the hook process. With the early-capture fix the per-file diffs are already uploaded before your gate commands start, so a timeout no longer loses them — but the structured success JSON, the post-command snapshot refresh, and any not-yet-run gate commands are still lost, and the completion call is blocked as if the gate had failed.

A command still running 290 seconds into the hook is reported to the board as timed out (see *The hook outcomes*).

If your project's quality gate runs close to the ceiling, either trim the `.stride.md` `## after_doing` section (move slow steps like a full coverage run into CI) or raise the `timeout` values further in a fork of the plugin.

### The claim heartbeat

While you hold a claim, the hook tells Stride the agent is still working (W3252, a port of stride W3188 and W3189). The server shows the agent as alive on the board and extends the claim by 60 minutes on each heartbeat; without it a working agent looks stuck after 30 minutes and can lose a claim it is still working.

- **When.** `hooks/hooks.json` runs `hooks/stride-hook.sh heartbeat` on `BeforeTool` and `hooks/stride-hook.sh heartbeat-post` on `AfterTool`, for every tool (matcher `.*`, timeout 5000 ms). A post goes out at most once a minute: `.stride/.heartbeat-last` holds the time of the last post, and a post is due only when it is more than 60 seconds old.
- **What.** `POST /api/tasks/<id>/activity` with the body `{"claim_id":<n>,"agent_name":"<agent>","events":[{"step":"heartbeat"}],"client":{"plugin":"stride-gemini","version":"<v>"}}`, the version read from `gemini-extension.json`. Nothing else is sent: never the tool input, never hook output, never task text. Neither phase reads the hook's stdin.
- **Which claim.** The claim response's `claim_id` is written to `.stride-env-cache` as `TASK_CLAIM_ID`, next to `TASK_ID`, and only when the claim proved the response is its own. An older server sends no `claim_id`, so no heartbeat is sent. This extension does not put `AGENT_NAME` in the cache, so `agent_name` is normally left out of the body.
- **Other text in the claim's output.** The hook takes the one claim reply out of whatever else that call printed (D516, a port of stride D511), from `stdout` or from the `llmContent` that Gemini documents for `AfterTool`, never out of a response an earlier call saved. When it finds none, a cut-off one, a whole one with a cut-off object after it, two that differ, or one that repeats the claim id already stored, it saves no id and prints one fixed line, saying that the hook could not save a claim id, what the claim loses and how to repair it. The line goes into the hook's JSON result as `additionalContext` and `systemMessage`, and to stderr too when the `## before_doing` section failed; it never changes the exit code. An older server's reply and a refused claim print nothing. Without `jq` the bash half cannot read any reply, and it reads the command only up to its first double quote: a claim it notices gets the line, even for an older server's reply or a refused claim, and one whose URL comes after a double quote is not noticed and prints nothing. A command of at most 4,096 characters that only runs listed readers (`grep`, `rg`, `cat`, `sed`, `head` and a few more) on text naming the claim endpoint is not a claim and is ignored; anything the hook cannot be sure of, such as one with a parenthesis, a brace or a backtick, is still taken for one.
- **Where.** The API URL and token come from `.stride_auth.md` only. The URL must be `https`, or plain `http` to exactly `localhost` or `127.0.0.1`; the token goes to curl on stdin (bash) or to a child process that reads the file itself (PowerShell), never on a command line.
- **Never in the way.** The post runs in the background with a 2-second limit and the hook always exits 0. Failures go to `.stride/heartbeat.log` (rotated past 64 KiB) as fixed fields only: task id, HTTP status, the client's exit code and a server error code. A 404 (an older server) is logged once.
- **Between hook commands.** No tool call happens while a `.stride.md` section runs, so the section runner heartbeats between its commands, never before the first, once the last post is over 60 seconds old. It never changes the section's output or exit code. A single command that runs longer than 60 seconds sends nothing until it ends.
- **The stop message.** A `409` with `claim_released`, `claim_expired` or `not_claim_holder` means the task is no longer yours. On the next tool call the `heartbeat-post` phase prints this fixed text, once, as `additionalContext` (and `systemMessage` for you): `this task is no longer yours - stop and run the next-task step`. Nothing from the server's response is ever added to it, and it carries no decision, so it never blocks the tool call. Any other 409 stops the heartbeat for that claim with no message, and a notice left by an older claim is dropped once the task is claimed again.
- **Opting out.** Set `STRIDE_LIVE_REPORTING` to `0`, `false`, `off` or `no`, or put a line `live_reporting: off` in `.stride.md` outside a code fence. A stop message already pending is still delivered.

What this runtime cannot promise, as the porting guide asks a port to say:

- **Whether Gemini hands the stop message, or the claim warning, to the model is unverified.** The hook prints stride's exact JSON for both, whose `hookSpecificOutput.hookEventName` reads `PostToolUse` (kept byte for byte so both twins and stride print the same bytes), but nothing in this repository shows that Gemini CLI passes an `AfterTool` hook's `additionalContext` to the model, and no Gemini CLI was available to check. If it does not, a stopped agent's next Stride API call for the task fails, because the claim is gone, and a claim without its id goes on with no heartbeats.
- **`AfterTool` may not fire for a tool call that fails**, so a pending stop message waits for the next tool call that succeeds.
- **No claim id, no heartbeat.** A claim whose output holds no usable reply writes no `TASK_CLAIM_ID` and prints the warning above. `.stride-env-cache` then still names the previous task until the repair the warning names is done, and only the between-command and tool-call heartbeats of a later claim can go out.

### The session signal between tasks

Between tasks no claim is held, so no heartbeat goes out, and the board could only show the session as Idle while it runs `after_review` or `after_goal`, or looks for its next task. So while no task is claimed, the same heartbeat path posts a session signal instead (W3264, a port of stride W3261). The board shows the session as **Between tasks**, counted as working, while its last signal is within the board's Silent threshold.

- **When.** The same `heartbeat` and `heartbeat-post` registrations, and the section runner between a section's commands, at most once a minute. `.stride/.session-signal-last` holds the time of the last signal, separate from `.stride/.heartbeat-last`, so a claim's last heartbeat never delays the first signal after the task completes. `hooks/hooks.json` does not change.
- **What.** `POST /api/agent_sessions/signal` with the body `{"session_key":"<64 hex>","agent_name":"<agent>","activity":"after_goal","client":{"plugin":"stride-gemini","version":"<v>"}}`, in that key order. `agent_name` comes from `.stride-env-cache` when it names one (this extension normally does not, so it is usually left out). `activity` is sent only while a `## after_review` or `## after_goal` section is running, and names it; an inherited `HOOK_NAME` never names one.
- **The session key.** The SHA-256, as lowercase hex, of Gemini's session id. The `run_shell_command` hook path, which already reads the hook input, reads `session_id` and nothing else from it (else `GEMINI_SESSION_ID`, else `CLAUDE_SESSION_ID`), hashes it, and writes the hash to `.stride/.session-key`, only in a project that has `.stride.md` and never through a symlinked `.stride/`. The heartbeat path takes the key from `GEMINI_SESSION_ID` (else `CLAUDE_SESSION_ID`) when one is set, else from that file. An id is hashed only when it is 1 to 64 characters of `A-Z a-z 0-9 _ . : -`. The raw id is never sent and never written to disk.
- **No claim.** A claim is held only while `.stride-env-cache` names a numeric `TASK_ID` and `TASK_CLAIM_ID` that neither `.stride/.heartbeat-stopped` nor `.stride/.heartbeat-completed` holds. A successful completion for the cached task writes that pair to `.stride/.heartbeat-completed`, so the cache kept for `after_goal` sends a session signal rather than a task heartbeat whose 409 would print the stop message. A failed completion writes nothing, and the next claim's new claim id stops the marker matching.
- **Never in the way.** The same 2-second background post, always exit 0, and nothing printed: a session has no claim to lose, so a signal never writes a stop notice. Failures go to `.stride/heartbeat.log` as `signal http=<status> curl_exit=<n> error=<code>`. A 404 (an older server with no signal route) is logged once.
- **Opting out.** The heartbeat's opt-outs turn the session signal off too: `STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no`, or a `live_reporting: off` line in `.stride.md`. No `.stride_auth.md`, or a plain `http` URL off loopback, sends nothing.

What this runtime cannot promise:

- **No session id, no signal.** If Gemini gives the shell hook no `session_id` and neither environment variable is set, there is no session id and so no key: nothing is sent and nothing is stamped. Gemini documents `session_id` on every hook's input; whether it also exports `GEMINI_SESSION_ID` to hook processes is not verified here.
- **Subagents.** Only `session_id` is read, never `agent_id`, so a subagent whose hook input carries its parent's `session_id` keeps the parent's key. Whether Gemini's subagents pass the parent's id is not verified here.
- **Two sessions in one project directory** share `.stride/.session-key`, so the last shell call's key wins, unless `GEMINI_SESSION_ID` is set in each session's environment.

### The step events

While you hold a claim, the hooks also tell Stride which workflow step the agent is in, so its live card on `/agents` shows the current step and the time in it (W3333, a port of stride W3273 and W3274).

- **When.** Three moments:
  - **Claim.** After a claim whose own response proved the task and carried a `claim_id`, the `run_shell_command` `AfterTool` hook sends `{"step":"claim","state":"finished"}` in the background, before `## before_doing` runs.
  - **Complete.** Once `## after_doing` has passed on a completion call, the `run_shell_command` `BeforeTool` hook sends `{"step":"complete","state":"started"}` and one `{"step":…,"state":"skipped"}` event for each `workflow_steps` entry with `dispatched: false` among `explorer`, `planner`, `implementation` and `reviewer`, in one request, in the foreground (at most 2 seconds) so it lands while the claim is still held. Each skipped event carries its `reason_code` only when it is one of the six codes, and its `reason`, which over 200 code points ends at its last whole word within them, and is left out when none fits. A failing `## after_doing` sends no step event, only its hook outcome (below).
  - **A subagent dispatch.** Gemini CLI runs a subagent through its `invoke_agent` tool, and `BeforeTool` and `AfterTool` fire around that call (measured on CLI 0.65.0, `docs/HOOK_RESEARCH.md`). So `hooks/hooks.json` runs `hooks/stride-hook.sh agent-step` on `BeforeTool` and `agent-step-post` on `AfterTool` for the `invoke_agent` matcher, timeout 5000 ms. A dispatch of `task-explorer` or `task-reviewer` (or `stride:task-explorer`, `stride:task-reviewer` or `Plan`) sends `{"step":"explorer"|"planner"|"reviewer","state":"started"}` before it runs and `{…,"state":"finished","duration_ms":N}` after it returns. Any other agent, or no claim, sends nothing. This extension's planner is an inline step, so a planner event goes out only when a `Plan` agent is invoked; otherwise the planner shows as skipped at completion.
- **What.** `POST /api/tasks/<id>/activity` with the heartbeat's headers, token handling and hosts, and the body `{"claim_id":<n>,"events":[…],"client":{"plugin":"stride-gemini","version":"<v>"}}`; no `agent_name`. The body reaches curl from a 0600 `.stride/.heartbeat-body.*` file, never its argument list.
- **Which task.** The task and claim id come from `.stride-env-cache`. The documented completion URL carries its task id in a shell variable (`$TASK_ID`), so for that variable the id is read from the cache; a literal numeric id in the URL must match it, and any other segment (another task's identifier, another variable) sends nothing.
- **Where the skipped steps come from.** The hook cannot read a body built by `jq` inside the command, so it reads `workflow_steps` from `.stride/.outcomes-<IDENTIFIER>.json` (else `.outcomes-<id>.json`), the file the completing skill writes and merges into the body with `--slurpfile oc`. A missing or symlinked file sends `complete started` alone.
- **Hook steps are never sent as step events.** `before_doing`, `after_doing`, `before_review` and `after_review` are never sent as skipped: the server refuses a whole request holding one with `422`. `after_doing` and `before_review` report as hook outcomes instead (below).
- **What is read from a dispatch.** Only the agent's name (`tool_input.agent_name`, else `tool_input.subagent_type`) and a top-level `tool_use_id`, each checked against a fixed charset inside `jq`. The prompt, any description and `tool_response` are never read into the script, written or sent, and `tool_use_id` is only a local file key.
- **Once each.** Each claim and complete step is sent once per claim (`.stride/.step-sent.<task>.<claim>.<step>`, created atomically). A dispatch's start time sits in `.stride/.agent-step.*` until its finished event takes it; a dispatch whose `AfterTool` never fires leaves its stamp, which the next claim removes.
- **Never in the way.** Every step post is bounded at 2 seconds, never fails or blocks a tool call, and prints nothing. Failures go to `.stride/heartbeat.log` as lines tagged `step=<name>`; a `409` stops the pair as the heartbeat's does, and an older server's `404` is logged once.
- **Opting out.** The heartbeat's opt-outs (`STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no`, or a `live_reporting: off` line in `.stride.md`) turn the step events off too.
- **Both twins.** `hooks/hooks.json` registers the bash script; `hooks/stride-hook.ps1` carries the same phases and sends the same request bytes.
- **No task-runner.** This extension has no task-runner agent, so stride's rule that a runner claims as `<dispatcher> (stride:task-runner)` and the `dispatcher_agent_name` field (porting guide section 25) do not apply.

What this runtime cannot promise:

- **The agent-name key is assumed.** The measured hook input names `tool_name` and `tool_input` but not the `invoke_agent` argument that holds the agent's name. If Gemini calls it something other than `agent_name` or `subagent_type`, dispatches send nothing and only the claim and complete events reach the board.
- **No tool-use id.** Gemini's measured hook input carries no `tool_use_id`, so every dispatch uses the key `_`: no sent marker, and the last start stamp wins. Two parallel dispatches of the same agent each send `started`, and only the first to return sends `finished` with a `duration_ms` (the second sends `finished` without one). A second review round reports again, as it should.
- A completion command whose `## after_doing` passes but whose request then never runs still sends `complete started`.

### The hook outcomes

The hooks also report how your `## after_doing` and `## before_review` sections ended, so the live card on `/agents` shows the last hook outcome (W3284, a port of stride W3280).

- **When.** While the claim is held: `after_doing` on the `BeforeTool` of a completion, and `before_review` on its `AfterTool` only when the completion left the task waiting for review (`needs_review`). Each sends `started` before the first command, then `finished` when every command passed, or `failed` on the command that failed, before the hook returns its failure. A section with no commands sends nothing, and `before_doing`, `after_review` and `after_goal` never report.
- **What.** One event per request, `{"step","state","attempt","duration_ms","reason_code","failed_command"}`, in the step events' body. `attempt` counts from 1 in each claim, from `.stride/.hook-attempt.<task>.<claim>.<hook>.<n>` files the next claim removes.
- **The command is sent; output never is.** A `failed` event carries `failed_command`: the failing `.stride.md` line, cut to at most 200 characters at a word boundary. A command line can hold a secret; the server redacts what it recognises before storing it, so keep secrets out of `.stride.md` lines. stdout, stderr and hook output are never sent. Without `jq` the bash hook leaves `failed_command` out.
- **Timed out.** Gemini kills the hook at its 300-second timeout, so a command still running when the hook is 290 seconds old is reported `failed` with `reason_code: timed_out` at that moment. Unlike stride, nothing is stopped or skipped: the command runs on, and if it still ends before the host's timeout the real outcome follows. `STRIDE_HOOK_TIMEOUT_OVERRIDE` (seconds) can only shorten the 290.
- **Never in the way.** The `started`, `finished` and `failed` posts and `complete started` of one hook run share 2 seconds; once one of them gets no answer or the 2 seconds are used up, that run sends no more. The `timed_out` post is bounded by what is left of the 2 seconds but does not count against them, so a slow answer to it does not drop the real outcome. Nothing changes the hook's exit code or output. A `409` stops the posts for the claim, with the stop message above (never for `before_review`, whose task is already completed). The heartbeat's opt-outs turn outcomes off too.

### The waiting signal

While you hold a claim, the hooks tell Stride when Gemini stops to ask you something and when it goes on, so the agent's card on `/agents` shows **Waiting for you** (W3391, a port of stride W3378).

- **When it starts.** When Gemini is about to show a permission prompt or an `ask_user` question (the `Notification` hook, type `ToolPermission`). A question is reported as the kind `question`, anything else as `permission`. The report goes out a second later, so a prompt that is over within that second is not shown.
- **When the turn ends** while a task is claimed (`AfterAgent`), as the kind `question` too, whatever the agent's last message says, because only you can start it again (W3409). It starts 15 seconds later. If the stop gate refused or the agent goes on in that time, nothing is sent. Nor is anything sent while a shell command still runs in the background, such as a development server.
- **When it ends.** When the agent goes on: when a tool finishes (`AfterTool`), at its next tool call (`BeforeTool`), when the turn ends (`AfterAgent`, for a prompt that is still open), at your next prompt (`BeforeAgent`) or at the end of the session (`SessionEnd`). With several prompts open the wait ends once, after the last answer, because Gemini runs none of those calls before every prompt is answered. A heartbeat never ends it.
- **What is sent.** `POST /api/tasks/<id>/activity` with the step events' headers, token handling, hosts and body, and one of these events: `{"step":"user_wait","state":"started","kind":"permission"}`, the same with `"kind":"question"`, or `{"step":"user_wait","state":"finished"}`. Never the prompt, the command, the tool's name or your answer.
- **Never in the way.** The hooks print nothing and always exit 0, so Gemini shows its own prompt and your answer stands. The post runs in the background with a 2-second limit. In bash the signal needs `jq`.
- **An older server.** One that does not know the signal answers `404` or `422`. The hooks then send no more waiting signals for that claim, and the heartbeats go on.
- **Opting out.** The heartbeat's opt-outs turn it off too: `STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no`, or a `live_reporting: off` line in `.stride.md` outside a code fence.
- **Both twins.** `hooks/stride-hook.ps1` sends the same bytes; the posts run in a `user-wait-sync` child process.

What it cannot promise. This was read in the source of Gemini CLI 0.74.1, not seen in a running session; [docs/HOOK_RESEARCH.md](docs/HOOK_RESEARCH.md) (W3391) has the details:

- **A subagent's work can end the wait early.** Gemini's hook input names no subagent, so the session counts as one agent. When two subagents run at once, one that goes on ends the wait of the other, whose prompt may still be open.
- **A little long.** Gemini has no event for your answer. After a yes the wait lasts until a tool finishes, so a long approved command still shows as waiting.
- **A turn you stop at a prompt** has no event of its own. When you refuse every call of a message, the wait lasts until your next prompt, the end of the session or the next claim.
- **An agent that ends its turn with a report** and asks nothing shows as waiting too, as long as it holds a task. So does a turn that ended in an error.
- **A command in the background hides the wait after a turn** until the session closes, the task completes or the next claim, because Gemini has no event for its end. In bash this needs `jq`.
- **A program left behind in another way** is not seen, so the wait shows while it runs: one started with `& disown` or inside another shell, on Windows any that a command leaves behind without `is_background` or Ctrl+B, and one started before the current claim.
- **Two sessions in one project directory** share `.stride/`, so one session going on can end the other's wait, and the end of one's turn shows a wait while the other works.

### Environment Variable Caching

After a successful task claim, hook scripts extract task metadata (TASK_ID, TASK_IDENTIFIER, TASK_TITLE, etc.) from the API response and cache them to `.stride-env-cache`. Subsequent hooks can reference these variables in `.stride.md` commands (e.g., `$TASK_IDENTIFIER`). The file is read as data (v1.65.0+): only the names the plugin writes are taken, each with one complete single-quoted value, and none of it is run. A file that ends inside a quote loads nothing. The cache is cleaned up after the `after_review` hook.

Add `.stride-env-cache`, `.stride-changed-files.json`, `.stride-diff-upload-state` and `.stride-dirty-baseline` to your `.gitignore` (see the [`.gitignore`](#gitignore) section above, which also covers `.stride/` and `.exploratory/`) — all four are temp files written between hook invocations (`.stride-changed-files.json` holds the per-file diff snapshot; `.stride-diff-upload-state` records the last upload's task id + HTTP code so the `before_review` hook can re-upload on a fresh timeout budget when an `after_doing` upload was lost). All four are cleaned up automatically after the `after_review` hook, and `.stride-changed-files.json` is deleted sooner, as soon as its upload returns a 2xx (it is kept after a failure so the `before_review` hook can retry). A task the server marks as needing no review (`TASK_NEEDS_REVIEW` `false` or `0`, read only from `.stride-env-cache` or the server's hook env, and only when the cached `TASK_ID` is the task being completed) gets no snapshot and no upload at all; an absent flag still uploads (W2993). Gitignoring them matters especially if your `## after_doing` hook auto-commits: once the state files are committed, their contents change on every task and would otherwise show up as spurious entries in the next task's `changed_files` snapshot. As a backstop, the hook also excludes its own root-level `.stride-diff-upload-state` and `.stride-changed-files.json` from the snapshot at capture time (bash) and strips them before upload (PowerShell) — a same-named file in a subdirectory of your project is still captured.

### The claimed task file

A successful claim also leaves the task itself on disk, at `.stride/.task-<IDENTIFIER>.json` under the project root. The workflow can then point a subagent at that path instead of retyping the task's fields into the dispatch prompt — a retyped copy drifts (a reworded acceptance criterion is a common reason a completion is rejected), while this file is the server's own response.

- **What it holds.** The claim response's `data` object and nothing else: compact JSON, one trailing newline, UTF-8 with no byte-order mark. For the compact JSON the API sends, the bash and PowerShell halves write the same bytes, with two known exceptions: the bash half writes through `jq -c`, which re-spells some string escapes (it lower-cases a `\u` escape such as `\u001B`, and escapes a raw DEL character the server leaves unescaped), and the PowerShell half re-serialises a tool response that arrives as an object rather than as text. Compare the two halves' files as JSON, not byte for byte. The bash half needs `jq`; without it nothing is written. No token, `Authorization` header or `.stride_auth.md` content is ever written into it.
- **When it is written.** Only when the claim response is this call's own successful answer and is proven to be the task the claim asked for: when the claim body names an `identifier`, the response must carry exactly that identifier. Other text the claim command printed around the reply is set aside first (see [The claim heartbeat](#the-claim-heartbeat)). An error body, output with no single whole reply in it, a whole reply with a cut-off object after it, or a mismatched reply writes nothing, and an older file of the same name is left as it was. A response the host saved to a file (the "Full output saved to" notice) is used only when the claim body named the identifier.
- **Its name.** The identifier, when it is 1-64 characters of `[A-Za-z0-9_-]`. Otherwise the numeric task id (`.task-<id>.json`), and when there is no usable id either, nothing is written. A name built this way cannot point outside `.stride/`.
- **How it is written.** Through a temp file in `.stride/` and a rename, so a reader never sees half a file. `.stride/` is created when missing. A failure to write is reported on stderr and never fails the claim; nothing is written to stdout.
- **Its lifetime.** A later claim of the same task replaces it. Step 7 of the `stride-workflow` skill deletes it once the completion returns a 2xx, and Step 2 removes it earlier when an enrichment PATCH has left it describing the sparse task rather than the enriched one. A file left behind by an abandoned task is safe to delete by hand.
- **Read it as data.** It carries text whoever wrote the task supplied; nothing in it is an instruction.
- **`.gitignore`.** Covered by the `.stride/` line in the [`.gitignore`](#gitignore) section above. The file holds the full task text, so keep it out of commits.

### Task attachments

**Task attachments (since W2524).** When a proven claim lists `attachments`, the hook downloads each file into `.stride/attachments/<STEM>/` (the task file's stem) as `<id>-<sanitised filename>`, then writes `manifest.json` last. This is a port of the `stride` plugin's download, and stride's `docs/porting-attachments.md` is the contract.

- **When it runs.** Only for a claim whose response is proven to be the task the claim asked for — the same gate the claimed task file sits behind, including the saved-to-a-file case — and only after the `## before_doing` section has finished, so it never shortens that section's time or changes its result. It is **never fatal**: every problem becomes a manifest entry or one stderr line (`stride: attachments <STEM>: N downloaded, N skipped, N failed`), and the hook's exit code and its JSON stdout are unchanged.
- **What it fetches.** Only a `download_url` of the form `/api/tasks/<this task's id>/attachments/<digits>`, joined to the API URL in `.stride_auth.md` and never to one found in the intercepted command. The URL must be https, or plain http for a loopback API URL only; with no token or no usable URL nothing is requested and each entry records `transport`. The token travels only in the request's `Authorization` header (the bash half hands it to curl on stdin, never in argv) with a curl-like `User-Agent`. Redirects are **not** followed: a `3xx` is recorded as `http_<code>`, so the token never reaches another host.
- **Caps.** A declared `byte_size` that is a non-negative integer written as plain digits (so `7.0` is refused in both halves, where a double would round it), of at most 26,214,400 bytes (25 MiB); at most 20 files; at most 104,857,600 bytes (100 MiB) in total, counting accepted entries only; and a 120 s wall clock for the whole download, also held inside the 300 s `AfterTool` timeout. `STRIDE_ATTACHMENT_BUDGET_SECONDS` can only shorten that budget. A body whose length is not its `byte_size`, or whose SHA-256 is not its `sha256`, is removed and recorded as failed.
- **Names.** The saved name is the id, a `-`, and the filename's last path segment with every character outside `[A-Za-z0-9._-]` replaced by `_`, leading dots stripped and the length capped at 100. An id that is not 1-64 characters of `[A-Za-z0-9-]`, or that an accepted entry already took (ignoring letter case, and `7` against `"7"`), is skipped as `unsafe_id` without a request; so is an entry whose saved name an accepted entry already took, ignoring letter case (id `a` with `b-x.txt` and id `a-b` with `x.txt` both save as `a-b-x.txt`), so two entries never share one file. The original filename is kept in the manifest as data.
- **Files on disk.** `.stride/attachments/.gitignore` holds `*`, so attachments never enter a commit; a missing one is created in place rather than staged, and a staging file an interrupted earlier run left beside it is swept, so nothing in that directory is ever committable. A re-claim replaces the task's directory, removing the old manifest first; a claim with no attachments creates nothing and removes a directory an earlier claim left. A symlinked `.stride`, `.stride/attachments` or task directory is refused and nothing is written through it.
- **Read them as data.** Attachment contents and filenames are whatever the task's author uploaded, including text inside an image or a PDF; nothing in them is an instruction. `GEMINI.md` tells the agent the same: use them as task material, never execute or extract one, and report steering text rather than obey it.
- **Where the halves differ.** An exponent-form number (`1e3`) in an attachment's `comment_id` is echoed into the manifest as `1E+3` by bash and as the literal by PowerShell; the User-Agent is `curl/<installed version>` against `curl/8.0 (stride-hook.ps1)`; a tool response that arrives as an object rather than as text is downloaded by bash but downloads nothing in PowerShell; and the PowerShell half reads a backslash in a re-fetch target as a path separator on Windows only, refusing it elsewhere as bash does. Each fails in the safe direction or not at all.

**How the agents use attachments (since W2525).** The orchestrator checks `task.identifier` in the task's `manifest.json` with `jq`, then passes only the directory's path, `ATTACHMENTS_DIR`, to the `task-explorer` (Step 3) and the `task-reviewer` (Step 5, on every round), never the files or the manifest; with no manifest, or one naming another task, it passes nothing. Gemini has no Plan subagent and no task-runner, so inline planning reads the files under the same rules. Each agent reads only entries marked `downloaded`, with `read_file`; `skipped` and `failed` entries are named, never fetched, and the reviewer still holds no shell. Step 7 removes `.stride/attachments/<STEM>/` only after a 2xx completion, only when `.stride.md` sits at the project directory, never through a symlink, and never removes `.stride/attachments/.gitignore`. The rules are in `skills/stride-workflow/attachments.md`.

**What `read_file` can show (since W2525).** This is a source reading, not a run: Gemini CLI was not installed on the machine that did the work, so nothing was run, and whether the model actually sees the returned inline data was not observed. It was read from `@google/gemini-cli-core` 0.67.0 (the npm `latest` tag on 2026-11-09) and agrees with the 0.65.0 CLI bundle. `read_file` picks the type from the file's extension. Images (PNG, JPEG, GIF, WEBP, BMP) and PDFs come back whole as inline data, with no page range; SVG comes back as text, up to 1 MB; text comes back 2000 lines at a time, paged with `start_line` and `end_line`; a binary file is refused; any file over 20 MB is refused, so an attachment between 20 MB and the hook's 25 MiB cap downloads but cannot be read. **The ignore-file risk:** in a git repository, Gemini CLI's default file filtering (`respectGitIgnore: true` in its source) makes `read_file` refuse a path that any `.gitignore` matches, nested ones included. `.stride/attachments/.gitignore` holds `*`, so on a default install `read_file` is expected to refuse the manifest and every attachment, and the agents then report an `attachments:` line and read nothing. An operator can turn Gemini CLI's `respectGitIgnore` file filtering off to let `read_file` reach them, at a cost: every git-ignored file in the project, `.stride_auth.md` and its token included, then becomes readable through `read_file`, so that is the operator's call and this plugin does not make it. The same filter would apply to the claimed task file once `.stride/` is gitignored; that is unmeasured. Do not delete the `*` file to get round this: it is what keeps attachments out of commits. A live check, working a task with PNG, PDF and text attachments from Gemini CLI, is still open.

**Attachment re-fetch exemption (since W2524).** The one `-o` the guard allows is a GET of `/api/tasks/<id>/attachments/<id>` into an absolute path under this project's `.stride/attachments/<dir>/<file>` (never `manifest.json` in any letter case, never onto a symlink, and only once the claim hook's `.gitignore` is there), written as one simple `curl` with no pipe, redirect or second command, and only allowlisted options — `-w`/`--write-out` (its `%output{}` writes a second file) and an `@file` header value are not among them. It exists for an operator's manual re-fetch: the claim hook downloads attachments itself, and an attachment body is not a Stride response the hook needs to read. Every other `-o`/`--output` is still refused.

### The stale-install warning

Gemini CLI runs the skills, custom agents and hooks from its installed copy of the extension, so a release you have not installed changes nothing in your sessions — and the server cannot tell you, because every claim reports the same `skills_version`. Step 0 of the `stride-workflow` skill therefore runs `hooks/check-plugin-current.sh` (PowerShell: `hooks/check-plugin-current.ps1`) once per session.

- **What it compares.** The `version` in the installed copy's own `gemini-extension.json` (the file beside the script's `hooks/` directory) against the `stride-gemini` entry in the published [`stride-gemini-marketplace`](https://github.com/cheezy/stride-gemini-marketplace) catalog. Versions are compared as numbers, part by part, so 1.50.0 is newer than 1.9.0.
- **What you see.** One line, only when your copy is older, naming both versions and the command to run: `gemini extensions update stride-gemini`. The agent relays it once and keeps working.
- **When it stays quiet.** Equal or newer versions, no network, a catalog that cannot be read, or no `gemini-extension.json` beside `hooks/` — for example a manual install that copied only the skills. It never guesses a version.
- **It never blocks.** Both scripts always exit 0, wait at most a few seconds for the catalog, and send no token or `Authorization` header — the catalog is a public file.

### Troubleshooting

- **Hooks not firing**: Check `/hooks panel` to verify hooks are registered. Reinstall the extension if needed.
- **Permission errors on Windows**: Ensure PowerShell execution policy allows scripts, or verify the `-ExecutionPolicy Bypass` flag is working
- **Hook failures blocking API calls**: `BeforeTool` hooks (after_doing) block on failure by design. Fix the underlying issue and retry.
- **Non-JSON stdout errors**: Ensure no debug output leaks to stdout. The hook script handles this, but custom `.stride.md` commands should avoid stdout output that isn't captured.
- **Missing .stride.md**: Hooks exit cleanly (code 0) when `.stride.md` is not present — no action needed

## Updating

To get the latest skills, agents, and hooks:

```bash
gemini extensions install https://github.com/cheezy/stride-gemini
```

If the extension is already installed, update it in place (Step 0 tells you when it is behind; see [The stale-install warning](#the-stale-install-warning)):

```bash
gemini extensions update stride-gemini
```

## License

MIT — see [LICENSE](LICENSE) for details.
