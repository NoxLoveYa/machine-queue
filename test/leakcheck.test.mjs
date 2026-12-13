import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, rmSync, mkdirSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';
import { deflateSync } from 'node:zlib';
import { scan, scanHistory, pngText, formatHits, PATTERNS } from '../dev/leakcheck.mjs';

const ROOT = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');

test('the tracked and untracked-but-not-ignored files hold no IP address, e-mail address, home folder or deny-listed word', () => {
  const hits = scan(ROOT);
  assert.deepEqual(hits, [], `private values found:\n${formatHits(hits)}`);
});

// The detection itself, on a scratch folder. The sample values are built from pieces so this file stays clean.
test('the scanner finds each kind of value, reports the line and never prints a deny-list word', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-leak-'));
  try {
    mkdirSync(path.join(dir, 'sub'));
    const ip = ['10', '1', '2', '3'].join('.');
    writeFileSync(path.join(dir, 'a.txt'), `fine\nhost ${ip} here\nmail: bob${'@'}site.example\nC:${'\\'}Users${'\\'}bob\npath ${'/'}Users${'/'}bob\nok 127.0.0.1 and 0.0.0.0\n`);
    writeFileSync(path.join(dir, 'sub', 'b.txt'), 'the Secret-Project is here\n');
    writeFileSync(path.join(dir, 'clean.txt'), 'version 1.2.3 and 22.0.0\n');
    const hits = scan(dir, { files: ['a.txt', path.join('sub', 'b.txt'), 'clean.txt'], deny: ['secret-project'] });
    assert.deepEqual(hits.map((h) => `${h.file}:${h.line}:${h.what}`), [
      'a.txt:2:IPv4 address',
      'a.txt:3:e-mail address',
      'a.txt:4:Windows home folder',
      'a.txt:5:macOS home folder',
      'sub/b.txt:1:deny-list entry #1',
    ]);
    assert.doesNotMatch(formatHits(hits), /secret/i);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a deny-listed word in a file NAME is found too', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-leak-'));
  try {
    writeFileSync(path.join(dir, 'notes-for-acme.txt'), 'clean');
    const hits = scan(dir, { files: ['notes-for-acme.txt'], deny: ['acme'] });
    assert.equal(hits.length, 1);
    assert.equal(hits[0].line, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the built-in patterns are the five documented ones', () => {
  assert.deepEqual(PATTERNS.map((p) => p[0]), ['IPv4 address', 'e-mail address', 'Windows home folder', 'macOS home folder', 'Linux home folder']);
});

test('a Linux home folder is a hit, except the invented users "alice", "demo" and "a"', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-leak-'));
  try {
    const home = `${'/'}home${'/'}`;
    writeFileSync(path.join(dir, 'a.txt'), `fine ${home}alice/work and ${home}alice. ${home}demo/x ${home}a/y\nreal ${home}bob/work\n${home}alice2/x ${home}ab/x\nin /var/home/ and ${home}\n`);
    const hits = scan(dir, { files: ['a.txt'], deny: [] });
    assert.deepEqual(hits.map((h) => `${h.line}:${h.what}`), ['2:Linux home folder', '3:Linux home folder']);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// A PNG with the given chunks (the scanner does not check CRCs).
function png(chunks) {
  const out = [Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])];
  for (const [type, data] of [...chunks, ['IEND', Buffer.alloc(0)]]) {
    const head = Buffer.alloc(8);
    head.writeUInt32BE(data.length, 0);
    head.write(type, 4, 'latin1');
    out.push(head, data, Buffer.alloc(4));
  }
  return Buffer.concat(out);
}

