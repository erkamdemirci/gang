# Pipelines

Pipelines are multi-step workflows that connect agents in sequence. Each step's completion can automatically trigger the next, turning isolated agent cycles into end-to-end processes. A pipeline answers the question: "After Agent A finishes, what should happen next?"

Pipelines are defined here as templates. Actual runtime state (which step is active, pass/fail history) lives in `state/pipelines.json`.

---

## How Pipelines Work

1. **Trigger detection** — After each agent heartbeat cycle, the runner checks that agent's `RULES.md` for declared pipeline triggers.
2. **Pipeline lookup** — If a trigger matches a pipeline defined in this file, the runner evaluates the next step's condition.
3. **Condition evaluation** — Conditions determine whether the next step should fire. They can check:
   - Whether an output file exists
   - Whether an agent's last run status equals a value
   - Whether a KPI has crossed a threshold
   - Whether manual human approval has been given
4. **Step execution** — If the condition passes, the runner starts the next agent's specified skill.
5. **State logging** — Each step transition (start, complete, fail, skip) is logged to `state/pipelines.json` with a timestamp.

If a condition is not met, the pipeline pauses at that step and waits. It does not skip ahead.

---

## Pipeline Template

Copy this template to define a new pipeline. Replace bracketed values with specifics.

```markdown
## [pipeline-name]

> Description: [what this pipeline achieves end-to-end]

| Step | Agent | Skill | Trigger | Condition |
|------|-------|-------|---------|-----------|
| 1 | [agent-name] | [skill-name] | schedule / manual | — |
| 2 | [agent-name] | [skill-name] | step 1 completes | [condition expression] |
| 3 | [agent-name] | [skill-name] | step 2 completes | [condition expression] |

### Failure Handling
- Any step fails → pause pipeline, create alert in journal, wait for human
- Step skipped → log reason in state/pipelines.json, continue only if next step's condition is independently met

### Timeout
- If a step hasn't completed within [duration] of its trigger → create "pipeline_stuck" alert in journal
```

---

## Condition Types

Conditions are single-line expressions evaluated by the runner. Each condition type follows a fixed syntax.

### `output_exists`

Checks whether a file matching the glob pattern exists.

```
output_exists: outputs/YYYY-MM-DD_agent-name_*.md
```

The date portion can use `TODAY` as a placeholder for the current date:

```
output_exists: outputs/TODAY_content-writer_*.md
```

### `agent_status`

Checks the last run status of a specific agent. Status values: `success`, `failed`, `skipped`, `running`.

```
agent_status: agent-name = success
```

### `kpi_above`

Checks whether an agent's KPI metric exceeds a threshold. The metric name must match what the agent reports in its MEMORY.md or journal entries.

```
kpi_above: agent-name.metric > value
```

Example:

```
kpi_above: content-writer.articles_published > 3
```

### `manual_approval`

Pauses the pipeline and waits for the human (via Orchestrator) to approve continuation. The runner creates a journal entry requesting approval.

```
manual_approval: true
```

---

## Connecting to RULES.md

Agents declare which pipelines they participate in through their `RULES.md` file, under a **Triggers** section. This is how the runner knows to check pipeline conditions after an agent completes a cycle.

Example entry in an agent's `RULES.md`:

```markdown
## Triggers

- On skill `publish-article` success → triggers pipeline `content-to-distribution`, step 2
- On skill `weekly-review` success → triggers pipeline `review-and-report`, step 3
```

The format is:

```
On skill [skill-name] [status] → triggers pipeline [pipeline-name], step [N]
```

The runner reads these declarations to wire agents into the correct pipelines. If an agent does not declare any triggers, it does not participate in any pipeline.

---

## Defined Pipelines

_No pipelines defined yet. Copy the template above to add one._
