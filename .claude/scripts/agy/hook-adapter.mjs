#!/usr/bin/env node
// Antigravity hook adapter — runs the SAME guard scripts Claude Code runs (.claude/hooks/*.sh),
// so enforcement has a single source. Antigravity calls this from .agents/hooks.json:
//   node ../.claude/scripts/agy/hook-adapter.mjs pre-tool   (PreToolUse)
//   node ../.claude/scripts/agy/hook-adapter.mjs session    (SessionStart)
// It translates the Antigravity payload (camelCase, toolCall.{name,args}) into the Claude Code
// payload (tool_name, tool_input) the guards parse, then translates the guard verdict back.
//
// Decisions: a guard "deny" -> {"decision":"deny"}. Anything the guards let through -> PASS_DECISION.
// Antigravity has no "no opinion" verdict; "ask" keeps the user's normal permission flow
// (it honors "Always Allow" grants) and never auto-approves — "allow" would silently skip the
// user's consent for SAP CUD calls (rule §2), so it is deliberately NOT used.
// Fail-closed: if a guard cannot run for a guarded call, the call is denied with the reason.
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, appendFileSync, statSync, writeFileSync, readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const PASS_DECISION = 'ask';
const here = dirname(fileURLToPath(import.meta.url));
const root = process.env.AGY_ROOT ? resolve(process.env.AGY_ROOT) : resolve(here, '..', '..', '..');
const hooksDir = join(root, '.claude', 'hooks');
const probeLog = join(root, '.agents', '.hook-probe.log');
const mode = process.argv[2];

const WRITE_TOOLS = /^(write_file|write_to_file|create_file)$/i;
const EDIT_TOOLS = /^(edit_file|replace_file_content|multi_replace_file_content|delete_file|edit_notebook)$/i;
const CMD_TOOLS = /^(run_command)$/i;
const SAP_DEV = /(sap|abap)_[a-z0-9_]+_dev/i;
const PATH_KEYS = ['TargetFile', 'targetFile', 'AbsolutePath', 'absolutePath', 'FilePath', 'filePath', 'file_path', 'path', 'Path'];
const CMD_KEYS = ['CommandLine', 'commandLine', 'command', 'Command'];

const out = (obj) => process.stdout.write(JSON.stringify(obj) + '\n');

function readStdin() {
  try { return readFileSync(0, 'utf8'); } catch { return ''; }
}

function findBash() {
  const c = [process.env.AGY_BASH, 'C:\\Program Files\\Git\\bin\\bash.exe',
    'C:\\Program Files (x86)\\Git\\bin\\bash.exe', '/bin/bash', '/usr/bin/bash'];
  return c.find((p) => p && existsSync(p));
}

// MCP argument payloads sometimes arrive as JSON strings; inline them so the
// text-based guards see real "key":"value" pairs instead of escaped quotes.
function unwrap(v) {
  if (typeof v === 'string') {
    const t = v.trim();
    if ((t.startsWith('{') && t.endsWith('}')) || (t.startsWith('[') && t.endsWith(']'))) {
      try { return unwrap(JSON.parse(t)); } catch { return v; }
    }
    return v;
  }
  if (Array.isArray(v)) return v.map(unwrap);
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, unwrap(x)]));
  return v;
}

function pick(args, keys, fallbackRe) {
  for (const k of keys) if (typeof args?.[k] === 'string' && args[k]) return args[k];
  if (fallbackRe) for (const [k, v] of Object.entries(args || {})) if (fallbackRe.test(k) && typeof v === 'string' && v) return v;
  return '';
}

// Pre-filters: skip spawning bash ONLY where the guard provably exits 0 (each guard invocation
// costs ~0.5 s warm and >10 s cold under Antigravity's sandbox). Every filter is a SUPERSET of
// the guard's own trigger, so no call the guard would deny can be skipped.
const LOCKED_DIR = /\.(claude|agents)/i;                     // workspace-write-guard: locked dirs
const CUD_HINT = /(create|insert|update|modify|delete|activate|release|remove|change|edit|write|deploy|lock|transport|trkorr)/i; // pre-cud-guard triggers ⊂ this

// Returns {script, payload} for guarded calls, or null when no guard applies.
function classify(name, args) {
  if (WRITE_TOOLS.test(name) || EDIT_TOOLS.test(name)) {
    const fp = pick(args, PATH_KEYS, /(file|path)/i);
    if (!fp) return null;
    const isWrite = WRITE_TOOLS.test(name);
    // Edit outside .claude/.agents: the guard never denies it.
    if (!isWrite && !LOCKED_DIR.test(fp)) return null;
    return { script: 'workspace-write-guard.sh', payload: { tool_name: isWrite ? 'Write' : 'Edit', tool_input: { file_path: fp } } };
  }
  if (CMD_TOOLS.test(name)) {
    const cmd = pick(args, CMD_KEYS);
    // The guard's Bash branch only acts on commands mentioning .claude/ or .agents/.
    if (!LOCKED_DIR.test(cmd)) return null;
    return { script: 'workspace-write-guard.sh', payload: { tool_name: 'Bash', tool_input: { command: cmd } } };
  }
  // Antigravity routes every MCP call through one tool: call_mcp_tool {ServerName, ToolName, Arguments}.
  // Plugin servers are namespaced ("sap-workspace-mcp_abap_bmw_dev"), so match the server unanchored.
  if (/mcp/i.test(name) || SAP_DEV.test(name)) {
    const server = pick(args, ['ServerName', 'serverName', 'server_name', 'server']) || name;
    if (!SAP_DEV.test(server)) return null;                   // same scope as Claude's matcher: *_dev servers only
    const inner = unwrap(args.Arguments ?? args.arguments ?? args);
    if (!CUD_HINT.test(JSON.stringify(inner))) return null;   // pure reads: guard never denies
    const srv = (server.match(SAP_DEV) || [server])[0];
    const tool = pick(args, ['ToolName', 'toolName', 'tool_name']) || 'SAP';
    return { script: 'pre-cud-guard.sh', payload: { tool_name: `mcp__${srv}__${tool}`, tool_input: inner } };
  }
  return null;
}

