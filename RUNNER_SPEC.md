# Runner Specification

## Overview

A **runner** is any script or program that automates agent orchestration in this system. It reads the markdown-defined agents, checks schedules, executes agent cycles, tracks state, processes pipelines, evaluates alerts, and generates dashboards.

The runner is **framework-agnostic** — implement it in whatever language your project uses (Python, Node.js, Bash, Go, etc.). The only requirements are:

1. It can read and write files on disk (markdown and JSON).
2. It can invoke the Claude Code CLI (or equivalent LLM interface) with a prompt.
3. It can parse cron expressions (or a simplified schedule format).
4. It can make HTTP requests (for optional notifications — curl, urllib, https).

The runner does **not** replace the orchestrator. The orchestrator (`orchestrator/IDENTITY.md`) defines *what* should happen and *why*. The runner is the mechanical layer that makes it happen on schedule.

### State Directory

All runner state lives in `state/`:

```
state/
├── agents/          # Per-agent state files ({name}.json)
├── runs.json        # Append-only log of all run entries
├── alerts.json      # Active and resolved alerts
└── pipelines.json   # Active and completed pipeline instances
```

---

## Required Capabilities

### 1. Schedule Check

On each invocation, the runner determines which agents are due to run.

**Steps:**

1. List all agent directories under `agents/` (skip `standard-agent/` — it is a template).
2. For each agent, read `agents/{name}/HEARTBEAT.md` and extract the schedule from the `## Schedule` section. Supported formats:
   - Cron expression: `cron: 0 9 * * 1` (standard 5-field cron)
   - Human-readable: `Daily`, `Weekly (every Monday morning)`, `Every 6 hours`
3. Read `state/agents/{name}.json` to get `last_run` (ISO 8601 timestamp).
4. Compare current time against the schedule and `last_run` to determine if the agent is due.
5. Return a list of due agents, sorted by priority (overdue agents first, then by schedule order).

**Edge cases:**

- If `state/agents/{name}.json` does not exist, the agent has never run — treat it as due.
- If `last_run` is null, treat as due.
- If the agent's HEARTBEAT.md has no parseable schedule, skip it and log a warning.

---

### 2. Agent Execution

For each due agent, the runner executes a full heartbeat cycle.

**Steps:**

1. Read `agents/{name}/HEARTBEAT.md` to understand the cycle steps (Read Context, Assess State, Execute Skill, Log to Journal).
2. Read `agents/{name}/AGENT.md` for goals, KPIs, and skill registry.
3. Read `agents/{name}/RULES.md` for boundaries and handoff rules.
4. Invoke the Claude Code CLI (or equivalent) with a prompt constructed from the agent's files:

```
Run the {agent-name} agent cycle.

Follow the steps in agents/{agent-name}/HEARTBEAT.md exactly:
1. Read Context — read recent journal/ entries and knowledge/ files
2. Assess State — determine current status and most valuable action
3. Execute Skill — run the appropriate skill from agents/{agent-name}/skills/
4. Log to Journal — write a journal entry to journal/

Additional context:
- Agent definition: agents/{agent-name}/AGENT.md
- Agent rules: agents/{agent-name}/RULES.md
- Agent memory: agents/{agent-name}/MEMORY.md
- Output directory: outputs/
- Journal directory: journal/
- Today's date: {YYYY-MM-DD}
```

5. Capture the result and classify as one of:
   - `success` — cycle completed, outputs and/or journal entry produced.
   - `failed` — cycle errored or produced no output.
   - `skipped` — agent assessed state and determined no action was needed (this is a valid outcome).

6. Collect the list of output file paths created during this run.

**Timeouts:** Set a reasonable timeout per agent execution (recommended: 5 minutes). If exceeded, mark as `failed` with a timeout note.

---

### 3. State Update

After each agent execution, the runner updates state files.

**Run entry** — append to `state/runs.json`:

```json
{
  "id": "run_20260325_0900_podcast",
  "agent": "podcast",
  "skill": "research",
  "triggered_by": "schedule",
  "started_at": "2026-03-25T09:00:00Z",
  "finished_at": "2026-03-25T09:02:34Z",
  "status": "success",
  "outputs": [
    "outputs/2026-03-25_podcast_topic-research.md"
  ],
  "triggered_pipelines": ["content-repurpose"],
  "notes": "Researched 3 new topic candidates based on audience signals."
}
```

