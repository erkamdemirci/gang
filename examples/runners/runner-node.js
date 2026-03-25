#!/usr/bin/env node

// =============================================================================
// runner-node.js — Example Node.js Runner for Markdown-Only Agent Orchestration
// =============================================================================
//
// An example implementation of the runner spec (RUNNER_SPEC.md). This script
// automates agent scheduling, execution, state tracking, pipeline processing,
// alert evaluation, and dashboard generation.
//
// Usage:
//   node runner-node.js run                    # check schedules, run due agents
//   node runner-node.js run {agent-name}       # force-run specific agent
//   node runner-node.js status                 # print STATUS.md
//   node runner-node.js pipeline {name}        # trigger pipeline from step 1
//   node runner-node.js alerts                 # list active alerts
//   node runner-node.js alerts resolve {id}    # resolve an alert
//
// Requirements:
//   - Node.js 18+ (no npm dependencies — uses only built-in modules)
//   - Claude Code CLI (`claude`) available on PATH
//
// State directory (state/) is created automatically on first run.
// =============================================================================

const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

const ROOT_DIR = path.resolve(__dirname, '..', '..');
const AGENTS_DIR = path.join(ROOT_DIR, 'agents');
const STATE_DIR = path.join(ROOT_DIR, 'state');
const STATE_AGENTS_DIR = path.join(STATE_DIR, 'agents');
const JOURNAL_DIR = path.join(ROOT_DIR, 'journal');
const OUTPUTS_DIR = path.join(ROOT_DIR, 'outputs');
const ORCHESTRATOR_DIR = path.join(ROOT_DIR, 'orchestrator');

const RUNS_FILE = path.join(STATE_DIR, 'runs.json');
const ALERTS_FILE = path.join(STATE_DIR, 'alerts.json');
const PIPELINES_FILE = path.join(STATE_DIR, 'pipelines.json');
const STATUS_FILE = path.join(ROOT_DIR, 'STATUS.md');

const AGENT_TIMEOUT_MS = 5 * 60 * 1000; // 5 minutes
const SKIP_DIRS = new Set(['standard-agent']);

// ---------------------------------------------------------------------------
// Utility helpers
// ---------------------------------------------------------------------------

function now() {
  return new Date().toISOString();
}

function todayDate() {
  return new Date().toISOString().slice(0, 10);
}

