// Runs a command with no console window (CREATE_NO_WINDOW), passing stdio and the exit code through. It is the command a dispatcher
// wrapper runs (docs/config.md, the project config's `Dispatcher.Wrapper`), and the queue's own way to start a job on the controller.
//
// Why: a wrapper that is started by a console-less parent (a helper, a service, an editor) starts console programs in a NEW console, and Windows
// Terminal (the default terminal) shows that console as a window on the user's screen, ignoring -WindowStyle Hidden. Run the command through this
// script, with the same executable that runs the wrapper:
//
//   <node> lib/hidden-run.js powershell -NoProfile -File build.ps1
//
// The child gets a hidden console (its own children inherit it), its stdout/stderr go to the caller's pipes, and the exit code is the child's.
//
// The controller must stay usable while a job runs: this process lowers its own priority to "below normal" before it starts the child, so the child
// and all its children inherit it, and it caps the threads a build or test run takes to half the logical processors (at least 2) unless the
// caller set CARGO_BUILD_JOBS / RUST_TEST_THREADS itself.
import { spawn } from 'node:child_process';
import os from 'node:os';

// In front of the command, in any order (the queue puts them there when a job runs on the controller); neither is part of the command, both are
// removed here:
//   `--local "<reason>"`: a monitor reads it from this process's command line to show the job as a fallback.
//   `--journal <id>`: the job's journal entry (docs/journal.md) is the queue's: nothing is written here, and the id in the command
//   line is how a monitor links this process to the entry. Without it this script writes an entry of its own for the run (kind run, class = the
//   dispatcher's name), unless the command starts a script that journals itself (JOURNALING_SCRIPTS below).
let argv = process.argv.slice(2);
let journalId = '';
let localReason = '';
for (;;) {
  if (argv[0] === '--journal') { journalId = argv[1] || ''; argv = argv.slice(2); }
  else if (argv[0] === '--local') { localReason = argv[1] || ''; argv = argv.slice(2); }
  else break;
}
const [cmd, ...args] = argv;
if (!cmd) {
  console.error('hidden-run: usage: hidden-run.js [--journal <id>] [--local <reason>] <command> [args...]');
  process.exit(2);
}

