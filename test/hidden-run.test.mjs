import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

// lib/hidden-run.js: strips `--local "<reason>"` and `--journal <id>`, runs the command with the exit code passed through, and writes a journal entry of
// its own for a run the queue did not start (docs/transport/mq-remote.md "hidden-run"). Every run writes into this test's own journal folder.
const HIDDEN = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'lib', 'hidden-run.js');
const NODE = process.execPath;
const JS = 'console.log(process.argv.slice(1).join(String.fromCharCode(44)))';

function setup() {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-hidden-'));
  const env = { ...process.env, MQ_JOURNAL_DIR: dir, MQ_PROJECT: 'tp', MQ_DISPATCHER: 'boxy' };
  delete env.MQ_JOURNALING_SCRIPTS; delete env.MQ_JOURNAL_ID;
  const run = (args, extra = {}) => spawnSync(NODE, [HIDDEN, ...args], { env: { ...env, ...extra }, encoding: 'utf8' });
  const entries = () => readdirSync(dir).filter((n) => n.endsWith('.json'));
  const read = (n) => JSON.parse(readFileSync(path.join(dir, n), 'utf8'));
  return { dir, run, entries, read, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('--local "<reason>" is removed before the command starts, its own arguments stay, and the exit code passes through', () => {
  const t = setup();
  try {
    assert.equal(t.run(['--local', 'a machine is down', NODE, '-e', JS, 'a', 'b']).stdout.trim(), 'a,b');
    assert.equal(t.run([NODE, '-e', JS, 'a', 'b']).stdout.trim(), 'a,b');
    assert.equal(t.run(['--local', 'x', NODE, '-p', '40+2']).stdout.trim(), '42');
    assert.equal(t.run([NODE, '-e', 'process.exit(5)']).status, 5);
    assert.equal(t.run(['no-such-program-mq']).status, 127);
    assert.equal(t.run([]).status, 2);
  } finally { t.done(); }
});

test('MQ_STARTED_FILE: the queue\'s signal that the command starts now: the file is written before the command runs, and the command does not see the variable', () => {
  const t = setup();
  try {
    const flag = path.join(t.dir, 'started.flag');
    const out = t.run(['--local', 'x y', NODE, '-p', 'String(process.env.MQ_STARTED_FILE)'], { MQ_STARTED_FILE: flag });
    assert.equal(out.stdout.trim(), 'undefined');
    assert.match(readFileSync(flag, 'utf8'), /^\d+$/);
    // an unwritable path is no failure of the run: the queue then keeps only the time limit
    assert.equal(t.run(['--local', 'x y', NODE, '-p', '40+2'], { MQ_STARTED_FILE: path.join(t.dir, 'no-such-dir', 'f') }).stdout.trim(), '42');
  } finally { t.done(); }
});

test('--journal <id> is stripped like --local, in either order, and writes no entry (the queue owns it)', () => {
  const t = setup();
  try {
    const o4 = t.run(['--journal', '20261213140211123-4242-a3f', '--local', 'x y', NODE, '-e', JS, 'a', 'b']).stdout.trim();
    const o5 = t.run(['--local', 'x y', '--journal', 'id-1234', NODE, '-e', JS, 'a', 'b']).stdout.trim();
    assert.equal(o4, 'a,b'); assert.equal(o5, 'a,b');
    assert.deepEqual(t.entries(), []);
  } finally { t.done(); }
});

test('a run with no --journal writes one finished entry: kind run, the dispatcher\'s name as class and machine, project from MQ_PROJECT, one line of JSON', () => {
  const t = setup();
  try {
    const before = Date.now();
    t.run([NODE, '-e', 'process.exit(0)']);
    const files = t.entries();
    assert.equal(files.length, 1);
    const j = t.read(files[0]);
    assert.equal(j.schema, 'job-journal/1'); assert.equal(j.kind, 'run'); assert.equal(j.class, 'boxy'); assert.equal(j.project, 'tp');
    assert.equal(j.placement.kind, 'fixed'); assert.equal(j.placement.machine, 'boxy'); assert.equal(j.origin.machine, 'boxy');
    assert.equal(j.state, 'done'); assert.equal(j.outcome, 'ok'); assert.equal(j.exit, 0); assert.equal(j.attempts.length, 1); assert.equal(j.attempts[0].outcome, 'ok');
    assert.ok(j.origin.pidStart > before - 60000 && j.origin.pidStart <= j.times.started + 1000, 'pidStart is epoch milliseconds, a little before the start');
    assert.equal(j.owner.pidStart, j.origin.pidStart);
    assert.doesNotMatch(readFileSync(path.join(t.dir, files[0]), 'utf8'), /[\r\n]/);
    assert.deepEqual(readdirSync(t.dir).filter((n) => n.endsWith('.tmp')), []);
  } finally { t.done(); }
});

test('--local without --journal is a fallback with the reason; a failing command is outcome failed with its exit code', () => {
  const t = setup();
  try {
    t.run(['--local', 'builder unreachable since 12:00:00', NODE, '-e', 'process.exit(7)']);
    const j = t.read(t.entries()[0]);
    assert.equal(j.placement.kind, 'fallback'); assert.equal(j.placement.reason, 'builder unreachable since 12:00:00');
    assert.equal(j.outcome, 'failed'); assert.equal(j.exit, 7); assert.equal(j.state, 'failed');
  } finally { t.done(); }
});

test('MQ_JOURNAL_ID names the entry file (a test that holds it needs the name); a bad one is ignored', () => {
  const t = setup();
  try {
    t.run([NODE, '-e', 'process.exit(0)'], { MQ_JOURNAL_ID: 'fixed-id-1' });
    assert.deepEqual(t.entries(), ['fixed-id-1.json']);
    t.run([NODE, '-e', 'process.exit(0)'], { MQ_JOURNAL_ID: '../escape' });
    assert.equal(t.entries().length, 2);
    assert.ok(!t.entries().includes('..'), 'no file outside the folder');
  } finally { t.done(); }
});

test('a command that starts a script that journals itself writes no entry of its own; any other script does', { skip: process.platform !== 'win32' }, () => {
  const t = setup();
  try {
    const scripts = mkdtempSync(path.join(os.tmpdir(), 'mq-hidden-scripts-'));
    try {
      for (const n of ['mq.ps1', 'job.ps1', 'remote.ps1', 'custom.ps1', 'other-script.ps1']) writeFileSync(path.join(scripts, n), 'exit 0');
      const ps = (file, extra = {}) => t.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(scripts, file)], extra);
      for (const n of ['mq.ps1', 'job.ps1', 'remote.ps1']) { assert.equal(ps(n).status, 0); }
      assert.equal(t.entries().length, 0, 'mq.ps1, job.ps1 and remote.ps1 journal themselves');
      assert.equal(t.run(['powershell.exe', '-NoProfile', '-f', path.join(scripts, 'remote.ps1')]).status, 0);
      assert.equal(t.run(['powershell.exe', '-NoProfile', '-Command', `& '${path.join(scripts, 'mq.ps1')}'`]).status, 0);
      assert.equal(t.entries().length, 0, 'any -File spelling, and a -Command that names the script');
      assert.equal(ps('other-script.ps1').status, 0);
      assert.equal(t.entries().length, 1, 'another script still writes its entry');
      assert.equal(ps('custom.ps1').status, 0);
      assert.equal(t.entries().length, 2, 'a project\'s own wrapper is not known by default');
      assert.equal(ps('custom.ps1', { MQ_JOURNALING_SCRIPTS: 'custom.ps1, other.ps1' }).status, 0);
      assert.equal(t.entries().length, 2, 'MQ_JOURNALING_SCRIPTS adds the project\'s own wrapper names');
      assert.equal(t.run([NODE, '-e', 'process.exit(0)', 'job.ps1']).status, 0);
      assert.equal(t.entries().length, 3, 'a word of the arguments is no script: only the command\'s own name counts');
    } finally { rmSync(scripts, { recursive: true, force: true }); }
  } finally { t.done(); }
});

