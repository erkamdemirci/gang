# Cross-Reference Guide

When you change something in this system, other files must be updated in parallel. This guide prevents things from falling out of sync.

**This is the single source of truth for system integrity.** Claude Code reads this automatically via `CLAUDE.md` and enforces it — the user should never need to manually check this file.

---

## When You Create a New Agent

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `agents/{name}/AGENT.md` | Define mission, KPIs, skills, pipelines |
| 2 | `agents/{name}/skills/*.md` | Create one skill file per goal |
| 3 | `agents/{name}/HEARTBEAT.md` | Set schedule with cron expression + human description |
| 4 | `agents/{name}/RULES.md` | Define boundaries, handoffs, and triggers (On Completion, On Failure, On KPI Decline) |
| 5 | `agents/{name}/MEMORY.md` | Create empty (no pre-filling) |
| 6 | `AGENT_REGISTRY.md` | Add a row with goals, skills, heartbeat, status |
| 7 | `orchestrator/PIPELINES.md` | Add agent to relevant pipeline steps (if participating) |
| 8 | `config.json` | No changes needed — events fire automatically for all agents |

**Verify with:** `AGENT_CREATION_CHECKLIST.md`
**Reference:** `NEW_AGENT_BOOTSTRAP.md` for the full step-by-step guide

---

## When You Create a New Pipeline

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `orchestrator/PIPELINES.md` | Add pipeline definition with steps, conditions, failure handling, timeout |
| 2 | Each participating agent's `RULES.md` | Add pipeline signal to Triggers → On Completion |
| 3 | Each participating agent's `AGENT.md` | Add pipeline to Pipelines section |
| 4 | `AGENT_REGISTRY.md` | Update participating agents' goals/skills if the pipeline requires new capabilities |
| 5 | `EVENTS.md` | No change needed — pipeline events are generic |
| 6 | `config.json` | No change needed — pipeline events are already in the default list |

**Verify:**
- No circular dependencies (A → B → A)
- Each step's condition references an actual output the previous agent produces
- Each agent's output format matches what the condition expects (file naming, path)

---

## When You Add a New Event

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `EVENTS.md` | Add event with: name, trigger condition, severity, default notification, message template |
| 2 | `config.json` | Add event name to the default `events` array in notification provider(s) |
| 3 | `RUNNER_SPEC.md` | Document when/where the event fires in the relevant capability section |
| 4 | `examples/runners/runner-bash.sh` | Add `emit_event` call at the appropriate point |
| 5 | `examples/runners/runner-python.py` | Add `emit_event` call at the appropriate point |
| 6 | `examples/runners/runner-node.js` | Add `emitEvent` call at the appropriate point |

**Convention:** Event names use `snake_case` with format `{category}_{action}` (e.g., `run_completed`, `alert_created`).
**Categories:** `run`, `alert`, `pipeline`, `kpi`, `agent`, `system`

---

## When You Add a New Notification Provider

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `config.json` | Add provider config block under `notifications` (mimic Telegram structure: enabled, credentials, events, quiet_hours) |
| 2 | `EVENTS.md` | Update "How Events Work" section to reference the new provider |
| 3 | `RUNNER_SPEC.md` | Add provider details to the Notifications capability section (API endpoint, auth, payload format) |
| 4 | `examples/runners/runner-bash.sh` | Add `send_{provider}()` function and call it from `emit_event` |
| 5 | `examples/runners/runner-python.py` | Add `send_{provider}()` function and call it from `emit_event` |
| 6 | `examples/runners/runner-node.js` | Add `send{Provider}()` function and call it from `emitEvent` |
| 7 | `README.md` | Update Notifications section with provider setup instructions |
| 8 | `README_TR.md` | Update Bildirimler section with provider setup instructions (in Turkish) |

---

## When You Modify an Agent's KPIs

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `agents/{name}/AGENT.md` | Update Goals & KPIs table (baselines, targets) |
| 2 | `agents/{name}/HEARTBEAT.md` | Update weekly review scoring section to match new metrics |
| 3 | `agents/{name}/MEMORY.md` | Clear outdated KPI-related learnings (if any) |
| 4 | `AGENT_REGISTRY.md` | Update the goals column |

**Note:** KPI events (`kpi_decline`, `kpi_target_hit`) automatically adapt to whatever metrics appear in `state/agents/{name}.json` snapshots. No runner changes needed.

---

## When You Modify an Agent's Skills

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `agents/{name}/skills/{skill}.md` | Create/modify the skill file |
| 2 | `agents/{name}/AGENT.md` | Update Skills table (add/remove row, verify skill↔goal mapping) |
| 3 | `agents/{name}/HEARTBEAT.md` | Update decision tree in "Execute Skill" section |
| 4 | `AGENT_REGISTRY.md` | Update skills column |

**Rule:** Every skill must serve a goal. Every goal must have a skill. If they don't match, fix it.

---

## When You Change the Schedule

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `agents/{name}/HEARTBEAT.md` | Update BOTH human-readable description AND cron expression |
| 2 | `AGENT_REGISTRY.md` | Update heartbeat column |

**Note:** The runner reads the schedule from HEARTBEAT.md on each invocation, so no runner code changes are needed.

---

## When You Modify the Runner Spec

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `RUNNER_SPEC.md` | Make the spec change |
| 2 | `examples/runners/runner-bash.sh` | Update implementation to match |
| 3 | `examples/runners/runner-python.py` | Update implementation to match |
| 4 | `examples/runners/runner-node.js` | Update implementation to match |
| 5 | `CLAUDE.md` | Update if the change affects architecture, key rules, or runner description |
| 6 | `README.md` | Update if the change affects user-facing commands or behavior |
| 7 | `README_TR.md` | Update Turkish version to match README.md changes |

