#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# runner-bash.sh — Example Bash Runner for Markdown-Only Agent Orchestration
# =============================================================================
#
# This is a reference implementation of the runner specification defined in
# RUNNER_SPEC.md. It automates agent scheduling, execution, state tracking,
# pipeline processing, alert evaluation, and dashboard generation.
#
# Dependencies:
#   - jq        (https://jqlang.github.io/jq/) — JSON processing
#   - claude    (Claude Code CLI) — LLM invocation for agent execution
#   - date      (GNU coreutils or macOS) — timestamp handling
#   - bash 4+   (associative arrays, mapfile)
#
# Usage:
#   ./runner-bash.sh run                    # Check schedules, run due agents
#   ./runner-bash.sh run {agent-name}       # Force-run specific agent
#   ./runner-bash.sh status                 # Print STATUS.md
#   ./runner-bash.sh pipeline {name}        # Trigger pipeline from step 1
#   ./runner-bash.sh alerts                 # List active alerts
#   ./runner-bash.sh alerts resolve {id}    # Resolve an alert
#
# =============================================================================

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Auto-detect project root relative to this script (../../ from examples/runners/)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

STATE_DIR="$ROOT_DIR/state"
AGENTS_DIR="$ROOT_DIR/agents"
JOURNAL_DIR="$ROOT_DIR/journal"
OUTPUTS_DIR="$ROOT_DIR/outputs"
ORCHESTRATOR_DIR="$ROOT_DIR/orchestrator"
STATUS_FILE="$ROOT_DIR/STATUS.md"

AGENT_TIMEOUT=300  # 5 minutes per agent execution

# ---------------------------------------------------------------------------
# Utility Functions
# ---------------------------------------------------------------------------

# Return current UTC time as ISO 8601.
now_iso() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

# Return current UTC date as YYYY-MM-DD.
today_date() {
  date -u +"%Y-%m-%d"
}

# Return current UTC time formatted for filenames (HHMM).
now_hhmm() {
  date -u +"%H%M"
}

# Return current UTC time as a Unix epoch (seconds).
now_epoch() {
  date -u +"%s"
}

# Convert an ISO 8601 timestamp to Unix epoch. Handles both GNU and macOS date.
iso_to_epoch() {
  local ts="$1"
  if date --version >/dev/null 2>&1; then
    # GNU date
    date -d "$ts" +"%s" 2>/dev/null || echo "0"
  else
    # macOS date — convert ISO 8601 to a format it understands
    # Replace T with space, remove trailing Z for parsing
    local clean="${ts//T/ }"
    clean="${clean%%Z*}"
    date -j -u -f "%Y-%m-%d %H:%M:%S" "$clean" +"%s" 2>/dev/null || echo "0"
  fi
}

# Log a message to stderr with a timestamp prefix.
log_info() {
  echo "[$(now_iso)] INFO: $*" >&2
}

log_warn() {
  echo "[$(now_iso)] WARN: $*" >&2
}

log_error() {
  echo "[$(now_iso)] ERROR: $*" >&2
}

# ---------------------------------------------------------------------------
# 7. Notifications — Optional Telegram notifications (fire-and-forget)
# ---------------------------------------------------------------------------

CONFIG_FILE="$ROOT_DIR/config.json"

# Load notification config from config.json. Returns empty if missing or disabled.
load_config() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "{}"
    return
  fi
  cat "$CONFIG_FILE" 2>/dev/null || echo "{}"
}

# Send a message via Telegram Bot API.
# Arguments: bot_token, chat_id, message
send_telegram() {
  local bot_token="$1"
  local chat_id="$2"
  local message="$3"

  curl -s -X POST "https://api.telegram.org/bot${bot_token}/sendMessage" \
    -H "Content-Type: application/json" \
    -d "$(jq -n \
      --arg chat_id "$chat_id" \
      --arg text "$message" \
      '{"chat_id": $chat_id, "text": $text, "parse_mode": "Markdown"}')" \
    >/dev/null 2>&1 || true
}

# Emit a notification event. Checks config, quiet hours, and event filters.
# Arguments: event_name, message
# This function never blocks the runner — all errors are caught and logged.
emit_event() {
  local event_name="$1"
  local message="$2"

  # Load config each time (simple approach; config could change between runs)
  local config
  config="$(load_config)"

  # Check if telegram provider exists and is enabled
  local tg_enabled
  tg_enabled="$(echo "$config" | jq -r '.notifications.telegram.enabled // false' 2>/dev/null)"
  if [[ "$tg_enabled" != "true" ]]; then
    return
  fi

  # Check if this event is in the events list
  local event_match
  event_match="$(echo "$config" | jq -r --arg evt "$event_name" \
    '.notifications.telegram.events // [] | map(select(. == $evt)) | length' 2>/dev/null)"
  if [[ "$event_match" -eq 0 ]]; then
    return
  fi

  # Check quiet hours
  local quiet_start quiet_end
  quiet_start="$(echo "$config" | jq -r '.notifications.telegram.quiet_hours.start // empty' 2>/dev/null)"
  quiet_end="$(echo "$config" | jq -r '.notifications.telegram.quiet_hours.end // empty' 2>/dev/null)"

  if [[ -n "$quiet_start" && -n "$quiet_end" ]]; then
    local current_hour
    current_hour="$(date -u +%H)"
    # Check if current hour is within quiet hours
    local in_quiet=0
    if [[ "$quiet_start" -le "$quiet_end" ]]; then
      # Same-day range (e.g., 09-17)
      if [[ "$current_hour" -ge "$quiet_start" && "$current_hour" -lt "$quiet_end" ]]; then
        in_quiet=1
      fi
    else
      # Overnight range (e.g., 22-07)
      if [[ "$current_hour" -ge "$quiet_start" || "$current_hour" -lt "$quiet_end" ]]; then
        in_quiet=1
      fi
    fi

    if [[ $in_quiet -eq 1 ]]; then
      # Check if event is in the except list
      local except_match
      except_match="$(echo "$config" | jq -r --arg evt "$event_name" \
        '.notifications.telegram.quiet_hours.except // [] | map(select(. == $evt)) | length' 2>/dev/null)"
      if [[ "$except_match" -eq 0 ]]; then
        return
      fi
    fi
  fi

  # Send the notification
  local bot_token chat_id
  bot_token="$(echo "$config" | jq -r '.notifications.telegram.bot_token // empty' 2>/dev/null)"
  chat_id="$(echo "$config" | jq -r '.notifications.telegram.chat_id // empty' 2>/dev/null)"

  if [[ -n "$bot_token" && -n "$chat_id" ]]; then
    send_telegram "$bot_token" "$chat_id" "$message" &
    log_info "Notification sent for event '$event_name'."
  fi
}