test('a .cmd / .bat command runs through cmd.exe (Node >= 18.20.2 refuses to spawn it directly): arguments and exit code pass; one cmd.exe cannot pass unchanged is refused with 127', { skip: process.platform !== 'win32' }, () => {
  const t = setup();
  try {
    const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-hidden cmd-'));      // (a space in the folder: the command's own path is quoted)
    try {
      const echo = path.join(dir, 'echo args.cmd'), bat = path.join(dir, 'fail.bat'), mark = path.join(dir, 'ran.txt');
      writeFileSync(echo, '@echo off\r\nsetlocal enabledelayedexpansion\r\nset "a=%~1"\r\nset "b=%~2"\r\necho [!a!][!b!]\r\nexit /b 0\r\n');
      writeFileSync(bat, '@echo off\r\necho x> "' + mark + '"\r\nexit /b 7\r\n');
      const r = t.run([echo, 'a b', 'c&d']);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout.trim(), '[a b][c&d]');
      assert.equal(t.run([bat]).status, 7, 'the batch file\'s exit code passes through');
      // words with characters cmd.exe treats specially (delayed expansion, caret, pipe, parentheses, redirection): each arrives unchanged. The script has no delayed expansion of its own and shows
      // the variable with `set` (an `echo` would run a pipe or redirection of the expanded text)
      const show = path.join(dir, 'show args.cmd');
      writeFileSync(show, '@echo off\r\nset "mqarg1=%~1"\r\nset mqarg\r\n');
      for (const w of ['x!PATH!y', 'a^b', 'a|b', '(x)', '<y>']) {
        const o = t.run([show, w]);
        assert.equal(o.status, 0, w + ': ' + o.stderr);
        assert.equal(o.stdout.trim(), 'mqarg1=' + w, w);
      }
      const before = t.entries().length;
      for (const bad of ['50%PATH%', 'say "hi"']) {
        const o = t.run([echo, bad]);
        assert.equal(o.status, 127, bad);
        assert.match(o.stderr, /cannot start .*cmd\/\.bat command cannot be given an argument/, bad);
        assert.doesNotMatch(o.stderr, /at .*\(.*\.js:\d+/, 'no stack trace');
      }
      assert.equal(t.entries().length, before + 2, 'the refused runs are journaled as failed');
    } finally { rmSync(dir, { recursive: true, force: true }); }
  } finally { t.done(); }
});