---

## When You Modify config.json System Settings

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `config.json` | Change the setting value |
| 2 | `RUNNER_SPEC.md` | Update if the setting affects documented behavior (e.g., timeout, threshold) |
| 3 | `CONVENTIONS.md` | Update if the setting changes naming or structural conventions |
| 4 | Example runners | Update if the setting requires code changes (e.g., new config key) |

**System settings:** `timezone`, `max_parallel_agents`, `agent_timeout_seconds`, `pipeline_stuck_threshold_hours`, `alert_escalation_days`, `kpi_decline_threshold`, `run_log_max_entries`

---

## When You Modify Knowledge Files

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `knowledge/{file}.md` | Make the content change |
| 2 | No cross-updates needed | Agents read knowledge dynamically each cycle |

**But if adding a NEW knowledge file:**

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `knowledge/{new-file}.md` | Create the file |
| 2 | Relevant agents' `HEARTBEAT.md` | Add to "Read Context" step if the agent should read it |
| 3 | Relevant agents' `RULES.md` | Add to "Reading shared files" section |
| 4 | `CONVENTIONS.md` | Update Knowledge vs. Journal section if introducing a new category |

---

## When You Modify Templates

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `templates/{file}.md` | Modify the template |
| 2 | `CONVENTIONS.md` | Update if the template format changes (e.g., journal entry structure) |
| 3 | `RUNNER_SPEC.md` | Update if the runner generates content based on this template (e.g., alert journal entries) |

**If adding a NEW template:**

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `templates/{new-file}.md` | Create the template |
| 2 | `CONVENTIONS.md` | Document the template's format and naming rules |
| 3 | Relevant agents or runner | Reference the new template where it should be used |

---

## When You Modify the Orchestrator

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `orchestrator/IDENTITY.md` | Update role, responsibilities, or escalation rules |
| 2 | `orchestrator/PRIORITIES.md` | Update priority stack and focus areas |
| 3 | `CLAUDE.md` | Update if the orchestrator's role description changes |
| 4 | Agents' `RULES.md` | Update handoff rules if orchestrator responsibilities shift |

---

## When You Retire an Agent

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `AGENT_REGISTRY.md` | Change status to "Retired" |
| 2 | `orchestrator/PIPELINES.md` | Remove from all pipelines (or replace with successor agent) |
| 3 | Other agents' `RULES.md` | Remove any triggers that reference this agent |
| 4 | `state/alerts.json` | Resolve any active alerts for this agent |
| 5 | `state/agents/{name}.json` | Can be archived or deleted after pipelines are updated |

**Warning:** Do NOT delete the agent folder until:
- All pipelines referencing it have been updated
- All other agents' triggers referencing it have been removed
- All active alerts have been resolved

---

## When You Modify This File (CROSS_REFERENCE.md)

| Step | File to Update | What to Do |
|------|---------------|------------|
| 1 | `CROSS_REFERENCE.md` | Add/modify the scenario |
| 2 | `CLAUDE.md` | Update Mandatory Update Protocol examples if the new scenario should be highlighted |
| 3 | Quick Lookup table (below) | Add a row for the new scenario |

---

## Quick Lookup: "I changed X, what else needs updating?"

| You Changed... | Also Update |
|---------------|------------|
| Agent mission/KPIs | AGENT.md, HEARTBEAT.md (review section), AGENT_REGISTRY.md |
| Agent skills | AGENT.md (skills table), HEARTBEAT.md (decision tree), AGENT_REGISTRY.md |
| Agent schedule | HEARTBEAT.md (both human + cron), AGENT_REGISTRY.md |
| Agent triggers | RULES.md, PIPELINES.md (if pipeline names changed) |
| Agent retirement | AGENT_REGISTRY.md, PIPELINES.md, other agents' RULES.md, state/alerts.json |
| Pipeline definition | PIPELINES.md, participating agents' RULES.md + AGENT.md, AGENT_REGISTRY.md |
| Runner capabilities | RUNNER_SPEC.md, all 3 example runners, CLAUDE.md, README, README_TR.md |
| Event definitions | EVENTS.md, config.json, RUNNER_SPEC.md, all 3 example runners |
| Notification provider | config.json, EVENTS.md, RUNNER_SPEC.md, all 3 example runners, README, README_TR.md |
| Config system settings | config.json, RUNNER_SPEC.md, CONVENTIONS.md (if applicable), example runners |
| State JSON schema | RUNNER_SPEC.md, all 3 example runners, CONVENTIONS.md |
| Knowledge files (existing) | No cross-updates needed (agents read dynamically) |
| Knowledge files (new) | Agents' HEARTBEAT.md + RULES.md (reading sections), CONVENTIONS.md |
| Templates (existing) | CONVENTIONS.md, RUNNER_SPEC.md (if runner uses it) |
| Templates (new) | CONVENTIONS.md, relevant agents or runner |
| Orchestrator role/priorities | IDENTITY.md / PRIORITIES.md, CLAUDE.md, agents' RULES.md (handoff rules) |
| Journal format | templates/JOURNAL_ENTRY.md, CONVENTIONS.md |
| Folder structure | CONVENTIONS.md, README, README_TR.md, CLAUDE.md |
| .gitignore | No cross-updates needed |
| CROSS_REFERENCE.md itself | CLAUDE.md (if enforcement examples change), Quick Lookup table |
| CLAUDE.md | No cross-updates needed (it's the root instruction file) |
| README.md | README_TR.md (keep in sync) |
