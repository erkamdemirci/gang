#!/usr/bin/env python3
"""
runner-python.py — Example Python runner for markdown-only agent orchestration.

This script automates agent scheduling, execution, state tracking, pipeline
processing, alert evaluation, and dashboard generation as specified in
RUNNER_SPEC.md. It is an example implementation using only the Python standard
library.

Usage:
    python runner-python.py run                     # Check schedules, run due agents
    python runner-python.py run --agent {name}      # Force-run a specific agent
    python runner-python.py status                  # Print STATUS.md
    python runner-python.py pipeline {name}         # Trigger a pipeline from step 1
    python runner-python.py alerts                  # List active alerts
    python runner-python.py alerts --resolve {id}   # Resolve an alert

Requirements:
    - Python 3.8+
    - claude CLI available on PATH (for agent execution)
    - No pip dependencies — standard library only
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field, asdict
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Optional

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

ROOT_DIR = Path(__file__).resolve().parent.parent.parent  # ../../ from examples/runners/
AGENTS_DIR = ROOT_DIR / "agents"
STATE_DIR = ROOT_DIR / "state"
AGENT_STATE_DIR = STATE_DIR / "agents"
JOURNAL_DIR = ROOT_DIR / "journal"
OUTPUTS_DIR = ROOT_DIR / "outputs"
ORCHESTRATOR_DIR = ROOT_DIR / "orchestrator"
STATUS_FILE = ROOT_DIR / "STATUS.md"

RUNS_FILE = STATE_DIR / "runs.json"
ALERTS_FILE = STATE_DIR / "alerts.json"
PIPELINES_FILE = STATE_DIR / "pipelines.json"

TEMPLATE_AGENT = "standard-agent"
AGENT_TIMEOUT_SECONDS = 300  # 5 minutes

# Day-of-week mapping for cron parsing
DOW_MAP = {"sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6}


# ---------------------------------------------------------------------------
# 7. Notifications — Optional Telegram notifications (fire-and-forget)
# ---------------------------------------------------------------------------

CONFIG_FILE = ROOT_DIR / "config.json"


def load_config() -> dict:
    """Load config.json. Returns empty dict if missing or invalid."""
    if not CONFIG_FILE.exists():
        return {}
    try:
        return json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return {}


def send_telegram(bot_token: str, chat_id: str, message: str) -> None:
    """Send a message via Telegram Bot API using urllib (no dependencies)."""
    import urllib.request
    import urllib.error

    url = f"https://api.telegram.org/bot{bot_token}/sendMessage"
    payload = json.dumps({
        "chat_id": chat_id,
        "text": message,
        "parse_mode": "Markdown",
    }).encode("utf-8")

    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=10)
    except (urllib.error.URLError, OSError):
        pass  # fire-and-forget


def emit_event(event_name: str, message: str) -> None:
    """
    Emit a notification event. Checks config, quiet hours, and event filters.
    Never blocks the runner — all errors are caught and logged.
    """
    try:
        config = load_config()
        tg = config.get("notifications", {}).get("telegram", {})

        if not tg.get("enabled", False):
            return

        events = tg.get("events", [])
        if event_name not in events:
            return

        # Check quiet hours
        quiet = tg.get("quiet_hours", {})
        quiet_start = quiet.get("start")
        quiet_end = quiet.get("end")

        if quiet_start is not None and quiet_end is not None:
            current_hour = now_utc().hour
            in_quiet = False
            if quiet_start <= quiet_end:
                in_quiet = quiet_start <= current_hour < quiet_end
            else:
                in_quiet = current_hour >= quiet_start or current_hour < quiet_end

            if in_quiet:
                except_events = quiet.get("except", [])
                if event_name not in except_events:
                    return

        bot_token = tg.get("bot_token", "")
        chat_id = tg.get("chat_id", "")

        if bot_token and chat_id:
            send_telegram(bot_token, chat_id, message)
            print(f"[info] Notification sent for event '{event_name}'.", file=sys.stderr)

    except Exception as e:
        print(f"[warn] Notification failed for '{event_name}': {e}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Helpers — file I/O
# ---------------------------------------------------------------------------

def ensure_dirs() -> None:
    """Create state directories if they do not exist."""
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    AGENT_STATE_DIR.mkdir(parents=True, exist_ok=True)
    JOURNAL_DIR.mkdir(parents=True, exist_ok=True)
    OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)


def read_json(path: Path) -> Any:
    """Read a JSON file, returning an empty list if missing or empty."""
    if not path.exists():
        return []
    text = path.read_text(encoding="utf-8").strip()
    if not text:
        return []
    return json.loads(text)


def write_json(path: Path, data: Any) -> None:
    """Write data as pretty-printed JSON."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def read_text(path: Path) -> str:
    """Read a text file, returning empty string if missing."""
    if not path.exists():
        return ""
    return path.read_text(encoding="utf-8")


def now_utc() -> datetime:
    """Current time in UTC."""
    return datetime.now(timezone.utc)


def iso_now() -> str:
    """Current time as ISO 8601 string."""
    return now_utc().isoformat(timespec="seconds")


def parse_iso(ts: Optional[str]) -> Optional[datetime]:
    """Parse an ISO 8601 timestamp string, returning None on failure."""
    if not ts:
        return None
    try:
        # Handle both Z suffix and +00:00
        ts = ts.replace("Z", "+00:00")
        return datetime.fromisoformat(ts)
    except (ValueError, TypeError):
        return None