function timestampTag() {
  const d = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}_${pad(d.getHours())}${pad(d.getMinutes())}`;
}

function formatDateShort(iso) {
  if (!iso) return '—';
  return iso.replace('T', ' ').slice(0, 16);
}

function ensureDir(dir) {
  if (!fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }
}

function readJsonSafe(filePath, fallback) {
  try {
    if (!fs.existsSync(filePath)) return fallback;
    const raw = fs.readFileSync(filePath, 'utf-8').trim();
    if (!raw) return fallback;
    const parsed = JSON.parse(raw);
    // Handle case where state files are empty arrays when we expect an object
    if (Array.isArray(parsed) && !Array.isArray(fallback)) return fallback;
    if (!Array.isArray(parsed) && Array.isArray(fallback)) return fallback;
    return parsed;
  } catch {
    return fallback;
  }
}

function writeJson(filePath, data) {
  ensureDir(path.dirname(filePath));
  fs.writeFileSync(filePath, JSON.stringify(data, null, 2) + '\n', 'utf-8');
}

function readFileSafe(filePath) {
  try {
    return fs.readFileSync(filePath, 'utf-8');
  } catch {
    return '';
  }
}

function log(msg) {
  console.log(`[runner] ${msg}`);
}

function warn(msg) {
  console.error(`[runner:warn] ${msg}`);
}

// ---------------------------------------------------------------------------
// 7. Notifications — Optional Telegram notifications (fire-and-forget)
// ---------------------------------------------------------------------------

const CONFIG_FILE = path.join(ROOT_DIR, 'config.json');

/**
 * Load config.json. Returns empty object if missing or invalid.
 */
function loadConfig() {
  try {
    if (!fs.existsSync(CONFIG_FILE)) return {};
    const raw = fs.readFileSync(CONFIG_FILE, 'utf-8').trim();
    return raw ? JSON.parse(raw) : {};
  } catch {
    return {};
  }
}

/**
 * Send a message via Telegram Bot API using built-in https module.
 */
function sendTelegram(botToken, chatId, message) {
  return new Promise((resolve) => {
    const https = require('https');
    const payload = JSON.stringify({
      chat_id: chatId,
      text: message,
      parse_mode: 'Markdown',
    });

    const req = https.request(
      {
        hostname: 'api.telegram.org',
        path: `/bot${botToken}/sendMessage`,
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Content-Length': Buffer.byteLength(payload),
        },
        timeout: 10000,
      },
      () => resolve()
    );

    req.on('error', () => resolve()); // fire-and-forget
    req.on('timeout', () => { req.destroy(); resolve(); });
    req.write(payload);
    req.end();
  });
}

/**
 * Emit a notification event. Checks config, quiet hours, and event filters.
 * Never blocks the runner — all errors are caught and logged.
 */
async function emitEvent(eventName, message) {
  try {
    const config = loadConfig();
    const tg = (config.notifications || {}).telegram || {};

    if (!tg.enabled) return;

    const events = tg.events || [];
    if (!events.includes(eventName)) return;

    // Check quiet hours
    const quiet = tg.quiet_hours || {};
    const quietStart = quiet.start;
    const quietEnd = quiet.end;

    if (quietStart !== undefined && quietEnd !== undefined) {
      const currentHour = new Date().getUTCHours();
      let inQuiet = false;
      if (quietStart <= quietEnd) {
        inQuiet = currentHour >= quietStart && currentHour < quietEnd;
      } else {
        inQuiet = currentHour >= quietStart || currentHour < quietEnd;
      }

      if (inQuiet) {
        const exceptEvents = quiet.except || [];
        if (!exceptEvents.includes(eventName)) return;
      }
    }

    const botToken = tg.bot_token || '';
    const chatId = tg.chat_id || '';

    if (botToken && chatId) {
      await sendTelegram(botToken, chatId, message);
      log(`Notification sent for event '${eventName}'.`);
    }
  } catch (err) {
    warn(`Notification failed for '${eventName}': ${err.message}`);
  }
}

// ---------------------------------------------------------------------------
// 1. Schedule Check — Simple cron / human-readable schedule parser
// ---------------------------------------------------------------------------

/**
 * Parse a 5-field cron expression and determine if it matches the given date.
 * Fields: minute hour day-of-month month day-of-week
 * Supports: numbers, '*', and comma-separated values. No ranges or steps.
 */
function cronMatchesNow(cronExpr, date) {
  const parts = cronExpr.trim().split(/\s+/);
  if (parts.length !== 5) return false;

  const fields = [
    date.getMinutes(),     // minute
    date.getHours(),       // hour
    date.getDate(),        // day of month
    date.getMonth() + 1,   // month (1-12)
    date.getDay(),          // day of week (0=Sun)
  ];

  for (let i = 0; i < 5; i++) {
    if (parts[i] === '*') continue;
    const allowed = parts[i].split(',').map(Number);
    if (!allowed.includes(fields[i])) return false;
  }
  return true;
}

/**
 * Compute the next occurrence of a cron expression after a given date.
 * Simple brute-force approach: step forward by 1 minute up to 8 days.
 */
function nextCronOccurrence(cronExpr, afterDate) {
  const d = new Date(afterDate);
  d.setSeconds(0, 0);
  d.setMinutes(d.getMinutes() + 1);
  const limit = 8 * 24 * 60; // 8 days of minutes
  for (let i = 0; i < limit; i++) {
    if (cronMatchesNow(cronExpr, d)) return d.toISOString();
    d.setMinutes(d.getMinutes() + 1);
  }
  return null;
}

/**
 * Parse a schedule string from HEARTBEAT.md.
 * Returns { type, cron?, intervalHours?, dayOfWeek? } or null if unparseable.
 */
function parseSchedule(text) {
  if (!text) return null;

  // Look for cron expression
  const cronMatch = text.match(/cron:\s*(.+)/i);
  if (cronMatch) {
    return { type: 'cron', cron: cronMatch[1].trim() };
  }

  // Human-readable patterns
  const lower = text.toLowerCase().trim();

  if (/every\s+(\d+)\s+hours?/i.test(lower)) {
    const hours = parseInt(lower.match(/every\s+(\d+)\s+hours?/i)[1], 10);
    return { type: 'interval', intervalHours: hours };
  }

  if (/\bdaily\b/.test(lower)) {
    // Default: daily at 09:00
    return { type: 'cron', cron: '0 9 * * *' };
  }

  if (/\bweekly\b/.test(lower)) {
    // Try to extract day of week
    const dayMap = { sunday: 0, monday: 1, tuesday: 2, wednesday: 3, thursday: 4, friday: 5, saturday: 6 };
    let dow = 1; // default Monday
    for (const [name, num] of Object.entries(dayMap)) {
      if (lower.includes(name)) { dow = num; break; }
    }
    return { type: 'cron', cron: `0 9 * * ${dow}` };
  }

  return null;
}

/**
 * Extract the schedule string from a HEARTBEAT.md file's ## Schedule section.
 */
function extractScheduleFromHeartbeat(heartbeatContent) {
  const lines = heartbeatContent.split('\n');
  let inSchedule = false;
  const scheduleLines = [];

  for (const line of lines) {
    if (/^##\s+Schedule/i.test(line)) {
      inSchedule = true;
      continue;
    }
    if (inSchedule && /^##\s+/.test(line)) break; // next section
    if (inSchedule) {
      const trimmed = line.trim();
      if (trimmed) scheduleLines.push(trimmed);
    }
  }

  return scheduleLines.join(' ');
}

/**
 * Determine if an agent is due to run based on its schedule and last run time.
 */
function isAgentDue(schedule, lastRun) {
  if (!lastRun) return true;

  const nowDate = new Date();
  const lastRunDate = new Date(lastRun);

  if (schedule.type === 'cron') {
    // Agent is due if we've passed the next scheduled occurrence after last_run
    const next = nextCronOccurrence(schedule.cron, lastRunDate);
    if (!next) return false;
    return nowDate >= new Date(next);
  }

  if (schedule.type === 'interval') {
    const elapsedMs = nowDate - lastRunDate;
    const intervalMs = schedule.intervalHours * 60 * 60 * 1000;
    return elapsedMs >= intervalMs;
  }

  return false;
}

/**
 * Compute the next scheduled time for an agent.
 */
function computeNextScheduled(schedule) {
  if (!schedule) return null;
  const d = new Date();

  if (schedule.type === 'cron') {
    return nextCronOccurrence(schedule.cron, d);
  }

  if (schedule.type === 'interval') {
    return new Date(d.getTime() + schedule.intervalHours * 60 * 60 * 1000).toISOString();
  }

  return null;
}

/**
 * List all agent directories (excluding templates).
 */
function listAgents() {
  if (!fs.existsSync(AGENTS_DIR)) return [];
  return fs.readdirSync(AGENTS_DIR).filter((name) => {
    if (SKIP_DIRS.has(name)) return false;
    const agentDir = path.join(AGENTS_DIR, name);
    if (!fs.statSync(agentDir).isDirectory()) return false;
    // Must have HEARTBEAT.md to be a valid agent
    return fs.existsSync(path.join(agentDir, 'HEARTBEAT.md'));
  });
}

/**
 * Perform schedule check and return list of due agents with metadata.
 */
function checkSchedules() {
  const agents = listAgents();
  const due = [];

  for (const name of agents) {
    const heartbeat = readFileSafe(path.join(AGENTS_DIR, name, 'HEARTBEAT.md'));
    const scheduleStr = extractScheduleFromHeartbeat(heartbeat);
    const schedule = parseSchedule(scheduleStr);

    if (!schedule) {
      warn(`Agent "${name}": no parseable schedule in HEARTBEAT.md — skipping.`);
      continue;
    }

    const agentState = readJsonSafe(path.join(STATE_AGENTS_DIR, `${name}.json`), {});
    const lastRun = agentState.last_run || null;

    if (isAgentDue(schedule, lastRun)) {
      const overdueMs = lastRun
        ? Date.now() - new Date(lastRun).getTime()
        : Infinity;
      due.push({ name, schedule, lastRun, overdueMs });
    }
  }

  // Sort: overdue agents first (most overdue first), then alphabetically
  due.sort((a, b) => b.overdueMs - a.overdueMs);
  return due;
}

// ---------------------------------------------------------------------------
// 2. Agent Execution — invoke claude -p CLI
// ---------------------------------------------------------------------------

/**
 * Build the prompt for an agent cycle execution.
 */
function buildAgentPrompt(agentName) {
  const today = todayDate();
  return `Run the ${agentName} agent cycle.