// ---- the job journal entry of a run the queue did not start (a command run through the wrapper by hand): one file, written whole (temp file + rename) ----
import fs from 'node:fs';
import path from 'node:path';
let journalWarned = false;
let journalOff = false;       // a lasting write error, or the 3rd busy one in a row, ends the journal for this run (a job waits 3 x 200 ms at the most); the sweep finishes the entry later
let busyStreak = 0;           // failed writes in a row because the file was busy (EBUSY/EPERM: a sharing violation); each write is the whole entry, so the next one makes a skipped one good
function journalWarn(e) {
  if (e && (e.code === 'EBUSY' || e.code === 'EPERM')) { if (++busyStreak >= 3) journalOff = true; } else journalOff = true;
  if (!journalWarned) { journalWarned = true; console.error('hidden-run: journal: ' + e.message); }
}
function journalDir() {
  if (process.env.MQ_JOURNAL_DIR) return process.env.MQ_JOURNAL_DIR;
  return path.join(process.env.MQ_JOBS_DIR || path.join(os.tmpdir(), 'machine-queue'), 'journal');
}
// The dispatcher machine's name in the journal (the project config's Dispatcher.Name; the queue sets MQ_DISPATCHER) and the project's name (MQ_PROJECT).
const DISPATCHER = /^[a-z][a-z0-9-]{0,31}$/.test(process.env.MQ_DISPATCHER || '') ? process.env.MQ_DISPATCHER : 'desktop';
const PROJECT = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(process.env.MQ_PROJECT || '') ? process.env.MQ_PROJECT : 'project';
function sleepMs(n) { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, n); }
function writeEntry(e) {
  if (journalOff) return;
  e.updated = Date.now();
  const dir = journalDir();
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, e.id + '.json');
  const tmp = file + '.' + process.pid + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(e));
  const until = Date.now() + 200;
  for (;;) {
    try { fs.renameSync(tmp, file); busyStreak = 0; return; } catch (err) {
      if ((err.code === 'EPERM' || err.code === 'EBUSY') && Date.now() < until) sleepMs(25);
      else { try { fs.unlinkSync(tmp); } catch (_) { /* gone */ } throw err; }
    }
  }
}
// the cap: the newest 100 finished entries stay (by times.ended); a live entry is never deleted
function pruneJournal(keep) {
  if (journalOff) return;
  const dir = journalDir();
  const files = fs.readdirSync(dir).filter((n) => /^[A-Za-z0-9._-]+\.json$/.test(n));
  if (files.length <= keep) return;
  const fin = [];
  const until = Date.now() + 2000;      // bounded: a prune never holds the job's exit up for long
  for (const n of files) {
    if (Date.now() > until) return;
    try {
      const t = fs.readFileSync(path.join(dir, n), 'utf8');
      if (!/"schema"\s*:\s*"job-journal\/1"/.test(t)) continue;
      const st = /"state"\s*:\s*"(\w+)"/.exec(t);
      if (!st || !['done', 'failed', 'stopped'].includes(st[1])) continue;
      const en = /"times"\s*:\s*\{[^}]*"ended"\s*:\s*(\d+)/.exec(t) || /"updated"\s*:\s*(\d+)/.exec(t);
      fin.push({ n, end: en ? Number(en[1]) : 0 });
    } catch (_) { /* skip a file that is held or gone */ }
  }
  fin.sort((a, b) => b.end - a.end || (a.n < b.n ? 1 : -1));
  for (const f of fin.slice(keep)) { try { fs.unlinkSync(path.join(dir, f.n)); } catch (_) { /* gone */ } }
}
function newJournalId() {
  const fixed = process.env.MQ_JOURNAL_ID;      // for the tests: a test that holds the entry file needs to know its name
  if (fixed && /^[A-Za-z0-9._-]{1,80}$/.test(fixed)) return fixed;
  const d = new Date();
  const p = (n, w) => String(n).padStart(w, '0');
  return d.getUTCFullYear() + p(d.getUTCMonth() + 1, 2) + p(d.getUTCDate(), 2) + p(d.getUTCHours(), 2) + p(d.getUTCMinutes(), 2) + p(d.getUTCSeconds(), 2) + p(d.getUTCMilliseconds(), 3) +
    '-' + process.pid + '-' + Math.floor(Math.random() * 0x1000).toString(16).padStart(3, '0');
}
// A command that starts mq (`mq.cmd`, `powershell -File bin\mq.ps1 job ...`) or a project wrapper script that journals itself (job.ps1 and remote.ps1 by default; the
// project adds its own names, comma-separated, in MQ_JOURNALING_SCRIPTS) is a script that journals itself: this script writes no entry for it, so one job
// leaves one entry. (A "group" entry here, with the script's as its child, would show the same job twice in a monitor's split and add a controller row that has no
// attempt of its own.)
// Only a PowerShell command line (or `cmd /c` around one) is scanned, and only up to PowerShell's first non-option word: the script of `-File`, or a bare first
// word (pwsh reads it as -File), or the text of `-Command` (the script's name as a word in it). Any other command counts only if its own file name is one of the
// names (`rg -F job.ps1 x` is a search, not job.ps1).
const EXTRA_SCRIPTS = String(process.env.MQ_JOURNALING_SCRIPTS || '').split(',').map((s) => s.trim().toLowerCase()).filter((s) => /^[a-z0-9._-]+$/.test(s));
const JOURNALING_SCRIPTS = ['mq', 'mq.cmd', 'mq.ps1', 'job.ps1', 'remote.ps1', ...EXTRA_SCRIPTS];
const SCRIPT_WORD = new RegExp('(^|[\\s&\'"\\\\/])(' + JOURNALING_SCRIPTS.map((s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|') + ')(?![\\w.-])', 'i');
const POWERSHELLS = ['powershell', 'powershell.exe', 'pwsh', 'pwsh.exe'];
const wordBase = (w) => String(w).replace(/^["']+|["']+$/g, '').split(/[\\/]/).pop().toLowerCase();
// PowerShell options that take a value (and so hide it from the "first non-option word" test), as their abbreviations
const VALUED_OPTION = /^-(ep|ex\w*|w(i\w*)?|wo\w*|wd|in(p\w*)?|if|o|of|ou\w*|set\w*|conf\w*|cu\w*|v\w*)$/i;
function startsJournalingScript(words) {
  const first = wordBase(words[0]);
  if (first === 'cmd' || first === 'cmd.exe') {
    const k = words.findIndex((w, i) => i > 0 && /^\/[ck]$/i.test(w));
    if (k < 0) return false;
    const inner = words.slice(k + 1).join(' ').split(/\s+/).filter(Boolean).map((w) => w.replace(/^["']+|["']+$/g, ''));
    return inner.length > 0 && POWERSHELLS.includes(wordBase(inner[0])) && startsJournalingScript(inner);
  }
  if (!POWERSHELLS.includes(first)) return JOURNALING_SCRIPTS.includes(first);
  for (let i = 1; i < words.length; i++) {
    const w = String(words[i]);
    if (!w.startsWith('-')) return JOURNALING_SCRIPTS.includes(wordBase(w));        // a bare first word: pwsh's -File
    if (/^-f/i.test(w)) return i + 1 < words.length && JOURNALING_SCRIPTS.includes(wordBase(words[i + 1]));
    if (/^-c(?!onf|u)/i.test(w)) return SCRIPT_WORD.test(words.slice(i + 1).join(' '));
    if (VALUED_OPTION.test(w)) { i++; continue; }
    if (/^-e/i.test(w)) return false;                                                 // -EncodedCommand: nothing to read
  }
  return false;
}
let entry = null;
if (!journalId && !startsJournalingScript([cmd, ...args])) {
  try {
    const now = Date.now();
    const start = Math.round(now - process.uptime() * 1000);
    const words = [cmd, ...args];
    entry = {
      schema: 'job-journal/1', id: newJournalId(), parent: null, kind: 'run',
      label: words.slice(0, 6).join(' ').slice(0, 200), command: words.join(' ').slice(0, 1500),
      class: DISPATCHER, project: PROJECT, worktree: path.basename(process.cwd()).slice(0, 80),
      origin: { machine: DISPATCHER, pid: process.pid, pidStart: start }, owner: { pid: process.pid, pidStart: start },
      state: 'running', wait: null,
      placement: localReason
        ? { kind: 'fallback', machine: DISPATCHER, preferred: DISPATCHER, reason: localReason.slice(0, 200), skipped: [] }
        : { kind: 'fixed', machine: DISPATCHER, preferred: DISPATCHER, reason: 'controller-only work (wrapper)', skipped: [] },
      times: { requested: now, started: now, ended: null },
      attempts: [{ n: 1, machine: DISPATCHER, started: now, ended: null, outcome: 'running' }],
      exit: null, outcome: null, updated: now,
    };
    writeEntry(entry);
  } catch (e) { journalWarn(e); if (journalOff) entry = null; }      // a busy file only skips this write: the end writes the whole entry
}
function finishEntry(code) {
  if (!entry) return;
  try {
    const now = Date.now();
    const outcome = code === 0 ? 'ok' : 'failed';
    entry.attempts[0].ended = now; entry.attempts[0].outcome = outcome; entry.attempts[0].exit = code;
    entry.times.ended = now; entry.exit = code; entry.outcome = outcome; entry.state = code === 0 ? 'done' : 'failed';
    writeEntry(entry);
    pruneJournal(100);
  } catch (e) { journalWarn(e); }
}
try {
  os.setPriority(0, os.constants.priority.PRIORITY_BELOW_NORMAL);
} catch (e) {
  console.error('hidden-run: cannot lower the priority: ' + e.message);
}
const half = String(Math.max(2, Math.floor(os.cpus().length / 2)));
const env = { ...process.env };
if (!env.CARGO_BUILD_JOBS) env.CARGO_BUILD_JOBS = half;
if (!env.RUST_TEST_THREADS) env.RUST_TEST_THREADS = half;
// The queue (`mq job`) names a file in MQ_STARTED_FILE when a dispatcher wrapper holds this run: the wrapper may wait for a shared slot with no CPU, and that wait is no hang.
// This script runs only once the wrapper has its slot, so the file saying "the command starts now" is what turns the queue's hang rule on. Best effort; not for the command.
delete env.MQ_STARTED_FILE;
if (process.env.MQ_STARTED_FILE) { try { fs.writeFileSync(process.env.MQ_STARTED_FILE, String(process.pid)); } catch (e) { /* no signal: the queue keeps only the time limit */ } }
// A `.cmd` / `.bat` command (npm.cmd, gradlew.bat) cannot be spawned directly: since Node 18.20.2 / 20.12.2 `spawn` THROWS (EINVAL) for it unless a shell runs it. It is run through
// `cmd.exe /d /v:off /s /c` (no AutoRun, no delayed expansion: the registry's setting would change `!NAME!` and `^` in a word) with every word in double quotes. cmd.exe has no way to pass a double quote or a line break unchanged, and expands `%NAME%` even inside quotes: a command holding
// one of those is refused (exit 127, with the reason), never run with a changed argument.
function startChild() {
  if (process.platform === 'win32' && /\.(cmd|bat)$/i.test(cmd)) {
    const bad = [cmd, ...args].find((w) => /["%\r\n]/.test(w));
    if (bad !== undefined) throw new Error('a .cmd/.bat command cannot be given an argument with a double quote, a percent sign or a line break (cmd.exe would change it): ' + JSON.stringify(bad).slice(0, 80));
    const line = [cmd, ...args].map((w) => '"' + w + '"').join(' ');
    return spawn(process.env.ComSpec || 'cmd.exe', ['/d', '/v:off', '/s', '/c', '"' + line + '"'], { stdio: 'inherit', windowsHide: true, env, windowsVerbatimArguments: true });
  }
  return spawn(cmd, args, { stdio: 'inherit', windowsHide: true, env });
}
function cannotStart(e) {
  console.error('hidden-run: cannot start ' + cmd + ': ' + e.message);
  finishEntry(127);
  process.exit(127);
}
let child;
try { child = startChild(); } catch (e) { cannotStart(e); }
child.on('error', cannotStart);
child.on('exit', (code) => {
  const c = code === null ? 1 : code;
  finishEntry(c);
  process.exit(c);
});