def format_dt_short(dt: Optional[datetime]) -> str:
    """Format a datetime as 'YYYY-MM-DD HH:MM' or 'never'."""
    if dt is None:
        return "never"
    return dt.strftime("%Y-%m-%d %H:%M")


# ---------------------------------------------------------------------------
# Helpers — cron parsing (simplified)
# ---------------------------------------------------------------------------

def parse_schedule(heartbeat_text: str) -> Optional[dict]:
    """
    Extract schedule info from HEARTBEAT.md content.

    Returns a dict with keys used for matching:
        {"type": "cron", "minute": int|None, "hour": int|None,
         "dom": int|None, "month": int|None, "dow": int|None,
         "interval_hours": int}
    or
        {"type": "human", "interval_hours": int, "dow": int|None, "hour": int|None}
    or None if unparseable.
    """
    # Look for ## Schedule section
    schedule_section = ""
    in_section = False
    for line in heartbeat_text.splitlines():
        if re.match(r"^##\s+Schedule", line, re.IGNORECASE):
            in_section = True
            continue
        if in_section and re.match(r"^##\s+", line):
            break
        if in_section:
            schedule_section += line + "\n"

    if not schedule_section.strip():
        # Fallback: scan entire text for cron line
        schedule_section = heartbeat_text

    # Try cron expression: cron: M H DOM MON DOW
    cron_match = re.search(r"cron:\s*(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)", schedule_section)
    if cron_match:
        fields = cron_match.groups()
        return _parse_cron_fields(*fields)

    # Try human-readable patterns
    lower = schedule_section.lower()

    # "every N hours"
    m = re.search(r"every\s+(\d+)\s+hours?", lower)
    if m:
        return {"type": "human", "interval_hours": int(m.group(1)), "dow": None, "hour": None}

    # "daily" with optional time
    if "daily" in lower:
        hour = _extract_hour(lower)
        return {"type": "human", "interval_hours": 24, "dow": None, "hour": hour}

    # "weekly" with optional day
    if "weekly" in lower:
        dow = _extract_dow(lower)
        hour = _extract_hour(lower)
        return {"type": "human", "interval_hours": 168, "dow": dow, "hour": hour}

    return None


def _parse_cron_fields(minute: str, hour: str, dom: str, month: str, dow: str) -> dict:
    """Parse 5-field cron into a schedule dict."""
    def _int_or_none(s: str) -> Optional[int]:
        return int(s) if s != "*" else None

    dow_val = _int_or_none(dow)
    # Handle named days: mon, tue, etc.
    if dow_val is None and dow.lower() in DOW_MAP:
        dow_val = DOW_MAP[dow.lower()]

    hour_val = _int_or_none(hour)
    interval = 24  # default assumption
    if dow_val is not None:
        interval = 168  # weekly

    return {
        "type": "cron",
        "minute": _int_or_none(minute),
        "hour": hour_val,
        "dom": _int_or_none(dom),
        "month": _int_or_none(month),
        "dow": dow_val,
        "interval_hours": interval,
    }


def _extract_hour(text: str) -> Optional[int]:
    """Try to extract an hour from human-readable text."""
    m = re.search(r"(\d{1,2})\s*:\s*\d{2}", text)
    if m:
        return int(m.group(1))
    if "morning" in text:
        return 9
    if "afternoon" in text:
        return 14
    if "evening" in text:
        return 18
    return 9  # sensible default


def _extract_dow(text: str) -> Optional[int]:
    """Try to extract a day-of-week from human-readable text."""
    for name, num in DOW_MAP.items():
        if name in text:
            return num
    return 1  # default Monday


def is_due(schedule: dict, last_run: Optional[datetime], current: datetime) -> bool:
    """
    Determine whether an agent is due to run based on its schedule and last run.

    Uses a simplified approach: checks whether enough time has elapsed since
    last_run (based on interval_hours) AND whether the current day/hour match
    the schedule constraints.
    """
    if last_run is None:
        return True

    interval = timedelta(hours=schedule.get("interval_hours", 24))
    if current - last_run < interval * 0.9:
        # Not enough time elapsed (0.9 factor allows slight early runs)
        return False

    # For cron/human schedules with specific day-of-week
    dow = schedule.get("dow")
    if dow is not None and current.weekday() != (dow % 7):
        # Python weekday: Monday=0 .. Sunday=6
        # Cron dow: Sunday=0 .. Saturday=6
        # Convert cron dow to Python: (dow - 1) % 7 if cron uses 0=Sun
        py_dow = (dow - 1) % 7 if dow > 0 else 6
        if current.weekday() != py_dow:
            return False

    return True


def compute_next_scheduled(schedule: dict, from_time: datetime) -> str:
    """Compute the next scheduled run time as an ISO 8601 string."""
    interval = timedelta(hours=schedule.get("interval_hours", 24))
    next_time = from_time + interval

    # Snap to the scheduled hour if specified
    hour = schedule.get("hour")
    if hour is not None:
        next_time = next_time.replace(hour=hour, minute=0, second=0, microsecond=0)
        if next_time <= from_time:
            next_time += timedelta(days=1)

    return next_time.isoformat(timespec="seconds")