test('PNG text chunks (tEXt, zTXt, iTXt, eXIf) are scanned; the picture itself is not', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-leak-'));
  try {
    const ip = ['10', '9', '8', '7'].join('.');
    const mail = `bob${'@'}site.example`;
    const cases = {
      'text.png': [['tEXt', Buffer.from(`Comment\0host ${ip}`, 'latin1')]],
      'ztxt.png': [['zTXt', Buffer.concat([Buffer.from('Comment\0\0', 'latin1'), deflateSync(Buffer.from(`mail ${mail}`))])]],
      'itxt.png': [['iTXt', Buffer.concat([Buffer.from('Comment\0\0\0\0\0', 'latin1'), Buffer.from(`secret-project here`)])]],
      'itxt-z.png': [['iTXt', Buffer.concat([Buffer.from('Comment\0\u0001\0\0\0', 'latin1'), deflateSync(Buffer.from(`secret-project there`))])]],
      'exif.png': [['eXIf', Buffer.from(`II*\0 ${'C:'}${'\\'}Users${'\\'}bob\0`, 'latin1')]],
      'clean.png': [['tEXt', Buffer.from('Software\0machine-queue demo', 'latin1')], ['IDAT', Buffer.from(`${ip} ${mail}`)]],
    };
    for (const [name, chunks] of Object.entries(cases)) writeFileSync(path.join(dir, name), png(chunks));
    const hits = scan(dir, { files: Object.keys(cases), deny: ['secret-project'] });
    assert.deepEqual(
      hits.map((h) => `${h.file}:${h.what}`),
      [
        'text.png:IPv4 address (PNG metadata)',
        'ztxt.png:e-mail address (PNG metadata)',
        'itxt.png:deny-list entry #1 (PNG metadata)',
        'itxt-z.png:deny-list entry #1 (PNG metadata)',
        'exif.png:Windows home folder (PNG metadata)',
      ],
    );
    assert.equal(pngText(Buffer.from('not a png')), '');
    assert.doesNotMatch(formatHits(hits), /secret/i);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('scanHistory finds a value that was committed and deleted again, and a commit e-mail that is not a noreply address', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'mq-leak-'));
  const git = (args, env = {}) => execFileSync('git', ['-c', 'commit.gpgsign=false', '-c', 'core.autocrlf=false', ...args], { cwd: dir, stdio: 'ignore', env: { ...process.env, ...env } });
  const who = (mail) => ({ GIT_AUTHOR_NAME: 'Demo', GIT_COMMITTER_NAME: 'Demo', GIT_AUTHOR_EMAIL: mail, GIT_COMMITTER_EMAIL: mail });
  try {
    git(['init', '-q']);
    writeFileSync(path.join(dir, 'notes.txt'), `host ${['10', '4', '3', '2'].join('.')}\nsecret-project\n`);
    writeFileSync(path.join(dir, 'ok.txt'), 'nothing here\n');
    git(['add', '-A']);
    git(['commit', '-q', '-m', 'first'], who(`1+demo${'@'}users.noreply.github.com`));
    rmSync(path.join(dir, 'notes.txt'));
    git(['add', '-A']);
    git(['commit', '-q', '-m', 'remove the notes of secret-project'], who(`demo${'@'}site.example`));
    assert.deepEqual(scan(dir, { files: ['ok.txt'], deny: ['secret-project'] }), [], 'the working tree is clean');
    const hits = scanHistory(dir, { deny: ['secret-project'] });
    const text = hits.map((h) => `${h.file.replace(/@[0-9a-f]{8}$/, '')}:${h.line}:${h.what}`);
    assert.ok(text.includes('history:notes.txt:1:IPv4 address'), text.join('\n'));
    assert.ok(text.includes('history:notes.txt:2:deny-list entry #1'));
    assert.ok(text.some((t) => /^history:commit:\d+:deny-list entry #1$/.test(t)), 'the commit message');
    assert.equal(text.filter((t) => /commit e-mail address/.test(t)).length, 1, 'only the commit with a real-looking address');
    assert.equal(text.some((t) => t.includes('ok.txt')), false);
    assert.doesNotMatch(formatHits(hits), /secret|site\.example/i);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