function runGuard(script, payload) {
  const bash = findBash();
  if (!bash) return { error: 'bash not found (install Git for Windows or set AGY_BASH)' };
  // Git's bin\bash.exe (not usr\bin\bash.exe) is required: it puts sed/tr/head/cat on PATH.
  const r = spawnSync(bash, [join(hooksDir, script)], {
    input: JSON.stringify(payload), cwd: root, encoding: 'utf8', timeout: 25000, windowsHide: true,
    env: { ...process.env, CLAUDE_PROJECT_DIR: root },
  });
  if (r.error) return { error: String(r.error.message || r.error) };
  // A guard missing its coreutils exits 0 with "command not found" = silent fail-open; refuse that.
  if (/command not found/i.test(r.stderr || '')) return { error: `guard environment broken: ${(r.stderr || '').split('\n')[0]}` };
  return { stdout: r.stdout || '', status: r.status };
}

function probe(entry) {
  try {
    if (existsSync(probeLog) && statSync(probeLog).size > 512 * 1024) writeFileSync(probeLog, '');
    appendFileSync(probeLog, JSON.stringify({ ts: new Date().toISOString(), ...entry }) + '\n');
  } catch { /* probe log is best-effort */ }
}

function preTool() {
  let ev = {};
  try { ev = JSON.parse(readStdin() || '{}'); } catch { /* unparsable -> treated as unguarded */ }
  const name = ev?.toolCall?.name || '';
  const args = ev?.toolCall?.args || {};
  const g = classify(name, args);
  let decision = PASS_DECISION, reason = '';
  if (g) {
    const r = runGuard(g.script, g.payload);
    if (r.error) {
      decision = 'deny';
      reason = `Workspace guard could not run (${r.error}); blocked fail-closed. See .claude/scripts/agy/hook-adapter.mjs.`;
    } else {
      const m = r.stdout.match(/"permissionDecision"\s*:\s*"deny"/);
      if (m) {
        decision = 'deny';
        const rm = r.stdout.match(/"permissionDecisionReason"\s*:\s*"((?:[^"\\]|\\.)*)"/);
        reason = rm ? rm[1] : 'Blocked by workspace guard.';
      }
    }
  }
  probe({ mode: 'pre-tool', tool: name, argKeys: Object.keys(args), guard: g?.script || null, decision, reason: reason.slice(0, 120) });
  out(reason ? { decision, reason } : { decision });
}

// --- SessionStart: projects-store sync check + adapter staleness check ---
function sha256(p) { return createHash('sha256').update(readFileSync(p)).digest('hex'); }

function staleness() {
  const manPath = join(root, '.agents', '.agy-build.json');
  if (!existsSync(manPath)) return 'Antigravity adapter manifest missing — ask the user to run: powershell -ExecutionPolicy Bypass -File .claude/scripts/agy-build.ps1';
  const man = JSON.parse(readFileSync(manPath, 'utf8').replace(/^﻿/, '')); // tolerate a BOM (PS 5.1 Set-Content adds one)
  const recorded = man.sources || {};
  const current = new Set(Object.keys(recorded));
  for (const d of ['.claude/commands', '.claude/agents', '.claude/scripts/agy']) {
    const abs = join(root, d);
    if (existsSync(abs)) for (const f of readdirSync(abs)) if (/\.(md|json)$/.test(f)) current.add(`${d}/${f}`);
  }
  const changed = [];
  for (const rel of current) {
    const abs = join(root, rel);
    if (!existsSync(abs) || !recorded[rel] || sha256(abs) !== recorded[rel]) changed.push(rel);
  }
  if (!changed.length) return '';
  return `[agy-adapter] .agents/ is STALE vs .claude/ (${changed.length} source(s) changed: ${changed.slice(0, 5).join(', ')}${changed.length > 5 ? ', …' : ''}). Tell the user to run: powershell -ExecutionPolicy Bypass -File .claude/scripts/agy-build.ps1`;
}

function session() {
  const msgs = [];
  try {
    const r = runGuard('projects-session-check.sh', {});
    if (r.stdout && r.stdout.trim()) msgs.push(r.stdout.trim());
  } catch { /* never block a session */ }
  try { const s = staleness(); if (s) msgs.push(s); } catch (e) { msgs.push(`[agy-adapter] staleness check failed: ${e.message}`); }
  out(msgs.length ? { injectSteps: [{ systemMessage: { systemMessage: msgs.join('\n') } }] } : {});
}

try {
  if (mode === 'pre-tool') preTool();
  else if (mode === 'session') session();
  else out({});
} catch (e) {
  if (mode === 'pre-tool') out({ decision: 'deny', reason: `Workspace guard adapter error: ${e.message}` });
  else out({});
}