# ---------------------------------------------------------------------------
# Capability 1 — Schedule Check
# ---------------------------------------------------------------------------

def list_agents() -> list[str]:
    """List agent directory names, excluding the template."""
    if not AGENTS_DIR.exists():
        return []
    return sorted(
        d.name
        for d in AGENTS_DIR.iterdir()
        if d.is_dir() and d.name != TEMPLATE_AGENT and not d.name.startswith(".")
    )


def get_due_agents() -> list[dict]:
    """
    Return a list of dicts for agents that are due to run:
        [{"name": str, "schedule": dict, "overdue": bool}, ...]
    Sorted with overdue agents first.
    """
    current = now_utc()
    due = []

    for name in list_agents():
        heartbeat_path = AGENTS_DIR / name / "HEARTBEAT.md"
        heartbeat_text = read_text(heartbeat_path)
        if not heartbeat_text:
            print(f"[warn] No HEARTBEAT.md for agent '{name}', skipping.", file=sys.stderr)
            continue

        schedule = parse_schedule(heartbeat_text)
        if schedule is None:
            print(f"[warn] Unparseable schedule in {heartbeat_path}, skipping.", file=sys.stderr)
            continue

        agent_state = read_json(AGENT_STATE_DIR / f"{name}.json")
        last_run_str = agent_state.get("last_run") if isinstance(agent_state, dict) else None
        last_run = parse_iso(last_run_str)

        if is_due(schedule, last_run, current):
            overdue = False
            if last_run is not None:
                next_sched = parse_iso(agent_state.get("next_scheduled")) if isinstance(agent_state, dict) else None
                if next_sched and current > next_sched + timedelta(hours=schedule.get("interval_hours", 24)):
                    overdue = True
            due.append({"name": name, "schedule": schedule, "overdue": overdue})

    # Sort: overdue first, then alphabetically
    due.sort(key=lambda a: (not a["overdue"], a["name"]))
    return due


# ---------------------------------------------------------------------------
# Capability 2 — Agent Execution
# ---------------------------------------------------------------------------

def build_agent_prompt(name: str) -> str:
    """Construct the prompt sent to the claude CLI for an agent cycle."""
    today = now_utc().strftime("%Y-%m-%d")
    return f"""Run the {name} agent cycle.

Follow the steps in agents/{name}/HEARTBEAT.md exactly:
1. Read Context — read recent journal/ entries and knowledge/ files
2. Assess State — determine current status and most valuable action
3. Execute Skill — run the appropriate skill from agents/{name}/skills/
4. Log to Journal — write a journal entry to journal/

Additional context:
- Agent definition: agents/{name}/AGENT.md
- Agent rules: agents/{name}/RULES.md
- Agent memory: agents/{name}/MEMORY.md
- Output directory: outputs/
- Journal directory: journal/
- Today's date: {today}
"""


def execute_agent(name: str, triggered_by: str = "schedule") -> dict:
    """
    Execute an agent cycle via the claude CLI.

    Returns a run entry dict ready for appending to runs.json.
    """
    started_at = iso_now()
    run_id = f"run_{now_utc().strftime('%Y%m%d_%H%M')}_{name}"

    prompt = build_agent_prompt(name)

    # Snapshot output files before run to detect new ones
    outputs_before = set()
    if OUTPUTS_DIR.exists():
        outputs_before = {str(p.relative_to(ROOT_DIR)) for p in OUTPUTS_DIR.iterdir() if p.is_file()}

    status = "failed"
    notes = None

    try:
        result = subprocess.run(
            ["claude", "-p", prompt, "--output-format", "text"],
            capture_output=True,
            text=True,
            timeout=AGENT_TIMEOUT_SECONDS,
            cwd=str(ROOT_DIR),
        )

        if result.returncode == 0:
            output_text = result.stdout.strip()
            if output_text:
                # Heuristic: if the agent says "no action" or similar, mark as skipped
                lower_out = output_text.lower()
                if any(phrase in lower_out for phrase in ["no action needed", "skipping", "nothing to do"]):
                    status = "skipped"
                    notes = "Agent assessed state and determined no action was needed."
                else:
                    status = "success"
                    # Use first 200 chars of output as notes
                    notes = output_text[:200]
            else:
                status = "skipped"
                notes = "Agent produced no output."
        else:
            status = "failed"
            notes = f"CLI exited with code {result.returncode}. stderr: {(result.stderr or '')[:200]}"

    except subprocess.TimeoutExpired:
        status = "failed"
        notes = f"Agent execution timed out after {AGENT_TIMEOUT_SECONDS}s."
    except FileNotFoundError:
        status = "failed"
        notes = "claude CLI not found on PATH. Ensure it is installed."
    except Exception as e:
        status = "failed"
        notes = f"Unexpected error: {str(e)[:200]}"

    # Detect new output files
    outputs_after = set()
    if OUTPUTS_DIR.exists():
        outputs_after = {str(p.relative_to(ROOT_DIR)) for p in OUTPUTS_DIR.iterdir() if p.is_file()}
    new_outputs = sorted(outputs_after - outputs_before)

    finished_at = iso_now()

    return {
        "id": run_id,
        "agent": name,
        "skill": None,
        "triggered_by": triggered_by,
        "started_at": started_at,
        "finished_at": finished_at,
        "status": status,
        "outputs": new_outputs,
        "triggered_pipelines": [],
        "notes": notes,
    }