Follow the steps in agents/${agentName}/HEARTBEAT.md exactly:
1. Read Context — read recent journal/ entries and knowledge/ files
2. Assess State — determine current status and most valuable action
3. Execute Skill — run the appropriate skill from agents/${agentName}/skills/
4. Log to Journal — write a journal entry to journal/

Additional context:
- Agent definition: agents/${agentName}/AGENT.md
- Agent rules: agents/${agentName}/RULES.md
- Agent memory: agents/${agentName}/MEMORY.md
- Output directory: outputs/
- Journal directory: journal/
- Today's date: ${today}`;
}

/**
 * Execute an agent by invoking `claude -p` with the constructed prompt.
 * Returns { status, outputs, notes, skill }.
 */
async function executeAgent(agentName) {
  const prompt = buildAgentPrompt(agentName);

  // Snapshot outputs and journal before execution to detect new files
  const outputsBefore = new Set(
    fs.existsSync(OUTPUTS_DIR)
      ? fs.readdirSync(OUTPUTS_DIR)
      : []
  );
  const journalBefore = new Set(
    fs.existsSync(JOURNAL_DIR)
      ? fs.readdirSync(JOURNAL_DIR)
      : []
  );

  return new Promise((resolve) => {
    let stdout = '';
    let stderr = '';
    let timedOut = false;

    const child = spawn('claude', ['-p', prompt], {
      cwd: ROOT_DIR,
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env },
    });

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGTERM');
    }, AGENT_TIMEOUT_MS);

    child.stdout.on('data', (data) => { stdout += data.toString(); });
    child.stderr.on('data', (data) => { stderr += data.toString(); });

    child.on('close', (code) => {
      clearTimeout(timer);

      if (timedOut) {
        resolve({
          status: 'failed',
          outputs: [],
          notes: 'Execution timed out after 5 minutes.',
          skill: null,
        });
        return;
      }

      // Detect new output files
      const newOutputs = [];
      if (fs.existsSync(OUTPUTS_DIR)) {
        for (const f of fs.readdirSync(OUTPUTS_DIR)) {
          if (!outputsBefore.has(f)) {
            newOutputs.push(`outputs/${f}`);
          }
        }
      }
      if (fs.existsSync(JOURNAL_DIR)) {
        for (const f of fs.readdirSync(JOURNAL_DIR)) {
          if (!journalBefore.has(f)) {
            newOutputs.push(`journal/${f}`);
          }
        }
      }

      // Determine status
      let status;
      if (code !== 0) {
        status = 'failed';
      } else if (newOutputs.length === 0 && stdout.toLowerCase().includes('no action needed')) {
        status = 'skipped';
      } else {
        status = 'success';
      }

      // Try to extract skill name from output
      let skill = null;
      const skillMatch = stdout.match(/(?:running|executing|using)\s+(?:the\s+)?(\w+)\s+skill/i);
      if (skillMatch) skill = skillMatch[1].toLowerCase();

      // Build notes from first meaningful line of output
      const noteLines = stdout.split('\n').filter((l) => l.trim()).slice(0, 2);
      const notes = noteLines.join(' ').slice(0, 200) || (stderr ? stderr.slice(0, 200) : null);

      resolve({ status, outputs: newOutputs, notes, skill });
    });

    child.on('error', (err) => {
      clearTimeout(timer);
      resolve({
        status: 'failed',
        outputs: [],
        notes: `Spawn error: ${err.message}`,
        skill: null,
      });
    });
  });
}