**Agent state** — update `state/agents/{name}.json`:

```json
{
  "last_run": "2026-03-25T09:02:34Z",
  "last_status": "success",
  "run_count": 14,
  "streak": 8,
  "kpi_snapshots": [
    {
      "date": "2026-03-25",
      "metrics": {
        "avg_downloads_7d": 2340,
        "completion_rate": 0.68
      }
    }
  ],
  "next_scheduled": "2026-04-01T09:00:00Z"
}
```

**State update rules:**

- `streak` increments on `success`, resets to `0` on `failed`. A `skipped` result does not affect streak.
- `kpi_snapshots` — if the agent's output or journal entry contains KPI data, extract and append a snapshot. Keep the last 12 snapshots (rolling window).
- `next_scheduled` — compute from the agent's HEARTBEAT.md schedule and the current time.

---

### 4. Pipeline Processing

Pipelines chain agents together. After each agent completes, the runner checks whether downstream agents should be triggered.

**Steps:**

1. Read `orchestrator/PIPELINES.md` for pipeline definitions. Expected format:

   ```markdown
   ## content-repurpose
   1. podcast → produces episode plan
   2. social-media → repurposes episode into posts
   3. newsletter → includes episode in weekly digest

   ## audience-research
   1. analytics → produces audience report
   2. podcast → adjusts topics based on report
   ```

2. Read the completed agent's `RULES.md`, specifically the `## Triggers` section, to identify any `On Completion` signals (e.g., `Signal pipeline: content-pipeline`).

3. For each matching pipeline:
   - Check if the required output from the current step exists (e.g., does the episode plan file exist in `outputs/`?).
   - If yes: queue the next agent in the pipeline with `triggered_by: "pipeline"`.
   - If no: log the skip reason and pause the pipeline step.

4. Update `state/pipelines.json` with the current pipeline state.

**Pipeline evaluation rules:**

- A pipeline step is `completed` when its agent runs successfully and produces the expected output.
- A pipeline step is `failed` when its agent fails.
- A pipeline step is `paused` when its condition is not met (missing output, agent skipped).
- A pipeline is `completed` when all steps are `completed`.
- A pipeline is `failed` when any step is `failed` and has no retry policy.

---

### 5. Alert Evaluation

After all runs and pipeline updates, the runner checks for conditions that require attention.

**Alert types:**

| Type | Condition | Default Severity |
|------|-----------|-----------------|
| `run_failed` | An agent's run status is `failed` | `warning` |
| `overdue` | An agent has missed more than 1 scheduled cycle (current time > `next_scheduled` + 1 full cycle interval) | `warning` |
| `kpi_decline` | An agent has 2 or more consecutive declining KPI snapshots (any tracked metric) | `warning` |
| `pipeline_stuck` | A pipeline step has not completed within 48 hours of starting | `critical` |

**Steps:**

1. Scan `state/agents/*.json` for overdue agents.
2. Scan `state/agents/*.json` for KPI decline patterns — compare the last 3 `kpi_snapshots` entries.
3. Scan `state/pipelines.json` for steps that have been `active` or `paused` for more than 48 hours.
4. Check the latest `state/runs.json` entries for `failed` status.
5. For each detected condition:
   - Check if an active (unresolved) alert already exists for the same agent and type. If so, do not create a duplicate.
   - If new, append an alert to `state/alerts.json`.
6. If severity is `warning` or `critical`, also write a journal entry to `journal/` with the format `YYYY-MM-DD_HHMM.md`:

   ```markdown
   # Alert: {type} — {agent}

   **Severity:** {severity}
   **Message:** {message}

   ## Details
   {context about what triggered the alert}

   ## Suggested Action
   {what the human or orchestrator should do}
   ```

**Severity escalation:** If an alert of type `overdue` or `kpi_decline` remains unresolved for 7 days, escalate from `warning` to `critical`.

---

### 6. Dashboard Generation

