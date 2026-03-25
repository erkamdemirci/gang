# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Is

A markdown-only multi-agent orchestration system — no code dependencies, no database. Agents are defined entirely through structured `.md` files, state is tracked in JSON, and automation is driven by a language-agnostic runner. Clone this boilerplate into any project (Python, Next.js, React Native, etc.) and start building agents.

## Architecture

```
Human → Orchestrator → Runner (checks schedule) → Agent (runs skill) → Output
                          ↕                              ↕
                    state/ (JSON)                   journal/ (shared memory)
                          ↕                              ↑
                    STATUS.md (dashboard)           All agents read
```

### Core Components

- **Orchestrator** (`orchestrator/`): Routes tasks, defines pipelines, sets priorities
  - `IDENTITY.md` — who the orchestrator is
  - `PRIORITIES.md` — current priority stack
  - `PIPELINES.md` — multi-agent workflow chains
- **Agents** (`agents/`): Each agent has a single mission with measurable KPIs. Runs on a scheduled heartbeat cycle: read context → assess → execute skill → log.
- **Runner** (`RUNNER_SPEC.md`): The automation layer. Checks schedules, triggers agents, updates state, processes pipelines, evaluates alerts, generates dashboards. Language-agnostic — implement in your project's stack. Example implementations in `examples/runners/`.
- **State** (`state/`): JSON files tracking runs, agent snapshots, pipeline progress, and alerts
- **Knowledge** (`knowledge/`): Static reference files (brand voice, strategy, audience). Agents read but **never write** here.
- **Journal** (`journal/`): Living shared memory. All agents write here. Entry format: `YYYY-MM-DD_HHMM.md`.
- **Outputs** (`outputs/`): Dated agent outputs. Format: `YYYY-MM-DD_agent-name_description.md`.
- **STATUS.md**: Auto-generated dashboard showing agent health, pipelines, alerts, KPI trends. **Never edit manually.**

## Mandatory Update Protocol

**CRITICAL: When modifying ANY file in this system, you MUST automatically check `CROSS_REFERENCE.md` and update ALL related files.** The user should never need to remind you — this is your responsibility.

### Automatic Cross-Reference Enforcement

Before completing any task that modifies the system, you MUST:

1. Read `CROSS_REFERENCE.md` to identify all files affected by your change
2. Update every affected file — not just the one the user asked about
3. If adding a new feature that produces observable outcomes, add events to `EVENTS.md`
4. If modifying runner behavior, update ALL 3 example runners (bash, python, node)
5. If adding/removing/modifying agents, update `AGENT_REGISTRY.md`
6. Verify with `AGENT_CREATION_CHECKLIST.md` when creating new agents

### Examples

- User says "add a new agent" → you MUST also update AGENT_REGISTRY.md, PIPELINES.md (if applicable), and verify with AGENT_CREATION_CHECKLIST.md
- User says "add a new event" → you MUST also update EVENTS.md, config.json, RUNNER_SPEC.md, and all 3 runner examples
- User says "change the schedule" → you MUST also update HEARTBEAT.md (both human + cron) and AGENT_REGISTRY.md
- User says "retire an agent" → you MUST also update AGENT_REGISTRY.md, PIPELINES.md, other agents' RULES.md, and resolve related alerts

**Never ask the user "should I also update X?" — just do it.**

---

## State System

Two layers working together:

| Layer | Format | Purpose | Location |
|-------|--------|---------|----------|
| Machine state | JSON | Run logs, agent snapshots, pipeline progress, alerts | `state/` |
| Human state | Markdown | Dashboard, journal alerts, weekly summaries | `STATUS.md`, `journal/` |

Key state files:
- `state/runs.json` — append-only run log (every agent execution)
- `state/agents/{name}.json` — per-agent snapshot (last run, streak, KPI history)
- `state/pipelines.json` — active pipeline instances and step progress
- `state/alerts.json` — active and resolved alerts

## Pipeline System

Agents chain together via pipelines — one agent's completion triggers the next.

**Two-layer definition:**
1. **Local triggers** in each agent's `RULES.md` → what to signal on completion/failure
2. **Centralized pipelines** in `orchestrator/PIPELINES.md` → full workflow with steps, conditions, timeouts

**Condition types:** `output_exists`, `agent_status`, `kpi_above`, `manual_approval`

See `examples/pipelines/content-pipeline.md` for a complete 4-agent chain example.

## Alert System

The runner evaluates alerts after every execution:

| Alert Type | Trigger | Default Severity |
|------------|---------|-----------------|
| `run_failed` | Agent cycle fails | warning |
| `overdue` | Agent missed >1 scheduled cycle | warning |
| `kpi_decline` | 2+ consecutive declining KPI snapshots | warning |
| `pipeline_stuck` | Pipeline step not completed within 48h | critical |

Alerts escalate from warning → critical after 7 days unresolved. Warning/critical alerts also generate journal entries.

## Notification System