# ---------------------------------------------------------------------------
# Capability 3 — State Update
# ---------------------------------------------------------------------------

def update_state(run_entry: dict, schedule: Optional[dict] = None) -> None:
    """Append a run entry to runs.json and update the per-agent state file."""
    # Append to runs.json
    runs = read_json(RUNS_FILE)
    if not isinstance(runs, list):
        runs = []
    runs.append(run_entry)
    write_json(RUNS_FILE, runs)

    # Update agent state
    name = run_entry["agent"]
    state_path = AGENT_STATE_DIR / f"{name}.json"
    agent_state = read_json(state_path)
    if not isinstance(agent_state, dict):
        agent_state = {}

    agent_state["last_run"] = run_entry["finished_at"]
    agent_state["last_status"] = run_entry["status"]
    agent_state["run_count"] = agent_state.get("run_count", 0) + 1

    # Streak logic
    if run_entry["status"] == "success":
        agent_state["streak"] = agent_state.get("streak", 0) + 1
    elif run_entry["status"] == "failed":
        agent_state["streak"] = 0
    # "skipped" does not affect streak

    # Compute next_scheduled
    if schedule:
        finished = parse_iso(run_entry["finished_at"]) or now_utc()
        agent_state["next_scheduled"] = compute_next_scheduled(schedule, finished)

    # Preserve existing kpi_snapshots
    if "kpi_snapshots" not in agent_state:
        agent_state["kpi_snapshots"] = []

    # Keep rolling window of 12 snapshots
    agent_state["kpi_snapshots"] = agent_state["kpi_snapshots"][-12:]

    write_json(state_path, agent_state)


# ---------------------------------------------------------------------------
# Capability 4 — Pipeline Processing
# ---------------------------------------------------------------------------

def parse_pipelines_md() -> dict[str, list[str]]:
    """
    Parse orchestrator/PIPELINES.md and return a mapping of
    pipeline_name -> [agent1, agent2, ...] in step order.
    """
    pipelines_path = ORCHESTRATOR_DIR / "PIPELINES.md"
    text = read_text(pipelines_path)
    if not text:
        return {}

    pipelines: dict[str, list[str]] = {}
    current_name = None

    for line in text.splitlines():
        # Match ## pipeline-name
        header = re.match(r"^##\s+(.+)$", line)
        if header:
            current_name = header.group(1).strip()
            pipelines[current_name] = []
            continue

        if current_name is not None:
            # Match numbered step: "1. agent-name → description"
            step = re.match(r"^\d+\.\s+(\S+)", line)
            if step:
                agent_name = step.group(1)
                pipelines[current_name].append(agent_name)

    return pipelines


def check_agent_triggers(agent_name: str) -> list[str]:
    """
    Read RULES.md for an agent and return a list of keywords/triggers
    that may activate pipelines.
    """
    rules_path = AGENTS_DIR / agent_name / "RULES.md"
    text = read_text(rules_path)
    triggers = []

    in_handoff = False
    for line in text.splitlines():
        if re.match(r"^##\s+Handoff", line, re.IGNORECASE):
            in_handoff = True
            continue
        if in_handoff and re.match(r"^##\s+", line):
            in_handoff = False
        if in_handoff and line.strip():
            triggers.append(line.strip())

    return triggers


def process_pipelines(run_entry: dict) -> list[str]:
    """
    After an agent run, check if any pipelines should advance.
    Returns list of pipeline names that were triggered or advanced.
    """
    if run_entry["status"] != "success":
        return []

    agent_name = run_entry["agent"]
    pipeline_defs = parse_pipelines_md()
    pipelines_state = read_json(PIPELINES_FILE)
    if not isinstance(pipelines_state, list):
        pipelines_state = []

    triggered = []

    # Check active pipelines where this agent is the current step
    for pipe_state in pipelines_state:
        if pipe_state.get("status") != "active":
            continue

        current_idx = pipe_state.get("current_step", 1) - 1  # 0-indexed
        steps = pipe_state.get("steps", [])
        if current_idx >= len(steps):
            continue

        current_step = steps[current_idx]
        if current_step.get("agent") == agent_name and current_step.get("status") == "active":
            # Mark step as completed
            current_step["status"] = "completed"
            current_step["finished_at"] = iso_now()

            # Advance to next step
            next_idx = current_idx + 1
            if next_idx < len(steps):
                pipe_state["current_step"] = next_idx + 1  # 1-indexed
                steps[next_idx]["status"] = "active"
                steps[next_idx]["started_at"] = iso_now()
                triggered.append(pipe_state["pipeline"])
            else:
                # Pipeline complete
                pipe_state["status"] = "completed"
                emit_event("pipeline_completed",
                           f"Pipeline *{pipe_state.get('pipeline', '?')}* completed successfully.")

    write_json(PIPELINES_FILE, pipelines_state)
    return triggered