# ---------------------------------------------------------------------------
# State Initialization
# ---------------------------------------------------------------------------

# Ensure state directories and files exist with valid JSON defaults.
init_state() {
  mkdir -p "$STATE_DIR/agents"
  mkdir -p "$JOURNAL_DIR"
  mkdir -p "$OUTPUTS_DIR"

  if [[ ! -f "$STATE_DIR/runs.json" ]]; then
    echo "[]" > "$STATE_DIR/runs.json"
  fi
  if [[ ! -f "$STATE_DIR/alerts.json" ]]; then
    echo "[]" > "$STATE_DIR/alerts.json"
  fi
  if [[ ! -f "$STATE_DIR/pipelines.json" ]]; then
    echo "[]" > "$STATE_DIR/pipelines.json"
  fi

  # Validate that state files contain valid JSON arrays
  for f in "$STATE_DIR/runs.json" "$STATE_DIR/alerts.json" "$STATE_DIR/pipelines.json"; do
    if [[ ! -s "$f" ]] || ! jq empty "$f" 2>/dev/null; then
      echo "[]" > "$f"
    fi
  done
}

# Initialize or return the agent state file. Returns the file path.
init_agent_state() {
  local name="$1"
  local state_file="$STATE_DIR/agents/${name}.json"

  if [[ ! -f "$state_file" ]] || [[ ! -s "$state_file" ]] || ! jq empty "$state_file" 2>/dev/null; then
    cat > "$state_file" <<'AGENT_STATE'
{
  "last_run": null,
  "last_status": null,
  "run_count": 0,
  "streak": 0,
  "kpi_snapshots": [],
  "next_scheduled": null
}
AGENT_STATE
  fi

  echo "$state_file"
}

# ---------------------------------------------------------------------------
# 1. Schedule Check
# ---------------------------------------------------------------------------

