# Event Catalog

This document defines every event in the orchestration system. Events are the heartbeat of system observability — they're emitted by the runner and can trigger notifications, journal entries, or external integrations.

## How Events Work

1. The runner emits events during execution (run completion, alerts, pipeline progress, etc.)
2. The runner checks `config.json` for notification settings
3. If a notification provider (e.g., Telegram) is enabled and the event is in its `events` list, a notification is sent
4. Some events also write to `journal/` or `state/alerts.json` regardless of notification settings

## Event Reference

### Agent Lifecycle Events

| Event | Fires When | Severity | Default Notification |
|-------|-----------|----------|---------------------|
| `agent_first_run` | An agent runs for the first time (no prior state) | info | ✅ |
| `run_completed` | An agent cycle completes successfully | info | ✅ |
| `run_failed` | An agent cycle fails or times out | warning | ✅ |
| `run_skipped` | An agent assessed state and skipped (valid outcome) | info | ❌ |
| `agent_overdue` | An agent missed more than 1 scheduled cycle | warning | ✅ |
| `agent_streak` | An agent hits a streak milestone (5, 10, 25, 50, 100) | info | ✅ |

#### Message Templates

**run_completed:**
```
✅ {agent-name} completed successfully
Skill: {skill}
Duration: {duration}
Outputs: {output-count} file(s)
Streak: {streak}
```

**run_failed:**
```
❌ {agent-name} FAILED
Trigger: {triggered_by}
Error: {notes}
Previous streak: {streak} (now reset)
```

**agent_first_run:**
```
🎉 {agent-name} ran for the first time!
Status: {status}
Next scheduled: {next_scheduled}
```

**agent_overdue:**
```
⏰ {agent-name} is OVERDUE
Last run: {last_run}
Expected by: {next_scheduled}
Missed cycles: {missed_count}
```

---

### Alert Events

| Event | Fires When | Severity | Default Notification |
|-------|-----------|----------|---------------------|
| `alert_created` | A new alert is created (any type) | warning | ✅ |
| `alert_escalated` | An alert escalates from warning → critical | critical | ✅ |
| `alert_resolved` | An alert is manually resolved | info | ✅ |

#### Message Templates

**alert_created:**
```
⚠️ New Alert: {type}
Agent: {agent-name}
Severity: {severity}
Message: {message}
```

**alert_escalated:**
```
🔴 CRITICAL: Alert Escalated
Agent: {agent-name}
Type: {type}
Was: warning → Now: critical
Unresolved for: {days} days
Message: {message}
```

**alert_resolved:**
```
✅ Alert Resolved: {alert_id}
Agent: {agent-name}
Type: {type}
Duration: {duration}
```

---

### Pipeline Events

| Event | Fires When | Severity | Default Notification |
|-------|-----------|----------|---------------------|
| `pipeline_started` | A pipeline is triggered (from schedule or manual) | info | ✅ |
| `pipeline_step_completed` | A pipeline step completes and the next is queued | info | ❌ |
| `pipeline_completed` | All steps in a pipeline finish successfully | info | ✅ |
| `pipeline_failed` | A pipeline step fails, pausing the pipeline | warning | ✅ |
| `pipeline_stuck` | A pipeline step hasn't completed within threshold | critical | ✅ |

#### Message Templates

**pipeline_started:**
```
🚀 Pipeline started: {pipeline-name}
Steps: {step_count}
First agent: {first_agent}
Trigger: {triggered_by}
```

**pipeline_completed:**
```
🎯 Pipeline completed: {pipeline-name}
Duration: {total_duration}
Steps completed: {step_count}/{step_count}
```

**pipeline_failed:**
```
❌ Pipeline FAILED: {pipeline-name}
Failed at step {step}/{total}: {agent-name}
Status: paused — waiting for human intervention
```

**pipeline_stuck:**
```
🚨 Pipeline STUCK: {pipeline-name}
Step {step}/{total}: {agent-name}
Stuck for: {hours}h (threshold: {threshold}h)
Action required!
```

---

### KPI Events

| Event | Fires When | Severity | Default Notification |
|-------|-----------|----------|---------------------|
| `kpi_decline` | Agent KPIs decline for 2+ consecutive snapshots | warning | ✅ |
| `kpi_target_hit` | An agent's KPI meets or exceeds its target | info | ✅ |

#### Message Templates

**kpi_decline:**
```
📉 KPI Declining: {agent-name}
Metric: {metric_name}
Trend: {value_1} → {value_2} → {value_3}
Target: {target}
Consecutive declines: {count}
```

**kpi_target_hit:**
```
🎯 KPI Target Hit: {agent-name}
Metric: {metric_name}
Value: {current_value}
Target: {target}
```

---

### System Events

| Event | Fires When | Severity | Default Notification |
|-------|-----------|----------|---------------------|
| `weekly_summary` | Generated during weekly review cycle | info | ✅ |
| `system_error` | Runner encounters an unrecoverable error | critical | ✅ |

#### Message Templates

**weekly_summary:**
```
📊 Weekly System Summary
Agents active: {active_count}
Runs this week: {run_count} ({success_count} ✅ {failed_count} ❌)
Pipelines completed: {pipeline_count}
Active alerts: {alert_count}
Top performer: {top_agent} (streak: {streak})
```

**system_error:**
```
🔴 SYSTEM ERROR
Component: {component}
Error: {error_message}
Action: Manual intervention required
```

---

## Adding Custom Events

When extending the system with new features, follow these steps:

1. **Define the event** — Add it to this catalog with: name, trigger condition, severity, message template
2. **Add to config.json** — Add the event name to the default `events` array
3. **Emit in runner** — Call the notification function at the appropriate point in the runner code
4. **Update RUNNER_SPEC.md** — Document when the event fires in the relevant capability section
5. **Update runner examples** — Add emission logic to all example runners (bash, python, node)

### Event Naming Convention

- Use `snake_case`
- Format: `{category}_{action}` (e.g., `run_completed`, `alert_created`, `pipeline_stuck`)
- Categories: `run`, `alert`, `pipeline`, `kpi`, `agent`, `system`

## Quiet Hours

Notifications can be suppressed during configured quiet hours (e.g., 22:00–08:00). Critical events listed in the `except` array will always send regardless of quiet hours. Configure in `config.json` under `notifications.telegram.quiet_hours`.