def trigger_pipeline(pipeline_name: str) -> Optional[dict]:
    """
    Start a pipeline from step 1. Returns the new pipeline state dict,
    or None if the pipeline definition was not found.
    """
    pipeline_defs = parse_pipelines_md()
    if pipeline_name not in pipeline_defs:
        print(f"[error] Pipeline '{pipeline_name}' not found in PIPELINES.md.", file=sys.stderr)
        return None

    agents = pipeline_defs[pipeline_name]
    if not agents:
        print(f"[error] Pipeline '{pipeline_name}' has no steps.", file=sys.stderr)
        return None

    ts = now_utc()
    pipe_id = f"pipe_{ts.strftime('%Y%m%d_%H%M')}_{pipeline_name}"

    steps = []
    for i, agent_name in enumerate(agents):
        step = {
            "step": i + 1,
            "agent": agent_name,
            "status": "active" if i == 0 else "pending",
            "started_at": iso_now() if i == 0 else None,
            "finished_at": None,
        }
        steps.append(step)

    pipe_state = {
        "id": pipe_id,
        "pipeline": pipeline_name,
        "current_step": 1,
        "steps": steps,
        "started_at": iso_now(),
        "status": "active",
    }

    pipelines = read_json(PIPELINES_FILE)
    if not isinstance(pipelines, list):
        pipelines = []
    pipelines.append(pipe_state)
    write_json(PIPELINES_FILE, pipelines)

    return pipe_state


# ---------------------------------------------------------------------------
# Capability 5 — Alert Evaluation
# ---------------------------------------------------------------------------

def _next_alert_id(alerts: list[dict]) -> str:
    """Generate the next sequential alert ID."""
    max_num = 0
    for a in alerts:
        m = re.match(r"alert_(\d+)", a.get("id", ""))
        if m:
            max_num = max(max_num, int(m.group(1)))
    return f"alert_{max_num + 1:03d}"


def _alert_exists(alerts: list[dict], agent: str, alert_type: str) -> bool:
    """Check if an active (unresolved) alert already exists for this agent + type."""
    return any(
        a.get("agent") == agent
        and a.get("type") == alert_type
        and a.get("resolved_at") is None
        for a in alerts
    )


def _write_alert_journal(alert: dict) -> None:
    """Write a journal entry for a warning or critical alert."""
    ts = now_utc()
    filename = f"{ts.strftime('%Y-%m-%d_%H%M')}.md"
    journal_path = JOURNAL_DIR / filename

    suggested = {
        "run_failed": "Check the agent's last run notes for error details. Re-run manually if appropriate.",
        "overdue": "Verify the agent's schedule and runner cron job. Force-run if needed.",
        "kpi_decline": "Review the agent's MEMORY.md and recent outputs. Consider adjusting strategy.",
        "pipeline_stuck": "Check which step is blocked. Inspect the step agent's state for errors.",
    }

    content = f"""# Alert: {alert['type']} — {alert['agent']}

**Severity:** {alert['severity']}
**Message:** {alert['message']}

## Details
Alert ID: {alert['id']}
Created: {alert['created_at']}
Agent: {alert['agent']}
Type: {alert['type']}

## Suggested Action
{suggested.get(alert['type'], 'Review the alert and take appropriate action.')}
"""
    journal_path.write_text(content, encoding="utf-8")


