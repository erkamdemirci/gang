# Content Pipeline — Example

> This is an example pipeline showing how agents chain together in a production workflow.
> Copy and adapt this for your own pipelines in `orchestrator/PIPELINES.md`.

## content-pipeline

> Description: End-to-end content production — from research to publication. Each step's output feeds the next agent automatically.

| Step | Agent | Skill | Trigger | Condition |
|------|-------|-------|---------|-----------|
| 1 | research-agent | RESEARCH | schedule (Monday 09:00 UTC) | — |
| 2 | content-agent | DRAFT | step 1 completes | `output_exists: outputs/*_research-agent_*.md` |
| 3 | review-agent | REVIEW | step 2 completes | `output_exists: outputs/*_content-agent_draft*.md` |
| 4 | publish-agent | PUBLISH | step 3 completes | `agent_status: review-agent = success` |

### Failure Handling
- Any step fails → pipeline pauses, `run_failed` alert created, waits for human intervention
- Step skipped → reason logged to `state/pipelines.json`, next step evaluated independently
- If review-agent rejects the draft → pipeline pauses at step 3, `manual_approval` required to continue or restart from step 2

### Timeout
- If any step hasn't completed within 48h of its trigger → `pipeline_stuck` alert created
- Stuck pipelines remain in `paused` state until manually resumed via `runner pipeline content-pipeline`

### How Each Agent Connects

**research-agent** (Step 1):
- RULES.md triggers: `Signal pipeline: content-pipeline`
- Outputs: `outputs/YYYY-MM-DD_research-agent_topics.md`
- This output is the condition for step 2

**content-agent** (Step 2):
- AGENT.md pipelines: `content-pipeline (step 2 — receives research, produces draft)`
- Reads research output from step 1
- Outputs: `outputs/YYYY-MM-DD_content-agent_draft.md`

**review-agent** (Step 3):
- Reviews draft for quality, brand voice, audience fit
- Can approve (pipeline continues) or reject (pipeline pauses)
- Outputs: `outputs/YYYY-MM-DD_review-agent_review.md`

**publish-agent** (Step 4):
- Only runs if review-agent's last status was `success`
- Formats and prepares content for publication
- Outputs: `outputs/YYYY-MM-DD_publish-agent_published.md`

### State Tracking

Each step is logged in `state/pipelines.json`:
```json
{
  "id": "pipeline_001",
  "pipeline": "content-pipeline",
  "current_step": 2,
  "steps": [
    {"step": 1, "agent": "research-agent", "status": "completed", "started_at": "2025-03-25T09:00:00Z", "finished_at": "2025-03-25T09:15:00Z"},
    {"step": 2, "agent": "content-agent", "status": "active", "started_at": "2025-03-25T09:16:00Z", "finished_at": null}
  ],
  "started_at": "2025-03-25T09:00:00Z",
  "status": "active"
}
```

### Customization Tips

- **Shorter pipeline**: Remove the review step for internal/low-stakes content
- **Add human gate**: Change step 4 condition to `manual_approval: true` for high-stakes content
- **Parallel steps**: If two agents can work independently, give them the same step number
- **Different schedule**: Change step 1 trigger to match your content cadence