// ---------------------------------------------------------------------------
// 3. State Update
// ---------------------------------------------------------------------------

/**
 * Create a run entry and append it to state/runs.json.
 */
function recordRun(agentName, triggeredBy, startedAt, result, triggeredPipelines) {
  const tag = timestampTag();
  const entry = {
    id: `run_${tag}_${agentName}`,
    agent: agentName,
    skill: result.skill || null,
    triggered_by: triggeredBy,
    started_at: startedAt,
    finished_at: now(),
    status: result.status,
    outputs: result.outputs,
    triggered_pipelines: triggeredPipelines || [],
    notes: result.notes || null,
  };

  const runs = readJsonSafe(RUNS_FILE, []);
  runs.push(entry);
  writeJson(RUNS_FILE, runs);

  return entry;
}

/**
 * Update per-agent state file after a run.
 */
function updateAgentState(agentName, runEntry, schedule) {
  const stateFile = path.join(STATE_AGENTS_DIR, `${agentName}.json`);
  const state = readJsonSafe(stateFile, {
    last_run: null,
    last_status: null,
    run_count: 0,
    streak: 0,
    kpi_snapshots: [],
    next_scheduled: null,
  });

  state.last_run = runEntry.finished_at;
  state.last_status = runEntry.status;
  state.run_count = (state.run_count || 0) + 1;

  if (runEntry.status === 'success') {
    state.streak = (state.streak || 0) + 1;
  } else if (runEntry.status === 'failed') {
    state.streak = 0;
  }
  // 'skipped' does not affect streak

  state.next_scheduled = schedule ? computeNextScheduled(schedule) : null;

  // Keep kpi_snapshots array bounded (rolling window of 12)
  if (!Array.isArray(state.kpi_snapshots)) state.kpi_snapshots = [];
  if (state.kpi_snapshots.length > 12) {
    state.kpi_snapshots = state.kpi_snapshots.slice(-12);
  }

  writeJson(stateFile, state);
  return state;
}

// ---------------------------------------------------------------------------
// 4. Pipeline Processing
// ---------------------------------------------------------------------------

/**
 * Parse orchestrator/PIPELINES.md into structured pipeline definitions.
 * Returns { name: string, steps: [{ step, agent, description }] }[]
 */