def evaluate_alerts() -> list[dict]:
    """
    Scan state for alert conditions. Returns list of newly created alerts.
    """
    alerts = read_json(ALERTS_FILE)
    if not isinstance(alerts, list):
        alerts = []
    new_alerts = []
    current = now_utc()

    # --- Check runs for failures ---
    runs = read_json(RUNS_FILE)
    if isinstance(runs, list):
        # Check the last run for each agent
        latest_runs: dict[str, dict] = {}
        for r in runs:
            agent = r.get("agent", "")
            latest_runs[agent] = r  # last one wins since runs are appended

        for agent, run in latest_runs.items():
            if run.get("status") == "failed" and not _alert_exists(alerts, agent, "run_failed"):
                alert = {
                    "id": _next_alert_id(alerts + new_alerts),
                    "type": "run_failed",
                    "agent": agent,
                    "message": f"Agent '{agent}' run failed: {(run.get('notes') or 'no details')[:120]}",
                    "severity": "warning",
                    "created_at": iso_now(),
                    "resolved_at": None,
                }
                new_alerts.append(alert)

    # --- Check for overdue agents ---
    for name in list_agents():
        state_path = AGENT_STATE_DIR / f"{name}.json"
        agent_state = read_json(state_path)
        if not isinstance(agent_state, dict):
            continue

        next_sched = parse_iso(agent_state.get("next_scheduled"))
        if next_sched is None:
            continue

        # Parse schedule for interval
        heartbeat_text = read_text(AGENTS_DIR / name / "HEARTBEAT.md")
        schedule = parse_schedule(heartbeat_text)
        if schedule is None:
            continue

        interval = timedelta(hours=schedule.get("interval_hours", 24))
        if current > next_sched + interval and not _alert_exists(alerts, name, "overdue"):
            alert = {
                "id": _next_alert_id(alerts + new_alerts),
                "type": "overdue",
                "agent": name,
                "message": f"Agent '{name}' has missed more than 1 scheduled cycle. Next was {format_dt_short(next_sched)}.",
                "severity": "warning",
                "created_at": iso_now(),
                "resolved_at": None,
            }
            new_alerts.append(alert)

    # --- Check for KPI decline ---
    for name in list_agents():
        state_path = AGENT_STATE_DIR / f"{name}.json"
        agent_state = read_json(state_path)
        if not isinstance(agent_state, dict):
            continue

        snapshots = agent_state.get("kpi_snapshots", [])
        if len(snapshots) < 3:
            continue

        last_three = snapshots[-3:]
        # Check each metric across the 3 snapshots
        all_metrics = set()
        for s in last_three:
            all_metrics.update(s.get("metrics", {}).keys())

        for metric in all_metrics:
            values = []
            for s in last_three:
                v = s.get("metrics", {}).get(metric)
                if v is not None:
                    values.append(v)

            if len(values) == 3 and values[0] > values[1] > values[2]:
                # 2 consecutive declines (3 points descending)
                # Note: snapshots are chronological, so this means newest is lowest
                pass
            elif len(values) == 3 and values[2] < values[1] < values[0]:
                # Chronological order: values[0]=oldest, values[2]=newest — declining
                if not _alert_exists(alerts, name, "kpi_decline"):
                    alert = {
                        "id": _next_alert_id(alerts + new_alerts),
                        "type": "kpi_decline",
                        "agent": name,
                        "message": f"Metric '{metric}' declining for 3 consecutive snapshots in agent '{name}'.",
                        "severity": "warning",
                        "created_at": iso_now(),
                        "resolved_at": None,
                    }
                    new_alerts.append(alert)
                break  # One alert per agent is enough

    # --- Check for stuck pipelines ---
    pipelines = read_json(PIPELINES_FILE)
    if isinstance(pipelines, list):
        for pipe in pipelines:
            if pipe.get("status") not in ("active", "paused"):
                continue
            for step in pipe.get("steps", []):
                if step.get("status") in ("active", "paused") and step.get("started_at"):
                    started = parse_iso(step["started_at"])
                    if started and current - started > timedelta(hours=48):
                        pipe_name = pipe.get("pipeline", "unknown")
                        agent = step.get("agent", "unknown")
                        if not _alert_exists(alerts, agent, "pipeline_stuck"):
                            alert = {
                                "id": _next_alert_id(alerts + new_alerts),
                                "type": "pipeline_stuck",
                                "agent": agent,
                                "message": f"Pipeline '{pipe_name}' step {step.get('step')} (agent '{agent}') stuck for >48h.",
                                "severity": "critical",
                                "created_at": iso_now(),
                                "resolved_at": None,
                            }
                            new_alerts.append(alert)

    # --- Severity escalation: unresolved warning alerts older than 7 days ---
    for alert in alerts:
        if alert.get("resolved_at") is not None:
            continue
        if alert.get("severity") != "warning":
            continue
        if alert.get("type") not in ("overdue", "kpi_decline"):
            continue
        created = parse_iso(alert.get("created_at"))
        if created and current - created > timedelta(days=7):
            alert["severity"] = "critical"

    # Merge new alerts and write
    alerts.extend(new_alerts)
    write_json(ALERTS_FILE, alerts)

    # Write journal entries for new warning/critical alerts
    for alert in new_alerts:
        if alert.get("severity") in ("warning", "critical"):
            _write_alert_journal(alert)
        # Emit notification for alert creation
        emit_event("alert_created",
                    f"Alert *{alert['id']}* ({alert['type']}) created for agent *{alert['agent']}*: {alert['message']}")

    return new_alerts


def resolve_alert(alert_id: str) -> bool:
    """Mark an alert as resolved. Returns True if found and resolved."""
    alerts = read_json(ALERTS_FILE)
    if not isinstance(alerts, list):
        print(f"[error] No alerts found.", file=sys.stderr)
        return False

    for alert in alerts:
        if alert.get("id") == alert_id:
            if alert.get("resolved_at") is not None:
                print(f"Alert {alert_id} is already resolved.", file=sys.stderr)
                return True
            alert["resolved_at"] = iso_now()
            write_json(ALERTS_FILE, alerts)
            print(f"Alert {alert_id} resolved.")
            emit_event("alert_resolved", f"Alert *{alert_id}* has been resolved.")
            return True

    print(f"[error] Alert '{alert_id}' not found.", file=sys.stderr)
    return False


# ---------------------------------------------------------------------------
# Capability 6 — Dashboard Generation
# ---------------------------------------------------------------------------