After every runner invocation, regenerate `STATUS.md` at the project root from all `state/` data.

**STATUS.md format:**

```markdown
# System Status

> Last updated: {YYYY-MM-DD HH:MM UTC}

## Agent Status

| Agent | Last Run | Status | Streak | Next Scheduled |
|-------|----------|--------|--------|----------------|
| podcast | 2026-03-25 09:02 | success | 8 | 2026-04-01 09:00 |
| social-media | 2026-03-24 14:00 | success | 3 | 2026-03-25 14:00 |

## Active Pipelines

| Pipeline | Current Step | Status | Started |
|----------|-------------|--------|---------|
| content-repurpose | social-media (step 2/3) | active | 2026-03-25 09:02 |

## Alerts

| ID | Type | Agent | Severity | Message | Created |
|----|------|-------|----------|---------|---------|
| alert_003 | kpi_decline | newsletter | warning | Open rate declining for 3 weeks | 2026-03-23 |

## KPI Trends (Last 4 Snapshots)

### podcast
| Date | Avg Downloads (7d) | Completion Rate |
|------|-------------------|-----------------|
| 2026-03-25 | 2,340 | 68% |
| 2026-03-18 | 2,210 | 65% |
| 2026-03-11 | 2,050 | 63% |
| 2026-03-04 | 1,890 | 61% |
```

**Generation rules:**

- Only include agents that have at least one run in `state/runs.json`.
- Only include active (non-completed, non-resolved) pipelines and alerts.
- Show the last 4 KPI snapshots per agent (if available).
- If no data exists for a section, show `_No data yet._` instead of an empty table.

---

### 7. Notifications

After events occur (runs, alerts, pipeline changes), the runner optionally sends notifications to configured providers.

**Steps:**

1. Read `config.json` at startup. If the file doesn't exist or `notifications` is empty, skip all notifications silently.
2. For each configured provider (e.g., `telegram`):
   - Check if `enabled` is `true`. If not, skip.
   - Check if the current event is in the provider's `events` array. If not, skip.
   - Check quiet hours: if current time is within `quiet_hours` range and the event is not in the `except` list, skip.
   - Format the message using the template from `EVENTS.md`.
   - Send via the provider's API.

**Telegram provider:**
- API: `POST https://api.telegram.org/bot{bot_token}/sendMessage`
- Body: `{ "chat_id": "{chat_id}", "text": "{message}", "parse_mode": "Markdown" }`
- No dependencies required — use built-in HTTP (curl, urllib, https module).

**When to emit events:**
- After agent execution → `run_completed`, `run_failed`, `run_skipped`, `agent_first_run`
- After alert evaluation → `alert_created`, `alert_escalated`
- After alert resolution → `alert_resolved`
- After pipeline state change → `pipeline_started`, `pipeline_step_completed`, `pipeline_completed`, `pipeline_failed`, `pipeline_stuck`
- After KPI evaluation → `kpi_decline`, `kpi_target_hit`
- After weekly review → `weekly_summary`
- On unrecoverable error → `system_error`
- On streak milestones (5, 10, 25, 50, 100) → `agent_streak`
- On first run detection → `agent_first_run`
- On overdue detection → `agent_overdue`

**Error handling:** Notification failures must never block the runner. Log the failure and continue. Notifications are fire-and-forget.

**Event catalog:** See `EVENTS.md` for the complete list of events, their triggers, severities, and message templates.

**Adding providers:** To add a new notification provider (Slack, Discord, email, webhook), add a config block to `config.json` under `notifications` and implement the send function in your runner. See `CROSS_REFERENCE.md` for all files that need updating.

---

## CLI Interface

The runner should expose the following commands. Exact syntax may vary by implementation.

```
runner run                      # Check schedules, run all due agents
runner run {agent-name}         # Force-run a specific agent (triggered_by: "manual")
runner status                   # Print current STATUS.md to stdout
runner pipeline {name}          # Trigger a named pipeline from step 1
runner alerts                   # List all active (unresolved) alerts
runner alerts resolve {id}      # Mark an alert as resolved (sets resolved_at)
```

### `runner run`