function parsePipelines() {
  const content = readFileSafe(path.join(ORCHESTRATOR_DIR, 'PIPELINES.md'));
  if (!content) return [];

  const pipelines = [];
  let current = null;

  for (const line of content.split('\n')) {
    const headerMatch = line.match(/^##\s+(.+)/);
    if (headerMatch) {
      if (current) pipelines.push(current);
      current = { name: headerMatch[1].trim(), steps: [] };
      continue;
    }

    if (current) {
      // Match: "1. podcast → produces episode plan" or "1. podcast — does X"
      const stepMatch = line.match(/^\s*(\d+)\.\s+(\S+)\s*[→\-—]+\s*(.*)/);
      if (stepMatch) {
        current.steps.push({
          step: parseInt(stepMatch[1], 10),
          agent: stepMatch[2].trim(),
          description: stepMatch[3].trim(),
        });
      }
    }
  }
  if (current) pipelines.push(current);
  return pipelines;
}

/**
 * After an agent completes, check for pipeline triggers and advance pipelines.
 * Returns list of triggered pipeline names.
 */
function processPipelines(agentName, runEntry) {
  const pipelineDefs = parsePipelines();
  const pipelineState = readJsonSafe(PIPELINES_FILE, []);
  const triggered = [];

  // Check active pipelines for advancement
  for (const pInst of pipelineState) {
    if (pInst.status !== 'active') continue;

    const currentStep = pInst.steps.find(
      (s) => s.step === pInst.current_step && s.agent === agentName
    );
    if (!currentStep) continue;

    if (runEntry.status === 'success') {
      currentStep.status = 'completed';
      currentStep.finished_at = now();

      // Advance to next step
      const nextStep = pInst.steps.find((s) => s.step === pInst.current_step + 1);
      if (nextStep) {
        pInst.current_step += 1;
        nextStep.status = 'active';
        nextStep.started_at = now();
      } else {
        pInst.status = 'completed';
        emitEvent('pipeline_completed', `Pipeline *${pInst.pipeline}* completed successfully.`).catch(() => {});
      }
    } else if (runEntry.status === 'failed') {
      currentStep.status = 'failed';
      currentStep.finished_at = now();
      pInst.status = 'failed';
      emitEvent('pipeline_failed', `Pipeline *${pInst.pipeline}* failed at step ${currentStep.step}.`).catch(() => {});
    } else if (runEntry.status === 'skipped') {
      currentStep.status = 'paused';
    }
  }

  // Check RULES.md for handoff triggers that might start new pipelines
  const rules = readFileSafe(path.join(AGENTS_DIR, agentName, 'RULES.md'));
  if (rules && runEntry.status === 'success') {
    for (const def of pipelineDefs) {
      // If this agent is step 1 of a pipeline and content could be repurposed
      if (def.steps.length > 0 && def.steps[0].agent === agentName) {
        // Check if this pipeline is already active
        const alreadyActive = pipelineState.some(
          (p) => p.pipeline === def.name && p.status === 'active'
        );
        if (!alreadyActive && rules.toLowerCase().includes('repurpose')) {
          const newPipeline = createPipelineInstance(def);
          pipelineState.push(newPipeline);
          triggered.push(def.name);
        }
      }
    }
  }

  writeJson(PIPELINES_FILE, pipelineState);
  return triggered;
}

/**
 * Create a new pipeline instance from a definition.
 */
function createPipelineInstance(def) {
  const tag = timestampTag();
  return {
    id: `pipe_${tag}_${def.name}`,
    pipeline: def.name,
    current_step: 1,
    steps: def.steps.map((s) => ({
      step: s.step,
      agent: s.agent,
      status: s.step === 1 ? 'active' : 'pending',
      started_at: s.step === 1 ? now() : null,
      finished_at: null,
    })),
    started_at: now(),
    status: 'active',
  };
}

/**
 * Trigger a named pipeline from step 1 and execute its first agent.
 */
async function triggerPipeline(pipelineName) {
  const defs = parsePipelines();
  const def = defs.find((d) => d.name === pipelineName);

  if (!def) {
    console.error(`Pipeline "${pipelineName}" not found in orchestrator/PIPELINES.md`);
    console.error(`Available pipelines: ${defs.map((d) => d.name).join(', ') || 'none'}`);
    process.exit(1);
  }

  const pipelineState = readJsonSafe(PIPELINES_FILE, []);
  const instance = createPipelineInstance(def);
  pipelineState.push(instance);
  writeJson(PIPELINES_FILE, pipelineState);

  log(`Pipeline "${pipelineName}" created: ${instance.id}`);
  log(`Starting step 1: agent "${def.steps[0].agent}"`);

  // Execute the first agent
  const firstAgent = def.steps[0].agent;
  await runAgent(firstAgent, 'pipeline');

  log(`Pipeline "${pipelineName}" step 1 complete.`);
}

// ---------------------------------------------------------------------------
// 5. Alert Evaluation
// ---------------------------------------------------------------------------

/**
 * Evaluate all alert conditions and create new alerts as needed.
 */
function evaluateAlerts() {
  const alerts = readJsonSafe(ALERTS_FILE, []);
  const runs = readJsonSafe(RUNS_FILE, []);
  const agents = listAgents();
  const pipelineState = readJsonSafe(PIPELINES_FILE, []);
  const nowMs = Date.now();
  let nextId = alerts.length > 0
    ? Math.max(...alerts.map((a) => parseInt(a.id.replace('alert_', ''), 10) || 0)) + 1
    : 1;

  function hasActiveAlert(agent, type) {
    return alerts.some(
      (a) => a.agent === agent && a.type === type && !a.resolved_at
    );
  }

  function addAlert(type, agent, message, severity) {
    if (hasActiveAlert(agent, type)) return;
    const alert = {
      id: `alert_${String(nextId).padStart(3, '0')}`,
      type,
      agent,
      message,
      severity,
      created_at: now(),
      resolved_at: null,
    };
    alerts.push(alert);
    nextId++;
    log(`Alert created: ${alert.id} — ${type} for ${agent}`);
    writeAlertJournal(alert);
    emitEvent('alert_created', `Alert *${alert.id}* (${type}) created for agent *${agent}*: ${message}`).catch(() => {});
  }

  // Check for run failures (most recent run per agent)
  for (const agent of agents) {
    const agentRuns = runs.filter((r) => r.agent === agent);
    if (agentRuns.length === 0) continue;
    const latest = agentRuns[agentRuns.length - 1];
    if (latest.status === 'failed') {
      addAlert('run_failed', agent, `Latest run failed: ${latest.notes || 'no details'}`, 'warning');
    }
  }

  // Check for overdue agents
  for (const agent of agents) {
    const stateFile = path.join(STATE_AGENTS_DIR, `${agent}.json`);
    const state = readJsonSafe(stateFile, {});
    if (state.next_scheduled) {
      const nextTime = new Date(state.next_scheduled).getTime();
      // Parse schedule to get cycle interval
      const heartbeat = readFileSafe(path.join(AGENTS_DIR, agent, 'HEARTBEAT.md'));
      const scheduleStr = extractScheduleFromHeartbeat(heartbeat);
      const schedule = parseSchedule(scheduleStr);
      let intervalMs = 24 * 60 * 60 * 1000; // default 1 day
      if (schedule && schedule.type === 'interval') {
        intervalMs = schedule.intervalHours * 60 * 60 * 1000;
      } else if (schedule && schedule.type === 'cron' && schedule.cron.includes('* * 1')) {
        intervalMs = 7 * 24 * 60 * 60 * 1000; // weekly
      }
      // Overdue if past next_scheduled + 1 full cycle
      if (nowMs > nextTime + intervalMs) {
        addAlert('overdue', agent, `Agent has missed more than 1 scheduled cycle.`, 'warning');
      }
    }
  }

  // Check for KPI decline (2+ consecutive declining snapshots)
  for (const agent of agents) {
    const stateFile = path.join(STATE_AGENTS_DIR, `${agent}.json`);
    const state = readJsonSafe(stateFile, {});
    const snapshots = state.kpi_snapshots || [];
    if (snapshots.length >= 3) {
      const last3 = snapshots.slice(-3);
      const metrics = Object.keys(last3[0].metrics || {});
      for (const metric of metrics) {
        const vals = last3.map((s) => (s.metrics || {})[metric]).filter((v) => v !== undefined);
        if (vals.length >= 3 && vals[2] < vals[1] && vals[1] < vals[0]) {
          addAlert(
            'kpi_decline',
            agent,
            `${metric} declining for 3 consecutive snapshots.`,
            'warning'
          );
        }
      }
    }
  }

  // Check for stuck pipelines (active/paused for > 48 hours)
  for (const pInst of pipelineState) {
    if (pInst.status !== 'active' && pInst.status !== 'paused') continue;
    for (const step of pInst.steps) {
      if ((step.status === 'active' || step.status === 'paused') && step.started_at) {
        const elapsed = nowMs - new Date(step.started_at).getTime();
        if (elapsed > 48 * 60 * 60 * 1000) {
          addAlert(
            'pipeline_stuck',
            step.agent,
            `Pipeline "${pInst.pipeline}" step ${step.step} stuck for >48h.`,
            'critical'
          );
        }
      }
    }
  }

  // Severity escalation: unresolved overdue/kpi_decline alerts older than 7 days
  for (const alert of alerts) {
    if (alert.resolved_at) continue;
    if (alert.type !== 'overdue' && alert.type !== 'kpi_decline') continue;
    if (alert.severity === 'critical') continue;
    const age = nowMs - new Date(alert.created_at).getTime();
    if (age > 7 * 24 * 60 * 60 * 1000) {
      alert.severity = 'critical';
      log(`Alert ${alert.id} escalated to critical (unresolved >7 days).`);
    }
  }

  writeJson(ALERTS_FILE, alerts);
}

/**
 * Write a journal entry for a new alert.
 */
function writeAlertJournal(alert) {
  ensureDir(JOURNAL_DIR);
  const tag = timestampTag();
  const filename = `${todayDate()}_${tag.split('_')[1] || '0000'}.md`;
  const filePath = path.join(JOURNAL_DIR, filename);

  // Avoid overwriting existing journal entries
  let finalPath = filePath;
  if (fs.existsSync(finalPath)) {
    finalPath = path.join(JOURNAL_DIR, `${todayDate()}_${tag.split('_')[1] || '0000'}_alert.md`);
  }

  const content = `# Alert: ${alert.type} — ${alert.agent}

**Severity:** ${alert.severity}
**Message:** ${alert.message}

## Details
Alert ${alert.id} was generated by the runner at ${alert.created_at}.
Type: ${alert.type}, Agent: ${alert.agent}.

## Suggested Action
Review the agent's recent runs and state. Check state/agents/${alert.agent}.json and recent entries in state/runs.json for details.
`;

  fs.writeFileSync(finalPath, content, 'utf-8');
}

/**
 * Resolve an alert by ID.
 */
function resolveAlert(alertId) {
  const alerts = readJsonSafe(ALERTS_FILE, []);
  const alert = alerts.find((a) => a.id === alertId);

  if (!alert) {
    console.error(`Alert "${alertId}" not found.`);
    process.exit(1);
  }

  if (alert.resolved_at) {
    console.log(`Alert "${alertId}" is already resolved (${alert.resolved_at}).`);
    return;
  }

  alert.resolved_at = now();
  writeJson(ALERTS_FILE, alerts);
  console.log(`Alert "${alertId}" resolved at ${alert.resolved_at}.`);
  emitEvent('alert_resolved', `Alert *${alertId}* has been resolved.`).catch(() => {});
}

/**
 * Print all active (unresolved) alerts.
 */
function printAlerts() {
  const alerts = readJsonSafe(ALERTS_FILE, []);
  const active = alerts.filter((a) => !a.resolved_at);

  if (active.length === 0) {
    console.log('No active alerts.');
    return;
  }

  console.log('Active Alerts:');
  console.log('─'.repeat(80));
  for (const a of active) {
    console.log(`  ${a.id}  [${a.severity.toUpperCase()}]  ${a.type}  →  ${a.agent}`);
    console.log(`    ${a.message}`);
    console.log(`    Created: ${a.created_at}`);
    console.log('');
  }
  console.log(`Total: ${active.length} active alert(s).`);
}

// ---------------------------------------------------------------------------
// 6. Dashboard Generation
// ---------------------------------------------------------------------------

/**
 * Regenerate STATUS.md from all state data.
 */
function generateDashboard() {
  const runs = readJsonSafe(RUNS_FILE, []);
  const alerts = readJsonSafe(ALERTS_FILE, []);
  const pipelineState = readJsonSafe(PIPELINES_FILE, []);
  const agents = listAgents();

  let md = `# System Status\n\n> Last updated: ${new Date().toISOString().replace('T', ' ').slice(0, 16)} UTC\n\n`;

  // -- Agent Status --
  md += '## Agent Status\n\n';
  const agentsWithRuns = agents.filter((a) => runs.some((r) => r.agent === a));

  if (agentsWithRuns.length === 0) {
    md += '_No data yet._\n\n';
  } else {
    md += '| Agent | Last Run | Status | Streak | Next Scheduled |\n';
    md += '|-------|----------|--------|--------|----------------|\n';
    for (const agent of agentsWithRuns) {
      const state = readJsonSafe(path.join(STATE_AGENTS_DIR, `${agent}.json`), {});
      md += `| ${agent} | ${formatDateShort(state.last_run)} | ${state.last_status || '—'} | ${state.streak || 0} | ${formatDateShort(state.next_scheduled)} |\n`;
    }
    md += '\n';
  }

  // -- Active Pipelines --
  md += '## Active Pipelines\n\n';
  const activePipelines = pipelineState.filter(
    (p) => p.status === 'active' || p.status === 'paused'
  );

  if (activePipelines.length === 0) {
    md += '_No data yet._\n\n';
  } else {
    md += '| Pipeline | Current Step | Status | Started |\n';
    md += '|----------|-------------|--------|--------|\n';
    for (const p of activePipelines) {
      const currentAgent = p.steps.find((s) => s.step === p.current_step);
      const stepLabel = currentAgent
        ? `${currentAgent.agent} (step ${p.current_step}/${p.steps.length})`
        : `step ${p.current_step}/${p.steps.length}`;
      md += `| ${p.pipeline} | ${stepLabel} | ${p.status} | ${formatDateShort(p.started_at)} |\n`;
    }
    md += '\n';
  }

  // -- Alerts --
  md += '## Alerts\n\n';
  const activeAlerts = alerts.filter((a) => !a.resolved_at);

  if (activeAlerts.length === 0) {
    md += '_No data yet._\n\n';
  } else {
    md += '| ID | Type | Agent | Severity | Message | Created |\n';
    md += '|----|------|-------|----------|---------|--------|\n';
    for (const a of activeAlerts) {
      md += `| ${a.id} | ${a.type} | ${a.agent} | ${a.severity} | ${a.message} | ${formatDateShort(a.created_at)} |\n`;
    }
    md += '\n';
  }

  // -- KPI Trends --
  md += '## KPI Trends (Last 4 Snapshots)\n\n';
  let hasKpiData = false;

  for (const agent of agentsWithRuns) {
    const state = readJsonSafe(path.join(STATE_AGENTS_DIR, `${agent}.json`), {});
    const snapshots = (state.kpi_snapshots || []).slice(-4);
    if (snapshots.length === 0) continue;

    // Collect all metric names across snapshots
    const metricNames = new Set();
    for (const s of snapshots) {
      for (const key of Object.keys(s.metrics || {})) {
        metricNames.add(key);
      }
    }
    if (metricNames.size === 0) continue;

    hasKpiData = true;
    md += `### ${agent}\n`;
    const metricList = [...metricNames];
    md += `| Date | ${metricList.join(' | ')} |\n`;
    md += `|------| ${metricList.map(() => '---').join(' | ')} |\n`;

    for (const s of snapshots.reverse()) {
      const vals = metricList.map((m) => {
        const v = (s.metrics || {})[m];
        return v !== undefined ? String(v) : '—';
      });
      md += `| ${s.date} | ${vals.join(' | ')} |\n`;
    }
    md += '\n';
  }

  if (!hasKpiData) {
    md += '_No data yet._\n';
  }

  fs.writeFileSync(STATUS_FILE, md, 'utf-8');
  log(`Dashboard written to STATUS.md`);
}

// ---------------------------------------------------------------------------
// Core run logic
// ---------------------------------------------------------------------------

/**
 * Run a single agent: execute, record state, process pipelines.
 */
async function runAgent(agentName, triggeredBy) {
  const agentDir = path.join(AGENTS_DIR, agentName);
  if (!fs.existsSync(agentDir)) {
    console.error(`Agent "${agentName}" not found in ${AGENTS_DIR}`);
    process.exit(1);
  }

  // Parse schedule for state update
  const heartbeat = readFileSafe(path.join(agentDir, 'HEARTBEAT.md'));
  const scheduleStr = extractScheduleFromHeartbeat(heartbeat);
  const schedule = parseSchedule(scheduleStr);

  const startedAt = now();
  log(`Executing agent "${agentName}" (triggered_by: ${triggeredBy})...`);

  const result = await executeAgent(agentName);

  log(`Agent "${agentName}" finished: ${result.status}`);
  if (result.outputs.length > 0) {
    log(`  Outputs: ${result.outputs.join(', ')}`);
  }

  // Emit notification events based on run status
  if (result.status === 'success') {
    await emitEvent('run_completed', `Agent *${agentName}* completed successfully.`);
  } else if (result.status === 'failed') {
    await emitEvent('run_failed', `Agent *${agentName}* failed: ${result.notes || 'No details'}`);
  }

  // Process pipelines
  const triggeredPipelines = processPipelines(agentName, {
    status: result.status,
    outputs: result.outputs,
  });

  if (triggeredPipelines.length > 0) {
    log(`  Triggered pipelines: ${triggeredPipelines.join(', ')}`);
  }

  // Record run and update agent state
  const runEntry = recordRun(agentName, triggeredBy, startedAt, result, triggeredPipelines);
  updateAgentState(agentName, runEntry, schedule);

  return runEntry;
}

// ---------------------------------------------------------------------------
// CLI command handlers
// ---------------------------------------------------------------------------

async function cmdRun(agentName) {
  ensureDir(STATE_DIR);
  ensureDir(STATE_AGENTS_DIR);
  ensureDir(JOURNAL_DIR);
  ensureDir(OUTPUTS_DIR);

  if (agentName) {
    // Force-run a specific agent
    await runAgent(agentName, 'manual');
  } else {
    // Schedule check — run all due agents
    const due = checkSchedules();
    if (due.length === 0) {
      log('No agents are due to run.');
    } else {
      log(`${due.length} agent(s) due: ${due.map((a) => a.name).join(', ')}`);
      for (const agent of due) {
        await runAgent(agent.name, 'schedule');
      }
    }
  }

  // Post-run: evaluate alerts and regenerate dashboard
  evaluateAlerts();
  generateDashboard();
}

async function cmdStatus() {
  if (!fs.existsSync(STATUS_FILE)) {
    ensureDir(STATE_DIR);
    ensureDir(STATE_AGENTS_DIR);
    generateDashboard();
  }
  console.log(fs.readFileSync(STATUS_FILE, 'utf-8'));
}

async function cmdPipeline(pipelineName) {
  if (!pipelineName) {
    console.error('Usage: node runner-node.js pipeline {name}');
    process.exit(1);
  }
  ensureDir(STATE_DIR);
  ensureDir(STATE_AGENTS_DIR);
  ensureDir(JOURNAL_DIR);
  ensureDir(OUTPUTS_DIR);

  await triggerPipeline(pipelineName);

  evaluateAlerts();
  generateDashboard();
}

async function cmdAlerts(subcommand, alertId) {
  if (subcommand === 'resolve') {
    if (!alertId) {
      console.error('Usage: node runner-node.js alerts resolve {id}');
      process.exit(1);
    }
    resolveAlert(alertId);
  } else {
    printAlerts();
  }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

async function main() {
  const args = process.argv.slice(2);
  const command = args[0];

  switch (command) {
    case 'run':
      await cmdRun(args[1] || null);
      break;

    case 'status':
      await cmdStatus();
      break;

    case 'pipeline':
      await cmdPipeline(args[1]);
      break;

    case 'alerts':
      await cmdAlerts(args[1], args[2]);
      break;

    default:
      console.log(`Usage:
  node runner-node.js run                    Check schedules, run due agents
  node runner-node.js run {agent-name}       Force-run specific agent
  node runner-node.js status                 Print STATUS.md
  node runner-node.js pipeline {name}        Trigger pipeline from step 1
  node runner-node.js alerts                 List active alerts
  node runner-node.js alerts resolve {id}    Resolve an alert`);
      process.exit(command ? 1 : 0);
  }
}

main().catch((err) => {
  console.error(`[runner:fatal] ${err.message}`);
  process.exit(1);
});