# Parse the schedule line from a HEARTBEAT.md file. Returns a simplified
# representation that can be evaluated against the current time.
#
# Supported formats:
#   - "cron: 0 9 * * 1"
#   - "Daily"
#   - "Weekly (every Monday morning)"
#   - "Every 6 hours"
parse_schedule() {
  local heartbeat_file="$1"

  if [[ ! -f "$heartbeat_file" ]]; then
    echo ""
    return
  fi

  # Extract lines from the ## Schedule section
  local in_schedule=0
  local schedule_line=""

  while IFS= read -r line; do
    if [[ "$line" =~ ^##[[:space:]]+Schedule ]]; then
      in_schedule=1
      continue
    fi
    if [[ $in_schedule -eq 1 && "$line" =~ ^## ]]; then
      break
    fi
    if [[ $in_schedule -eq 1 && -n "$line" && ! "$line" =~ ^[[:space:]]*$ ]]; then
      # Strip markdown formatting: bold, backticks, list markers
      schedule_line="$(echo "$line" | sed 's/^[[:space:]]*[-*]\{0,1\}[[:space:]]*//' | sed 's/\*\*//g' | sed 's/`//g')"
      break
    fi
  done < "$heartbeat_file"

  echo "$schedule_line"
}

# Given a schedule string and a last_run timestamp, compute the interval in
# seconds and determine whether the agent is due.
# Returns: "due" or "not_due"
check_if_due() {
  local schedule="$1"
  local last_run="$2"
  local current_epoch
  current_epoch="$(now_epoch)"

  # If never run, it is due
  if [[ -z "$last_run" || "$last_run" == "null" ]]; then
    echo "due"
    return
  fi

  local last_epoch
  last_epoch="$(iso_to_epoch "$last_run")"
  local elapsed=$(( current_epoch - last_epoch ))

  local interval_seconds=0

  # Parse cron expression (simplified — evaluate minute and hour fields)
  if [[ "$schedule" =~ ^cron:[[:space:]]*(.+)$ ]]; then
    local cron_expr="${BASH_REMATCH[1]}"
    # Simplified cron: extract interval heuristic from the fields
    # Full cron parsing is complex; we approximate common patterns
    read -r cron_min cron_hour cron_dom cron_mon cron_dow <<< "$cron_expr"

    if [[ "$cron_dow" != "*" && "$cron_dom" == "*" ]]; then
      # Weekly schedule
      interval_seconds=$(( 7 * 24 * 3600 ))
    elif [[ "$cron_dom" != "*" ]]; then
      # Monthly schedule
      interval_seconds=$(( 30 * 24 * 3600 ))
    elif [[ "$cron_hour" != "*" && "$cron_min" != "*" ]]; then
      # Daily at a specific time
      interval_seconds=$(( 24 * 3600 ))
    elif [[ "$cron_hour" =~ \*/([0-9]+) ]]; then
      # Every N hours
      interval_seconds=$(( ${BASH_REMATCH[1]} * 3600 ))
    elif [[ "$cron_min" =~ \*/([0-9]+) ]]; then
      # Every N minutes
      interval_seconds=$(( ${BASH_REMATCH[1]} * 60 ))
    else
      # Default: daily
      interval_seconds=$(( 24 * 3600 ))
    fi

  # Human-readable: "Daily"
  elif [[ "$schedule" =~ ^[Dd]aily ]]; then
    interval_seconds=$(( 24 * 3600 ))

  # Human-readable: "Weekly"
  elif [[ "$schedule" =~ ^[Ww]eekly ]]; then
    interval_seconds=$(( 7 * 24 * 3600 ))

  # Human-readable: "Every N hours"
  elif [[ "$schedule" =~ [Ee]very[[:space:]]+([0-9]+)[[:space:]]+hours? ]]; then
    interval_seconds=$(( ${BASH_REMATCH[1]} * 3600 ))

  # Human-readable: "Every N minutes"
  elif [[ "$schedule" =~ [Ee]very[[:space:]]+([0-9]+)[[:space:]]+minutes? ]]; then
    interval_seconds=$(( ${BASH_REMATCH[1]} * 60 ))

  else
    # Unrecognized schedule — cannot determine, treat as not due
    echo "unknown"
    return
  fi

  if [[ $elapsed -ge $interval_seconds ]]; then
    echo "due"
  else
    echo "not_due"
  fi
}

# Compute the next scheduled time from a schedule string and the current time.
# Returns an ISO 8601 timestamp.
compute_next_scheduled() {
  local schedule="$1"
  local current_epoch
  current_epoch="$(now_epoch)"
  local interval_seconds=0

  if [[ "$schedule" =~ ^cron:[[:space:]]*(.+)$ ]]; then
    local cron_expr="${BASH_REMATCH[1]}"
    read -r cron_min cron_hour cron_dom cron_mon cron_dow <<< "$cron_expr"
    if [[ "$cron_dow" != "*" && "$cron_dom" == "*" ]]; then
      interval_seconds=$(( 7 * 24 * 3600 ))
    elif [[ "$cron_dom" != "*" ]]; then
      interval_seconds=$(( 30 * 24 * 3600 ))
    elif [[ "$cron_hour" != "*" && "$cron_min" != "*" ]]; then
      interval_seconds=$(( 24 * 3600 ))
    elif [[ "$cron_hour" =~ \*/([0-9]+) ]]; then
      interval_seconds=$(( ${BASH_REMATCH[1]} * 3600 ))
    elif [[ "$cron_min" =~ \*/([0-9]+) ]]; then
      interval_seconds=$(( ${BASH_REMATCH[1]} * 60 ))
    else
      interval_seconds=$(( 24 * 3600 ))
    fi
  elif [[ "$schedule" =~ ^[Dd]aily ]]; then
    interval_seconds=$(( 24 * 3600 ))
  elif [[ "$schedule" =~ ^[Ww]eekly ]]; then
    interval_seconds=$(( 7 * 24 * 3600 ))
  elif [[ "$schedule" =~ [Ee]very[[:space:]]+([0-9]+)[[:space:]]+hours? ]]; then
    interval_seconds=$(( ${BASH_REMATCH[1]} * 3600 ))
  elif [[ "$schedule" =~ [Ee]very[[:space:]]+([0-9]+)[[:space:]]+minutes? ]]; then
    interval_seconds=$(( ${BASH_REMATCH[1]} * 60 ))
  else
    interval_seconds=$(( 24 * 3600 ))
  fi

  local next_epoch=$(( current_epoch + interval_seconds ))
  if date --version >/dev/null 2>&1; then
    date -u -d "@$next_epoch" +"%Y-%m-%dT%H:%M:%SZ"
  else
    date -u -r "$next_epoch" +"%Y-%m-%dT%H:%M:%SZ"
  fi
}

# Return a list of agent directory names that are due to run.
get_due_agents() {
  local due_agents=()

  for agent_dir in "$AGENTS_DIR"/*/; do
    local name
    name="$(basename "$agent_dir")"

    # Skip the template directory
    if [[ "$name" == "standard-agent" ]]; then
      continue
    fi

    local heartbeat="$agent_dir/HEARTBEAT.md"
    if [[ ! -f "$heartbeat" ]]; then
      log_warn "Agent '$name' has no HEARTBEAT.md — skipping."
      continue
    fi

    local schedule
    schedule="$(parse_schedule "$heartbeat")"
    if [[ -z "$schedule" ]]; then
      log_warn "Agent '$name' has no parseable schedule in HEARTBEAT.md — skipping."
      continue
    fi

    local state_file
    state_file="$(init_agent_state "$name")"
    local last_run
    last_run="$(jq -r '.last_run // empty' "$state_file" 2>/dev/null || echo "")"

    local status
    status="$(check_if_due "$schedule" "$last_run")"

    if [[ "$status" == "due" ]]; then
      due_agents+=("$name")
    elif [[ "$status" == "unknown" ]]; then
      log_warn "Agent '$name' has unrecognized schedule format: '$schedule' — skipping."
    fi
  done

  # Print each due agent on its own line
  for agent in "${due_agents[@]+"${due_agents[@]}"}"; do
    echo "$agent"
  done
}

# ---------------------------------------------------------------------------
# 2. Agent Execution
# ---------------------------------------------------------------------------

# Execute a single agent's heartbeat cycle via the Claude CLI.
# Arguments: agent_name, triggered_by (schedule|manual|pipeline)
# Prints a JSON object with the run result.
execute_agent() {
  local name="$1"
  local triggered_by="${2:-schedule}"
  local agent_dir="$AGENTS_DIR/$name"
  local started_at
  started_at="$(now_iso)"
  local run_id="run_$(date -u +%Y%m%d)_$(now_hhmm)_${name}"

  log_info "Executing agent '$name' (triggered_by=$triggered_by)..."

  # Verify required agent files exist
  if [[ ! -f "$agent_dir/AGENT.md" ]]; then
    log_error "Agent '$name' missing AGENT.md — aborting execution."
    echo "{\"status\":\"failed\",\"notes\":\"Missing AGENT.md\"}"
    return 1
  fi

  # Snapshot outputs directory before execution to detect new files
  local outputs_before
  outputs_before="$(find "$OUTPUTS_DIR" -type f -name "*.md" 2>/dev/null | sort)"

  # Construct the prompt per the spec
  local today
  today="$(today_date)"
  local prompt
  prompt="$(cat <<PROMPT
Run the ${name} agent cycle.

Follow the steps in agents/${name}/HEARTBEAT.md exactly:
1. Read Context — read recent journal/ entries and knowledge/ files
2. Assess State — determine current status and most valuable action
3. Execute Skill — run the appropriate skill from agents/${name}/skills/
4. Log to Journal — write a journal entry to journal/

Additional context:
- Agent definition: agents/${name}/AGENT.md
- Agent rules: agents/${name}/RULES.md
- Agent memory: agents/${name}/MEMORY.md
- Output directory: outputs/
- Journal directory: journal/
- Today's date: ${today}
PROMPT
)"

  # Invoke the Claude CLI with a timeout
  local claude_output=""
  local exit_code=0

  if command -v claude >/dev/null 2>&1; then
    claude_output="$(timeout "$AGENT_TIMEOUT" claude -p "$prompt" --allowedTools "Read,Write,Edit,Glob,Grep,Bash" 2>&1)" || exit_code=$?
  else
    log_error "Claude CLI not found. Install it or add it to PATH."
    claude_output="Claude CLI not available"
    exit_code=1
  fi

  local finished_at
  finished_at="$(now_iso)"

  # Determine run status from exit code and output
  local status="success"
  local notes=""

  if [[ $exit_code -ne 0 ]]; then
    if [[ $exit_code -eq 124 ]]; then
      status="failed"
      notes="Execution timed out after ${AGENT_TIMEOUT}s."
    else
      status="failed"
      notes="Claude CLI exited with code $exit_code."
    fi
  fi

  # Detect new output files created during this run
  local outputs_after
  outputs_after="$(find "$OUTPUTS_DIR" -type f -name "*.md" 2>/dev/null | sort)"
  local new_outputs
  new_outputs="$(comm -13 <(echo "$outputs_before") <(echo "$outputs_after") 2>/dev/null || true)"

  # Build outputs array as JSON
  local outputs_json="[]"
  if [[ -n "$new_outputs" ]]; then
    outputs_json="$(echo "$new_outputs" | while IFS= read -r filepath; do
      # Make path relative to ROOT_DIR
      local rel_path="${filepath#"$ROOT_DIR/"}"
      echo "$rel_path"
    done | jq -R -s 'split("\n") | map(select(length > 0))')"
  fi

  # Check if the agent assessed and skipped (look for "skip" indicators in output)
  if [[ "$status" == "success" && "$claude_output" =~ [Ss]kipp(ed|ing)|[Nn]o[[:space:]]action[[:space:]]needed ]]; then
    status="skipped"
    notes="Agent assessed state and determined no action was needed."
  fi

  # If no summary was captured, use a generic one
  if [[ -z "$notes" && "$status" == "success" ]]; then
    notes="Agent cycle completed successfully."
  fi

  # Return structured result
  cat <<RESULT
{
  "id": "$run_id",
  "agent": "$name",
  "skill": null,
  "triggered_by": "$triggered_by",
  "started_at": "$started_at",
  "finished_at": "$finished_at",
  "status": "$status",
  "outputs": $outputs_json,
  "triggered_pipelines": [],
  "notes": $(echo "$notes" | jq -R -s '.')
}
RESULT
}

# ---------------------------------------------------------------------------
# 3. State Update
# ---------------------------------------------------------------------------

# Append a run entry to state/runs.json.
append_run_entry() {
  local run_json="$1"

  local tmp_file
  tmp_file="$(mktemp)"
  jq --argjson entry "$run_json" '. + [$entry]' "$STATE_DIR/runs.json" > "$tmp_file"
  mv "$tmp_file" "$STATE_DIR/runs.json"
}

# Update the per-agent state file after a run.
update_agent_state() {
  local name="$1"
  local run_json="$2"
  local state_file
  state_file="$(init_agent_state "$name")"

  local run_status
  run_status="$(echo "$run_json" | jq -r '.status')"
  local finished_at
  finished_at="$(echo "$run_json" | jq -r '.finished_at')"

  # Compute new streak value
  local current_streak
  current_streak="$(jq '.streak // 0' "$state_file")"
  local new_streak
  case "$run_status" in
    success) new_streak=$(( current_streak + 1 )) ;;
    failed)  new_streak=0 ;;
    *)       new_streak="$current_streak" ;;  # skipped does not affect streak
  esac

  # Compute run count
  local run_count
  run_count="$(jq '.run_count // 0' "$state_file")"
  run_count=$(( run_count + 1 ))

  # Compute next_scheduled from the agent's heartbeat
  local heartbeat="$AGENTS_DIR/$name/HEARTBEAT.md"
  local schedule
  schedule="$(parse_schedule "$heartbeat")"
  local next_scheduled="null"
  if [[ -n "$schedule" ]]; then
    next_scheduled="\"$(compute_next_scheduled "$schedule")\""
  fi

  # Update the state file using jq
  local tmp_file
  tmp_file="$(mktemp)"
  jq \
    --arg last_run "$finished_at" \
    --arg last_status "$run_status" \
    --argjson run_count "$run_count" \
    --argjson streak "$new_streak" \
    --argjson next_scheduled "$next_scheduled" \
    '.last_run = $last_run
     | .last_status = $last_status
     | .run_count = $run_count
     | .streak = $streak
     | .next_scheduled = $next_scheduled' \
    "$state_file" > "$tmp_file"
  mv "$tmp_file" "$state_file"
}

# ---------------------------------------------------------------------------
# 4. Pipeline Processing
# ---------------------------------------------------------------------------

# Parse pipeline definitions from orchestrator/PIPELINES.md.
# Outputs JSON array of pipeline objects.
parse_pipelines_md() {
  local pipelines_file="$ORCHESTRATOR_DIR/PIPELINES.md"

  if [[ ! -f "$pipelines_file" ]]; then
    echo "[]"
    return
  fi

  local result="[]"
  local current_name=""
  local steps="[]"

  while IFS= read -r line; do
    # Detect pipeline header: ## pipeline-name
    if [[ "$line" =~ ^##[[:space:]]+(.+)$ ]]; then
      # Save previous pipeline if any
      if [[ -n "$current_name" ]]; then
        result="$(echo "$result" | jq --arg name "$current_name" --argjson steps "$steps" \
          '. + [{"name": $name, "steps": $steps}]')"
      fi
      current_name="${BASH_REMATCH[1]}"
      steps="[]"
      continue
    fi

    # Detect step lines: "1. agent-name -> produces something"
    if [[ "$line" =~ ^[[:space:]]*([0-9]+)\.[[:space:]]+([a-zA-Z0-9_-]+) ]]; then
      local step_num="${BASH_REMATCH[1]}"
      local agent_name="${BASH_REMATCH[2]}"
      steps="$(echo "$steps" | jq --argjson step "$step_num" --arg agent "$agent_name" \
        '. + [{"step": $step, "agent": $agent}]')"
    fi
  done < "$pipelines_file"

  # Save last pipeline
  if [[ -n "$current_name" ]]; then
    result="$(echo "$result" | jq --arg name "$current_name" --argjson steps "$steps" \
      '. + [{"name": $name, "steps": $steps}]')"
  fi

  echo "$result"
}

# Check if a completed agent triggers any pipeline steps and process them.
process_pipelines() {
  local agent_name="$1"
  local run_json="$2"
  local run_status
  run_status="$(echo "$run_json" | jq -r '.status')"

  # Check the agent's RULES.md for handoff triggers
  local rules_file="$AGENTS_DIR/$agent_name/RULES.md"
  local has_handoff=0
  if [[ -f "$rules_file" ]]; then
    if grep -qi "hand off to orchestrator\|handoff\|trigger" "$rules_file" 2>/dev/null; then
      has_handoff=1
    fi
  fi

  # Read active pipeline instances from state
  local pipelines_state
  pipelines_state="$(cat "$STATE_DIR/pipelines.json")"

  # Check existing active pipelines for this agent as the current step
  local updated=0
  local tmp_file
  tmp_file="$(mktemp)"

  echo "$pipelines_state" | jq -c '.[] | select(.status == "active")' 2>/dev/null | while IFS= read -r pipeline_instance; do
    local pipe_id
    pipe_id="$(echo "$pipeline_instance" | jq -r '.id')"
    local current_step
    current_step="$(echo "$pipeline_instance" | jq -r '.current_step')"
    local step_agent
    step_agent="$(echo "$pipeline_instance" | jq -r --argjson idx "$current_step" \
      '.steps[$idx - 1].agent // empty')"

    if [[ "$step_agent" == "$agent_name" ]]; then
      local step_status="completed"
      if [[ "$run_status" == "failed" ]]; then
        step_status="failed"
      elif [[ "$run_status" == "skipped" ]]; then
        step_status="paused"
      fi

      local now_ts
      now_ts="$(now_iso)"
      local total_steps
      total_steps="$(echo "$pipeline_instance" | jq '.steps | length')"

      # Update the current step's status in state/pipelines.json
      local pipe_status="active"
      local next_step="$current_step"

      if [[ "$step_status" == "completed" ]]; then
        if [[ "$current_step" -ge "$total_steps" ]]; then
          pipe_status="completed"
          emit_event "pipeline_completed" "Pipeline *${pipe_id}* completed successfully." || true
        else
          next_step=$(( current_step + 1 ))
        fi
      elif [[ "$step_status" == "failed" ]]; then
        pipe_status="failed"
        emit_event "pipeline_failed" "Pipeline *${pipe_id}* failed at step ${current_step}." || true
      elif [[ "$step_status" == "paused" ]]; then
        pipe_status="paused"
      fi

      # Update pipelines.json
      local ptmp
      ptmp="$(mktemp)"
      jq --arg pid "$pipe_id" \
         --arg step_status "$step_status" \
         --arg pipe_status "$pipe_status" \
         --argjson current_step "$current_step" \
         --argjson next_step "$next_step" \
         --arg now "$now_ts" \
        'map(
          if .id == $pid then
            .steps[$current_step - 1].status = $step_status
            | .steps[$current_step - 1].finished_at = $now
            | .status = $pipe_status
            | .current_step = $next_step
            | if $next_step > $current_step then
                .steps[$next_step - 1].status = "active"
                | .steps[$next_step - 1].started_at = $now
              else . end
          else . end
        )' "$STATE_DIR/pipelines.json" > "$ptmp"
      mv "$ptmp" "$STATE_DIR/pipelines.json"

      # If the next step is ready, queue that agent for execution
      if [[ "$step_status" == "completed" && "$next_step" -gt "$current_step" ]]; then
        local next_agent
        next_agent="$(echo "$pipeline_instance" | jq -r --argjson idx "$next_step" \
          '.steps[$idx - 1].agent // empty')"
        if [[ -n "$next_agent" ]]; then
          log_info "Pipeline '$pipe_id': advancing to step $next_step — triggering agent '$next_agent'."
          run_single_agent "$next_agent" "pipeline"
        fi
      fi
    fi
  done
}

# Trigger a named pipeline from step 1.
trigger_pipeline() {
  local pipeline_name="$1"

  # Parse pipeline definitions
  local pipelines_defs
  pipelines_defs="$(parse_pipelines_md)"

  # Find the requested pipeline
  local pipeline_def
  pipeline_def="$(echo "$pipelines_defs" | jq -c --arg name "$pipeline_name" \
    '.[] | select(.name == $name)' 2>/dev/null)"

  if [[ -z "$pipeline_def" ]]; then
    log_error "Pipeline '$pipeline_name' not found in orchestrator/PIPELINES.md."
    exit 1
  fi

  local now_ts
  now_ts="$(now_iso)"
  local pipe_id="pipe_$(date -u +%Y%m%d)_$(now_hhmm)_${pipeline_name}"

  # Build steps array with initial statuses
  local steps
  steps="$(echo "$pipeline_def" | jq --arg now "$now_ts" '
    .steps | to_entries | map(
      if .key == 0 then
        .value + {"status": "active", "started_at": $now, "finished_at": null}
      else
        .value + {"status": "pending", "started_at": null, "finished_at": null}
      end
    )
  ')"

  # Create pipeline instance
  local instance
  instance="$(jq -n \
    --arg id "$pipe_id" \
    --arg pipeline "$pipeline_name" \
    --argjson current_step 1 \
    --argjson steps "$steps" \
    --arg started_at "$now_ts" \
    --arg status "active" \
    '{
      id: $id,
      pipeline: $pipeline,
      current_step: $current_step,
      steps: $steps,
      started_at: $started_at,
      status: $status
    }')"

  # Append to pipelines.json
  local tmp_file
  tmp_file="$(mktemp)"
  jq --argjson inst "$instance" '. + [$inst]' "$STATE_DIR/pipelines.json" > "$tmp_file"
  mv "$tmp_file" "$STATE_DIR/pipelines.json"

  log_info "Pipeline '$pipeline_name' triggered as '$pipe_id'. Starting step 1."

  # Execute the first agent in the pipeline
  local first_agent
  first_agent="$(echo "$steps" | jq -r '.[0].agent')"
  if [[ -n "$first_agent" && "$first_agent" != "null" ]]; then
    run_single_agent "$first_agent" "pipeline"
  fi
}

# ---------------------------------------------------------------------------
# 5. Alert Evaluation
# ---------------------------------------------------------------------------

# Get the next alert ID by reading the current max from alerts.json.
next_alert_id() {
  local max_num
  max_num="$(jq '[.[].id | capture("alert_(?<n>[0-9]+)") | .n | tonumber] | max // 0' "$STATE_DIR/alerts.json" 2>/dev/null || echo "0")"
  local next_num=$(( max_num + 1 ))
  printf "alert_%03d" "$next_num"
}

# Check if an active (unresolved) alert already exists for a given agent and type.
alert_exists() {
  local agent="$1"
  local alert_type="$2"
  local count
  count="$(jq --arg agent "$agent" --arg type "$alert_type" \
    '[.[] | select(.agent == $agent and .type == $type and .resolved_at == null)] | length' \
    "$STATE_DIR/alerts.json" 2>/dev/null || echo "0")"
  [[ "$count" -gt 0 ]]
}

# Create a new alert and write it to alerts.json. Also writes a journal entry
# for warning and critical severities.
create_alert() {
  local alert_type="$1"
  local agent="$2"
  local message="$3"
  local severity="${4:-warning}"

  # Skip if a duplicate active alert already exists
  if alert_exists "$agent" "$alert_type"; then
    log_info "Alert already exists for agent='$agent' type='$alert_type' — not creating duplicate."
    return
  fi

  local alert_id
  alert_id="$(next_alert_id)"
  local now_ts
  now_ts="$(now_iso)"

  local alert
  alert="$(jq -n \
    --arg id "$alert_id" \
    --arg type "$alert_type" \
    --arg agent "$agent" \
    --arg message "$message" \
    --arg severity "$severity" \
    --arg created_at "$now_ts" \
    '{
      id: $id,
      type: $type,
      agent: $agent,
      message: $message,
      severity: $severity,
      created_at: $created_at,
      resolved_at: null
    }')"

  # Append to alerts.json
  local tmp_file
  tmp_file="$(mktemp)"
  jq --argjson alert "$alert" '. + [$alert]' "$STATE_DIR/alerts.json" > "$tmp_file"
  mv "$tmp_file" "$STATE_DIR/alerts.json"

  log_info "Alert created: $alert_id ($alert_type) for agent '$agent' — $severity"

  # Emit notification for alert creation
  emit_event "alert_created" "Alert *${alert_id}* (${alert_type}) created for agent *${agent}*: ${message}" || true

  # Write a journal entry for warning/critical alerts
  if [[ "$severity" == "warning" || "$severity" == "critical" ]]; then
    local journal_file="$JOURNAL_DIR/$(today_date)_$(now_hhmm).md"
    # Avoid overwriting an existing journal entry
    if [[ -f "$journal_file" ]]; then
      journal_file="$JOURNAL_DIR/$(today_date)_$(now_hhmm)_alert.md"
    fi

    cat > "$journal_file" <<JOURNAL
# Alert: ${alert_type} — ${agent}

**Severity:** ${severity}
**Message:** ${message}

## Details
Alert detected during runner evaluation at ${now_ts}.
Agent: ${agent}, Type: ${alert_type}.

## Suggested Action
Review the agent's recent runs and state in state/agents/${agent}.json.
Check outputs/ and journal/ for recent activity from this agent.
JOURNAL
  fi
}

# Escalate alerts that have been unresolved for more than 7 days.
escalate_stale_alerts() {
  local now_epoch
  now_epoch="$(now_epoch)"
  local seven_days=$(( 7 * 24 * 3600 ))

  # Find warning alerts for overdue/kpi_decline that are older than 7 days
  local stale_alerts
  stale_alerts="$(jq -c '.[] | select(
    .resolved_at == null
    and .severity == "warning"
    and (.type == "overdue" or .type == "kpi_decline")
  )' "$STATE_DIR/alerts.json" 2>/dev/null)"

  echo "$stale_alerts" | while IFS= read -r alert; do
    [[ -z "$alert" ]] && continue
    local created_at
    created_at="$(echo "$alert" | jq -r '.created_at')"
    local created_epoch
    created_epoch="$(iso_to_epoch "$created_at")"
    local age=$(( now_epoch - created_epoch ))

    if [[ $age -ge $seven_days ]]; then
      local alert_id
      alert_id="$(echo "$alert" | jq -r '.id')"
      log_info "Escalating alert '$alert_id' from warning to critical (unresolved for >7 days)."
      local tmp_file
      tmp_file="$(mktemp)"
      jq --arg aid "$alert_id" \
        'map(if .id == $aid then .severity = "critical" else . end)' \
        "$STATE_DIR/alerts.json" > "$tmp_file"
      mv "$tmp_file" "$STATE_DIR/alerts.json"
    fi
  done
}

# Run all alert evaluations.
evaluate_alerts() {
  log_info "Evaluating alerts..."

  # 1. Check latest runs for failures
  local failed_runs
  failed_runs="$(jq -c '[.[-20:] | .[] | select(.status == "failed")]' "$STATE_DIR/runs.json" 2>/dev/null || echo "[]")"
  echo "$failed_runs" | jq -c '.[]' 2>/dev/null | while IFS= read -r run; do
    [[ -z "$run" ]] && continue
    local agent
    agent="$(echo "$run" | jq -r '.agent')"
    local notes
    notes="$(echo "$run" | jq -r '.notes // "Run failed"')"
    create_alert "run_failed" "$agent" "Agent run failed: $notes"
  done

  # 2. Check for overdue agents
  local now_epoch
  now_epoch="$(now_epoch)"
  for state_file in "$STATE_DIR"/agents/*.json; do
    [[ ! -f "$state_file" ]] && continue
    local agent_name
    agent_name="$(basename "$state_file" .json)"
    local next_scheduled
    next_scheduled="$(jq -r '.next_scheduled // empty' "$state_file" 2>/dev/null || true)"

    if [[ -n "$next_scheduled" && "$next_scheduled" != "null" ]]; then
      local next_epoch
      next_epoch="$(iso_to_epoch "$next_scheduled")"

      # Get the agent's interval to determine "more than 1 full cycle"
      local heartbeat="$AGENTS_DIR/$agent_name/HEARTBEAT.md"
      local schedule
      schedule="$(parse_schedule "$heartbeat" 2>/dev/null || echo "")"
      local interval=86400  # default 1 day

      if [[ "$schedule" =~ [Ee]very[[:space:]]+([0-9]+)[[:space:]]+hours? ]]; then
        interval=$(( ${BASH_REMATCH[1]} * 3600 ))
      elif [[ "$schedule" =~ ^[Ww]eekly ]]; then
        interval=$(( 7 * 86400 ))
      fi

      # Overdue if current time > next_scheduled + 1 full interval
      local overdue_threshold=$(( next_epoch + interval ))
      if [[ $now_epoch -gt $overdue_threshold ]]; then
        create_alert "overdue" "$agent_name" "Agent has missed more than 1 scheduled cycle."
      fi
    fi
  done

  # 3. Check for KPI decline (2+ consecutive declining snapshots)
  for state_file in "$STATE_DIR"/agents/*.json; do
    [[ ! -f "$state_file" ]] && continue
    local agent_name
    agent_name="$(basename "$state_file" .json)"
    local snapshot_count
    snapshot_count="$(jq '.kpi_snapshots | length' "$state_file" 2>/dev/null || echo "0")"

    if [[ "$snapshot_count" -ge 3 ]]; then
      # Check if any metric has declined for the last 3 snapshots
      local has_decline
      has_decline="$(jq '
        .kpi_snapshots[-3:] as $snaps |
        if ($snaps | length) < 3 then false
        else
          [$snaps[0].metrics // {} | keys[]] |
          any(. as $k |
            ($snaps[0].metrics[$k] // 0) as $v0 |
            ($snaps[1].metrics[$k] // 0) as $v1 |
            ($snaps[2].metrics[$k] // 0) as $v2 |
            ($v1 < $v0) and ($v2 < $v1)
          )
        end
      ' "$state_file" 2>/dev/null || echo "false")"

      if [[ "$has_decline" == "true" ]]; then
        create_alert "kpi_decline" "$agent_name" "KPI declining for 3 consecutive snapshots."
      fi
    fi
  done

  # 4. Check for stuck pipelines (active/paused steps older than 48 hours)
  local forty_eight_hours=$(( 48 * 3600 ))
  jq -c '.[] | select(.status == "active" or .status == "paused")' "$STATE_DIR/pipelines.json" 2>/dev/null | \
  while IFS= read -r pipeline; do
    [[ -z "$pipeline" ]] && continue
    local pipe_id
    pipe_id="$(echo "$pipeline" | jq -r '.id')"
    local pipe_name
    pipe_name="$(echo "$pipeline" | jq -r '.pipeline')"

    echo "$pipeline" | jq -c '.steps[] | select(.status == "active" or .status == "paused")' 2>/dev/null | \
    while IFS= read -r step; do
      [[ -z "$step" ]] && continue
      local step_started
      step_started="$(echo "$step" | jq -r '.started_at // empty')"
      if [[ -n "$step_started" ]]; then
        local step_epoch
        step_epoch="$(iso_to_epoch "$step_started")"
        local age=$(( now_epoch - step_epoch ))
        if [[ $age -ge $forty_eight_hours ]]; then
          local step_agent
          step_agent="$(echo "$step" | jq -r '.agent')"
          create_alert "pipeline_stuck" "$step_agent" \
            "Pipeline '$pipe_name' step stuck for >48h (agent: $step_agent)." \
            "critical"
        fi
      fi
    done
  done

  # 5. Escalate stale alerts
  escalate_stale_alerts
}

# Resolve an alert by ID.
resolve_alert() {
  local alert_id="$1"
  local now_ts
  now_ts="$(now_iso)"

  # Check the alert exists
  local exists
  exists="$(jq --arg aid "$alert_id" '[.[] | select(.id == $aid)] | length' "$STATE_DIR/alerts.json" 2>/dev/null || echo "0")"
  if [[ "$exists" -eq 0 ]]; then
    log_error "Alert '$alert_id' not found."
    exit 1
  fi

  local tmp_file
  tmp_file="$(mktemp)"
  jq --arg aid "$alert_id" --arg now "$now_ts" \
    'map(if .id == $aid then .resolved_at = $now else . end)' \
    "$STATE_DIR/alerts.json" > "$tmp_file"
  mv "$tmp_file" "$STATE_DIR/alerts.json"

  log_info "Alert '$alert_id' resolved at $now_ts."

  # Emit notification for alert resolution
  emit_event "alert_resolved" "Alert *${alert_id}* has been resolved." || true
}

# List all active (unresolved) alerts.
list_alerts() {
  local active
  active="$(jq '[.[] | select(.resolved_at == null)]' "$STATE_DIR/alerts.json" 2>/dev/null || echo "[]")"

  local count
  count="$(echo "$active" | jq 'length')"
  if [[ "$count" -eq 0 ]]; then
    echo "No active alerts."
    return
  fi

  echo "Active Alerts ($count):"
  echo "---"
  echo "$active" | jq -r '.[] | "[\(.severity | ascii_upcase)] \(.id) — \(.type) — \(.agent): \(.message) (created: \(.created_at))"'
}

# ---------------------------------------------------------------------------
# 6. Dashboard Generation
# ---------------------------------------------------------------------------

# Regenerate STATUS.md from all state data.
generate_dashboard() {
  log_info "Generating STATUS.md..."

  local now_ts
  now_ts="$(date -u +"%Y-%m-%d %H:%M UTC")"

  {
    echo "# System Status"
    echo ""
    echo "> Last updated: $now_ts"
    echo ""

    # --- Agent Status ---
    echo "## Agent Status"
    echo ""

    local has_agents=0
    local agent_rows=""

    for state_file in "$STATE_DIR"/agents/*.json; do
      [[ ! -f "$state_file" ]] && continue
      local name
      name="$(basename "$state_file" .json)"

      # Only include agents that have at least one run
      local run_count
      run_count="$(jq '.run_count // 0' "$state_file" 2>/dev/null || echo "0")"
      [[ "$run_count" -eq 0 ]] && continue

      has_agents=1
      local last_run
      last_run="$(jq -r '.last_run // "—"' "$state_file" 2>/dev/null)"
      local last_status
      last_status="$(jq -r '.last_status // "—"' "$state_file" 2>/dev/null)"
      local streak
      streak="$(jq -r '.streak // 0' "$state_file" 2>/dev/null)"
      local next_scheduled
      next_scheduled="$(jq -r '.next_scheduled // "—"' "$state_file" 2>/dev/null)"

      # Format timestamps for display (trim seconds)
      local display_last_run="$last_run"
      if [[ "$last_run" != "—" && "$last_run" != "null" ]]; then
        display_last_run="$(echo "$last_run" | sed 's/T/ /;s/:..Z$//')"
      fi
      local display_next="$next_scheduled"
      if [[ "$next_scheduled" != "—" && "$next_scheduled" != "null" ]]; then
        display_next="$(echo "$next_scheduled" | sed 's/T/ /;s/:..Z$//')"
      fi

      agent_rows="${agent_rows}| ${name} | ${display_last_run} | ${last_status} | ${streak} | ${display_next} |
"
    done

    if [[ $has_agents -eq 1 ]]; then
      echo "| Agent | Last Run | Status | Streak | Next Scheduled |"
      echo "|-------|----------|--------|--------|----------------|"
      echo -n "$agent_rows"
    else
      echo "_No data yet._"
    fi
    echo ""

    # --- Active Pipelines ---
    echo "## Active Pipelines"
    echo ""

    local active_pipelines
    active_pipelines="$(jq -c '[.[] | select(.status == "active" or .status == "paused")]' \
      "$STATE_DIR/pipelines.json" 2>/dev/null || echo "[]")"
    local pipe_count
    pipe_count="$(echo "$active_pipelines" | jq 'length')"

    if [[ "$pipe_count" -gt 0 ]]; then
      echo "| Pipeline | Current Step | Status | Started |"
      echo "|----------|-------------|--------|---------|"
      echo "$active_pipelines" | jq -r '.[] |
        .pipeline as $name |
        .current_step as $cs |
        .steps as $steps |
        .status as $status |
        (.started_at | split("T") | .[0] + " " + (.[1] | split("Z") | .[0] | split(":") | .[0:2] | join(":"))) as $started |
        ($steps[$cs - 1].agent // "unknown") as $agent |
        ($steps | length) as $total |
        "| \($name) | \($agent) (step \($cs)/\($total)) | \($status) | \($started) |"
      '
    else
      echo "_No data yet._"
    fi
    echo ""

    # --- Alerts ---
    echo "## Alerts"
    echo ""

    local active_alerts
    active_alerts="$(jq -c '[.[] | select(.resolved_at == null)]' \
      "$STATE_DIR/alerts.json" 2>/dev/null || echo "[]")"
    local alert_count
    alert_count="$(echo "$active_alerts" | jq 'length')"

    if [[ "$alert_count" -gt 0 ]]; then
      echo "| ID | Type | Agent | Severity | Message | Created |"
      echo "|----|------|-------|----------|---------|---------|"
      echo "$active_alerts" | jq -r '.[] |
        (.created_at | split("T") | .[0]) as $created |
        "| \(.id) | \(.type) | \(.agent) | \(.severity) | \(.message) | \($created) |"
      '
    else
      echo "_No data yet._"
    fi
    echo ""

    # --- KPI Trends ---
    echo "## KPI Trends (Last 4 Snapshots)"
    echo ""

    local has_kpis=0
    for state_file in "$STATE_DIR"/agents/*.json; do
      [[ ! -f "$state_file" ]] && continue
      local name
      name="$(basename "$state_file" .json)"

      local snapshot_count
      snapshot_count="$(jq '.kpi_snapshots | length' "$state_file" 2>/dev/null || echo "0")"
      [[ "$snapshot_count" -eq 0 ]] && continue

      has_kpis=1
      echo "### $name"

      # Get metric names from the most recent snapshot
      local metric_names
      metric_names="$(jq -r '.kpi_snapshots[-1].metrics // {} | keys[]' "$state_file" 2>/dev/null || true)"

      if [[ -z "$metric_names" ]]; then
        echo "_No metrics recorded._"
        echo ""
        continue
      fi

      # Build header row
      local header="| Date |"
      local separator="|------|"
      while IFS= read -r metric; do
        # Format metric name: replace underscores with spaces, title case
        local display_name
        display_name="$(echo "$metric" | sed 's/_/ /g' | awk '{for(i=1;i<=NF;i++) $i=toupper(substr($i,1,1)) substr($i,2)}1')"
        header="$header $display_name |"
        separator="$separator----|"
      done <<< "$metric_names"

      echo "$header"
      echo "$separator"

      # Print last 4 snapshots
      jq -r --argjson n 4 '
        .kpi_snapshots[-([$n, (.kpi_snapshots | length)] | min):] |
        reverse | .[] |
        .date as $date |
        .metrics as $m |
        "| \($date) | " + ([$m | to_entries[] | .value | tostring] | join(" | ")) + " |"
      ' "$state_file" 2>/dev/null || true

      echo ""
    done

    if [[ $has_kpis -eq 0 ]]; then
      echo "_No data yet._"
      echo ""
    fi

  } > "$STATUS_FILE"

  log_info "STATUS.md generated at $STATUS_FILE"
}

# ---------------------------------------------------------------------------
# Orchestration: Run a single agent end-to-end
# ---------------------------------------------------------------------------

# Run a single agent: execute, update state, process pipelines.
run_single_agent() {
  local name="$1"
  local triggered_by="${2:-schedule}"

  # Verify agent exists
  if [[ ! -d "$AGENTS_DIR/$name" ]]; then
    log_error "Agent directory not found: $AGENTS_DIR/$name"
    return 1
  fi

  # Execute the agent
  local run_result
  run_result="$(execute_agent "$name" "$triggered_by")" || true

  # Validate we got valid JSON back
  if ! echo "$run_result" | jq empty 2>/dev/null; then
    log_error "Agent '$name' produced invalid run result. Creating a failed entry."
    run_result="$(jq -n \
      --arg id "run_$(date -u +%Y%m%d)_$(now_hhmm)_${name}" \
      --arg agent "$name" \
      --arg triggered_by "$triggered_by" \
      --arg started_at "$(now_iso)" \
      --arg finished_at "$(now_iso)" \
      '{
        id: $id,
        agent: $agent,
        skill: null,
        triggered_by: $triggered_by,
        started_at: $started_at,
        finished_at: $finished_at,
        status: "failed",
        outputs: [],
        triggered_pipelines: [],
        notes: "Runner failed to parse agent output."
      }')"
  fi

  # Update state
  append_run_entry "$run_result"
  update_agent_state "$name" "$run_result"

  # Process pipelines
  process_pipelines "$name" "$run_result"

  local status
  status="$(echo "$run_result" | jq -r '.status')"
  log_info "Agent '$name' completed with status: $status"

  # Emit notification events based on run status
  case "$status" in
    success)
      emit_event "run_completed" "Agent *${name}* completed successfully." || true
      ;;
    failed)
      local fail_notes
      fail_notes="$(echo "$run_result" | jq -r '.notes // "No details"')"
      emit_event "run_failed" "Agent *${name}* failed: ${fail_notes}" || true
      ;;
  esac
}

# ---------------------------------------------------------------------------
# CLI Entry Point
# ---------------------------------------------------------------------------

usage() {
  cat <<USAGE
Usage: $(basename "$0") <command> [arguments]

Commands:
  run                       Check schedules and run all due agents
  run <agent-name>          Force-run a specific agent
  status                    Print STATUS.md to stdout
  pipeline <name>           Trigger a named pipeline from step 1
  alerts                    List all active (unresolved) alerts
  alerts resolve <id>       Resolve an alert by ID

Environment:
  ROOT_DIR = $ROOT_DIR
USAGE
}

main() {
  if [[ $# -lt 1 ]]; then
    usage
    exit 1
  fi

  local command="$1"
  shift

  # Always initialize state directories
  init_state

  case "$command" in
    run)
      if [[ $# -ge 1 ]]; then
        # Force-run a specific agent
        local agent_name="$1"
        log_info "Force-running agent '$agent_name'..."
        run_single_agent "$agent_name" "manual"
        evaluate_alerts
        generate_dashboard
      else
        # Check schedules and run all due agents
        log_info "Checking schedules for due agents..."
        local due_agents
        due_agents="$(get_due_agents)"

        if [[ -z "$due_agents" ]]; then
          log_info "No agents are due to run."
        else
          while IFS= read -r agent_name; do
            [[ -z "$agent_name" ]] && continue
            run_single_agent "$agent_name" "schedule"
          done <<< "$due_agents"
        fi

        evaluate_alerts
        generate_dashboard
      fi
      ;;

    status)
      if [[ ! -f "$STATUS_FILE" ]]; then
        generate_dashboard
      fi
      cat "$STATUS_FILE"
      ;;

    pipeline)
      if [[ $# -lt 1 ]]; then
        log_error "Usage: $(basename "$0") pipeline <name>"
        exit 1
      fi
      trigger_pipeline "$1"
      evaluate_alerts
      generate_dashboard
      ;;

    alerts)
      if [[ $# -ge 1 && "$1" == "resolve" ]]; then
        if [[ $# -lt 2 ]]; then
          log_error "Usage: $(basename "$0") alerts resolve <id>"
          exit 1
        fi
        resolve_alert "$2"
        generate_dashboard
      else
        list_alerts
      fi
      ;;

    help|--help|-h)
      usage
      ;;

    *)
      log_error "Unknown command: $command"
      usage
      exit 1
      ;;
  esac
}

main "$@"