1. Perform Schedule Check.
2. Execute each due agent.
3. Update state after each agent.
4. Process pipelines.
5. Evaluate alerts.
5.5. Send notifications for events that occurred.
6. Regenerate STATUS.md.

### `runner run {agent-name}`

Same as above but skip the schedule check — force-run the named agent with `triggered_by: "manual"`.

### `runner status`

Read and print `STATUS.md`. If it does not exist, generate it first.

### `runner pipeline {name}`

1. Look up the named pipeline in `orchestrator/PIPELINES.md`.
2. Create a new pipeline instance in `state/pipelines.json` starting at step 1.
3. Queue the first agent with `triggered_by: "pipeline"`.
4. Execute immediately (do not wait for the next scheduled run).

### `runner alerts`

Read `state/alerts.json` and print all alerts where `resolved_at` is null.

### `runner alerts resolve {id}`

Find the alert by ID in `state/alerts.json`, set `resolved_at` to the current timestamp.

---

## JSON Schemas

### Run Entry

Stored as elements of the `state/runs.json` array.

```json
{
  "id": "string — format: run_{YYYYMMDD}_{HHMM}_{agent-name}",
  "agent": "string — agent directory name",
  "skill": "string | null — which skill was executed, if identifiable",
  "triggered_by": "schedule | pipeline | manual | alert",
  "started_at": "string — ISO 8601 timestamp",
  "finished_at": "string — ISO 8601 timestamp",
  "status": "success | failed | skipped",
  "outputs": ["string — file paths relative to project root"],
  "triggered_pipelines": ["string — pipeline names triggered by this run"],
  "notes": "string | null — brief summary of what happened"
}
```

### Agent State

Stored as individual files at `state/agents/{agent-name}.json`.

```json
{
  "last_run": "string | null — ISO 8601 timestamp of most recent run",
  "last_status": "success | failed | skipped | null",
  "run_count": "integer — total number of runs",
  "streak": "integer — consecutive successful runs (resets on failure)",
  "kpi_snapshots": [
    {
      "date": "string — YYYY-MM-DD",
      "metrics": {
        "metric_name": "number — agent-specific KPI value"
      }
    }
  ],
  "next_scheduled": "string | null — ISO 8601 timestamp of next scheduled run"
}
```

### Alert

Stored as elements of the `state/alerts.json` array.

```json
{
  "id": "string — format: alert_{sequential-number}",
  "type": "kpi_decline | run_failed | pipeline_stuck | overdue",
  "agent": "string — agent directory name",
  "message": "string — human-readable description",
  "severity": "info | warning | critical",
  "created_at": "string — ISO 8601 timestamp",
  "resolved_at": "string | null — ISO 8601 timestamp, null if active"
}
```

### Pipeline State

Stored as elements of the `state/pipelines.json` array.

```json
{
  "id": "string — format: pipe_{YYYYMMDD}_{HHMM}_{pipeline-name}",
  "pipeline": "string — pipeline name from PIPELINES.md",
  "current_step": "integer — 1-indexed step number currently active",
  "steps": [
    {
      "step": "integer — 1-indexed position",
      "agent": "string — agent directory name",
      "status": "pending | active | completed | failed | paused",
      "started_at": "string | null — ISO 8601 timestamp",
      "finished_at": "string | null — ISO 8601 timestamp"
    }
  ],
  "started_at": "string — ISO 8601 timestamp",
  "status": "active | completed | paused | failed"
}
```

---

## Implementation Notes

- **Idempotency:** Running `runner run` multiple times in quick succession should not double-execute agents. Use `last_run` and `next_scheduled` to prevent this.
- **Concurrency:** Start simple — run agents sequentially. Parallel execution is an optimization for later.
- **Error handling:** If an agent execution fails, log the error in the run entry notes, update state, and continue to the next agent. Never let one agent's failure block the entire run.
- **File locking:** If your implementation runs on a schedule (e.g., via cron), consider file locking on `state/runs.json` to prevent concurrent writes.
- **Logging:** The runner itself should log to stdout/stderr, not to the journal. The journal is for agent-generated content only. The exception is alert journal entries, which are system-generated but agent-relevant.