def generate_dashboard() -> str:
    """Generate STATUS.md content from state data."""
    current = now_utc()
    lines = [
        "# System Status",
        "",
        f"> Last updated: {current.strftime('%Y-%m-%d %H:%M')} UTC",
        "",
    ]

    # --- Agent Status ---
    lines.append("## Agent Status")
    lines.append("")

    runs = read_json(RUNS_FILE)
    agents_with_runs = set()
    if isinstance(runs, list):
        for r in runs:
            agents_with_runs.add(r.get("agent"))

    if not agents_with_runs:
        lines.append("_No data yet._")
    else:
        lines.append("| Agent | Last Run | Status | Streak | Next Scheduled |")
        lines.append("|-------|----------|--------|--------|----------------|")
        for name in sorted(agents_with_runs):
            state_path = AGENT_STATE_DIR / f"{name}.json"
            agent_state = read_json(state_path)
            if not isinstance(agent_state, dict):
                continue
            last_run = format_dt_short(parse_iso(agent_state.get("last_run")))
            status = agent_state.get("last_status", "—")
            streak = agent_state.get("streak", 0)
            next_sched = format_dt_short(parse_iso(agent_state.get("next_scheduled")))
            lines.append(f"| {name} | {last_run} | {status} | {streak} | {next_sched} |")

    lines.append("")

    # --- Active Pipelines ---
    lines.append("## Active Pipelines")
    lines.append("")

    pipelines = read_json(PIPELINES_FILE)
    active_pipes = [
        p for p in (pipelines if isinstance(pipelines, list) else [])
        if p.get("status") in ("active", "paused")
    ]

    if not active_pipes:
        lines.append("_No data yet._")
    else:
        lines.append("| Pipeline | Current Step | Status | Started |")
        lines.append("|----------|-------------|--------|---------|")
        for p in active_pipes:
            current_step_idx = p.get("current_step", 1) - 1
            steps = p.get("steps", [])
            total = len(steps)
            step_agent = steps[current_step_idx]["agent"] if current_step_idx < len(steps) else "?"
            step_label = f"{step_agent} (step {current_step_idx + 1}/{total})"
            started = format_dt_short(parse_iso(p.get("started_at")))
            lines.append(f"| {p.get('pipeline', '?')} | {step_label} | {p.get('status', '?')} | {started} |")

    lines.append("")

    # --- Alerts ---
    lines.append("## Alerts")
    lines.append("")

    alerts = read_json(ALERTS_FILE)
    active_alerts = [
        a for a in (alerts if isinstance(alerts, list) else [])
        if a.get("resolved_at") is None
    ]

    if not active_alerts:
        lines.append("_No data yet._")
    else:
        lines.append("| ID | Type | Agent | Severity | Message | Created |")
        lines.append("|----|------|-------|----------|---------|---------|")
        for a in active_alerts:
            created = format_dt_short(parse_iso(a.get("created_at")))
            lines.append(
                f"| {a.get('id', '?')} | {a.get('type', '?')} | {a.get('agent', '?')} "
                f"| {a.get('severity', '?')} | {a.get('message', '?')} | {created} |"
            )

    lines.append("")

    # --- KPI Trends ---
    lines.append("## KPI Trends (Last 4 Snapshots)")
    lines.append("")

    has_kpi = False
    for name in sorted(agents_with_runs):
        state_path = AGENT_STATE_DIR / f"{name}.json"
        agent_state = read_json(state_path)
        if not isinstance(agent_state, dict):
            continue

        snapshots = agent_state.get("kpi_snapshots", [])
        if not snapshots:
            continue

        last_four = snapshots[-4:]
        # Collect all metric names across snapshots
        metric_names = []
        seen = set()
        for s in last_four:
            for k in s.get("metrics", {}):
                if k not in seen:
                    metric_names.append(k)
                    seen.add(k)

        if not metric_names:
            continue

        has_kpi = True
        lines.append(f"### {name}")

        header = "| Date |" + " | ".join(m.replace("_", " ").title() for m in metric_names) + " |"
        separator = "|------|" + " | ".join("---" for _ in metric_names) + " |"
        lines.append(header)
        lines.append(separator)

        for s in reversed(last_four):  # Most recent first
            date = s.get("date", "?")
            values = []
            for m in metric_names:
                v = s.get("metrics", {}).get(m)
                if v is None:
                    values.append("—")
                elif isinstance(v, float) and v < 1:
                    values.append(f"{v:.0%}")
                elif isinstance(v, float):
                    values.append(f"{v:,.0f}")
                elif isinstance(v, int):
                    values.append(f"{v:,}")
                else:
                    values.append(str(v))
            lines.append(f"| {date} | " + " | ".join(values) + " |")

        lines.append("")

    if not has_kpi:
        lines.append("_No data yet._")
        lines.append("")

    return "\n".join(lines)


def write_dashboard() -> None:
    """Regenerate STATUS.md."""
    content = generate_dashboard()
    STATUS_FILE.write_text(content, encoding="utf-8")
    print(f"[info] STATUS.md updated.", file=sys.stderr)


# ---------------------------------------------------------------------------
# Command: run
# ---------------------------------------------------------------------------

def cmd_run(agent_name: Optional[str] = None) -> None:
    """Execute the full run cycle: schedule check, execute, state, pipelines, alerts, dashboard."""
    ensure_dirs()

    if agent_name:
        # Force-run a specific agent
        agents_to_run = [{"name": agent_name, "schedule": None, "overdue": False}]
        triggered_by = "manual"
        print(f"[info] Force-running agent: {agent_name}")

        # Try to parse schedule for state update
        heartbeat_text = read_text(AGENTS_DIR / agent_name / "HEARTBEAT.md")
        schedule = parse_schedule(heartbeat_text) if heartbeat_text else None
        if schedule:
            agents_to_run[0]["schedule"] = schedule
    else:
        # Check schedules
        agents_to_run = get_due_agents()
        triggered_by = "schedule"
        if not agents_to_run:
            print("[info] No agents are due to run.")
        else:
            names = ", ".join(a["name"] for a in agents_to_run)
            print(f"[info] Due agents: {names}")

    # Execute each agent
    for agent_info in agents_to_run:
        name = agent_info["name"]
        print(f"\n[info] Running agent: {name} ...")

        # Verify agent directory exists
        if not (AGENTS_DIR / name).is_dir():
            print(f"[error] Agent directory not found: {AGENTS_DIR / name}", file=sys.stderr)
            continue

        run_entry = execute_agent(name, triggered_by=triggered_by)
        print(f"[info] Agent '{name}' finished with status: {run_entry['status']}")

        # Emit notification events based on run status
        if run_entry["status"] == "success":
            emit_event("run_completed", f"Agent *{name}* completed successfully.")
        elif run_entry["status"] == "failed":
            fail_notes = run_entry.get("notes") or "No details"
            emit_event("run_failed", f"Agent *{name}* failed: {fail_notes}")

        # Process pipelines
        triggered_pipes = process_pipelines(run_entry)
        run_entry["triggered_pipelines"] = triggered_pipes
        if triggered_pipes:
            print(f"[info] Triggered pipelines: {', '.join(triggered_pipes)}")

        # Update state
        update_state(run_entry, schedule=agent_info.get("schedule"))

    # Evaluate alerts
    new_alerts = evaluate_alerts()
    if new_alerts:
        print(f"\n[info] {len(new_alerts)} new alert(s) created.")
        for a in new_alerts:
            print(f"  [{a['severity']}] {a['type']}: {a['message']}")

    # Regenerate dashboard
    write_dashboard()