Optional notifications via Telegram (or other providers). Configure in `config.json`.

- **Fully optional** — if `config.json` is missing or provider is disabled, everything works silently
- **Event-driven** — notifications fire on specific events (run completion, alerts, pipeline progress, KPI changes)
- **Quiet hours** — suppress non-critical notifications during configured hours
- **Extensible** — add new providers by implementing a send function in your runner
- **Fire-and-forget** — notification failures never block the runner

See `EVENTS.md` for the complete event catalog with message templates.
See `config.json` for configuration options.

## Runner

The runner is defined by `RUNNER_SPEC.md`, not tied to any language. It handles:
1. Schedule checking (cron in HEARTBEAT.md)
2. Agent execution (Claude Code CLI)
3. State updates (JSON files)
4. Pipeline processing (triggers → conditions → next agent)
5. Alert evaluation (failures, overdue, KPI decline, stuck pipelines)
6. Dashboard generation (STATUS.md)

Example implementations: `examples/runners/runner-bash.sh`, `examples/runners/runner-python.py`, `examples/runners/runner-node.js`

## Creating a New Agent

1. Copy `agents/standard-agent/` to `agents/[new-name]/` (lowercase, hyphen-separated)
2. Fill in all files following the Four Pillars
3. Configure orchestration: cron schedule, triggers, pipeline participation
4. Register in `AGENT_REGISTRY.md`
5. Verify with `AGENT_CREATION_CHECKLIST.md`
6. Reference `examples/podcast-agent/` as a completed example

### Four Pillars (every agent must have all four)
1. **Measurable goals** — KPIs with baselines and targets in `AGENT.md`
2. **Focused skills** — each skill maps to a goal; delete any that don't (`skills/*.md`)
3. **Heartbeat** — scheduled cycle with read→assess→execute→log steps + cron schedule (`HEARTBEAT.md`)
4. **Journal integration** — reads from and writes to `journal/`

### Required Agent Files

| File | Purpose |
|------|---------|
| `AGENT.md` | Mission, KPIs, skill registry, pipeline participation, input/output contracts, hard boundaries |
| `skills/*.md` | One file per skill, using `_SKILL_TEMPLATE.md` format |
| `HEARTBEAT.md` | Cron schedule, cycle steps, decision tree, escalation rules |
| `MEMORY.md` | Agent-local learnings — starts empty, earned from real data |
| `RULES.md` | CAN/CANNOT do lists, handoff rules, triggers (on completion/failure/KPI decline) |

## Key Rules

- **Agent folders must be self-contained and portable** — all agent-specific data, config, and outputs live inside the agent's folder, never at project root. You should be able to copy an agent folder to another workspace.
- Agents read from `knowledge/` and `journal/`, write to `journal/` only
- Knowledge files are static — agents propose changes but never edit directly
- MEMORY.md starts empty; pre-filling with assumptions is an anti-pattern
- Every skill must serve a goal; every goal must have a skill
- Max 4 goals per agent — if you need more, split into two agents
- Weekly review is mandatory — without it the agent never learns
- STATUS.md is auto-generated — never edit manually
- State JSON files are managed by the runner — manual edits may break tracking
- Trigger pipeline names in RULES.md must match names in PIPELINES.md exactly
- Every new feature must emit appropriate events (see EVENTS.md)
- Check CROSS_REFERENCE.md before modifying any system file
- Notification failures must never block the runner
- config.json is optional — the system works without it

## Cross-Reference Rules

When modifying the system, multiple files often need updating in parallel. **Always check `CROSS_REFERENCE.md` before making changes.** Key rules:

- **New agent** → update AGENT_REGISTRY.md + PIPELINES.md (if in a pipeline)
- **New event** → update EVENTS.md + config.json + RUNNER_SPEC.md + all 3 example runners
- **New pipeline** → update PIPELINES.md + each agent's RULES.md and AGENT.md
- **Runner spec change** → update all 3 example runners + CLAUDE.md + README
- **New notification provider** → update config.json + EVENTS.md + RUNNER_SPEC.md + runners + README

The event system must evolve alongside the features. Every new capability that produces observable outcomes should emit events. See `CROSS_REFERENCE.md` for the complete update matrix.

## Reference Files

- `RUNNER_SPEC.md` — runner specification (what to implement in your language)
- `CONVENTIONS.md` — naming rules, file structure, state conventions
- `NEW_AGENT_BOOTSTRAP.md` — step-by-step agent creation guide
- `AGENT_CREATION_CHECKLIST.md` — post-creation verification checklist
- `AGENT_REGISTRY.md` — master list of all agents and their status
- `templates/` — reusable output formats (journal entry, weekly review, task intake)
- `examples/` — completed agent (podcast-agent), example pipeline, runner implementations
- `EVENTS.md` — complete event catalog with triggers, severities, and message templates
- `CROSS_REFERENCE.md` — what to update when you change something
- `config.json` — system configuration (notifications, timeouts, thresholds)