# ---------------------------------------------------------------------------
# Command: status
# ---------------------------------------------------------------------------

def cmd_status() -> None:
    """Print STATUS.md to stdout, generating it first if needed."""
    ensure_dirs()
    if not STATUS_FILE.exists():
        write_dashboard()
    print(read_text(STATUS_FILE))


# ---------------------------------------------------------------------------
# Command: pipeline
# ---------------------------------------------------------------------------

def cmd_pipeline(pipeline_name: str) -> None:
    """Trigger a named pipeline from step 1 and execute the first agent."""
    ensure_dirs()

    pipe_state = trigger_pipeline(pipeline_name)
    if pipe_state is None:
        sys.exit(1)

    print(f"[info] Pipeline '{pipeline_name}' started: {pipe_state['id']}")

    # Execute the first agent
    first_agent = pipe_state["steps"][0]["agent"]
    print(f"[info] Executing first step: agent '{first_agent}'")

    run_entry = execute_agent(first_agent, triggered_by="pipeline")
    print(f"[info] Agent '{first_agent}' finished with status: {run_entry['status']}")

    # Process pipeline advancement
    triggered_pipes = process_pipelines(run_entry)
    run_entry["triggered_pipelines"] = triggered_pipes

    # Parse schedule for state update
    heartbeat_text = read_text(AGENTS_DIR / first_agent / "HEARTBEAT.md")
    schedule = parse_schedule(heartbeat_text) if heartbeat_text else None

    update_state(run_entry, schedule=schedule)
    evaluate_alerts()
    write_dashboard()


# ---------------------------------------------------------------------------
# Command: alerts
# ---------------------------------------------------------------------------

def cmd_alerts(resolve_id: Optional[str] = None) -> None:
    """List active alerts or resolve a specific one."""
    ensure_dirs()

    if resolve_id:
        if not resolve_alert(resolve_id):
            sys.exit(1)
        write_dashboard()
        return

    alerts = read_json(ALERTS_FILE)
    active = [a for a in (alerts if isinstance(alerts, list) else []) if a.get("resolved_at") is None]

    if not active:
        print("No active alerts.")
        return

    # Print as a table
    print(f"{'ID':<12} {'Type':<16} {'Agent':<16} {'Severity':<10} {'Message'}")
    print("-" * 80)
    for a in active:
        print(
            f"{a.get('id', '?'):<12} {a.get('type', '?'):<16} "
            f"{a.get('agent', '?'):<16} {a.get('severity', '?'):<10} "
            f"{a.get('message', '?')}"
        )


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main() -> None:
    parser = argparse.ArgumentParser(
        description="Runner for markdown-only agent orchestration system.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""Examples:
  python runner-python.py run                     Check schedules, run due agents
  python runner-python.py run --agent podcast      Force-run the podcast agent
  python runner-python.py status                  Print system status dashboard
  python runner-python.py pipeline content-repurpose  Trigger a pipeline
  python runner-python.py alerts                  List active alerts
  python runner-python.py alerts --resolve alert_001  Resolve an alert
""",
    )

    subparsers = parser.add_subparsers(dest="command", help="Command to run")

    # run
    run_parser = subparsers.add_parser("run", help="Check schedules and run due agents")
    run_parser.add_argument("--agent", type=str, default=None, help="Force-run a specific agent by name")

    # status
    subparsers.add_parser("status", help="Print STATUS.md to stdout")

    # pipeline
    pipe_parser = subparsers.add_parser("pipeline", help="Trigger a named pipeline from step 1")
    pipe_parser.add_argument("name", type=str, help="Pipeline name as defined in PIPELINES.md")

    # alerts
    alerts_parser = subparsers.add_parser("alerts", help="List active alerts or resolve one")
    alerts_parser.add_argument("--resolve", type=str, default=None, metavar="ID", help="Resolve an alert by ID")

    args = parser.parse_args()

    if args.command is None:
        parser.print_help()
        sys.exit(1)

    if args.command == "run":
        cmd_run(agent_name=args.agent)
    elif args.command == "status":
        cmd_status()
    elif args.command == "pipeline":
        cmd_pipeline(args.name)
    elif args.command == "alerts":
        cmd_alerts(resolve_id=args.resolve)


if __name__ == "__main__":
    main()
