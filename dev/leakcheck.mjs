// Copied from machine-monitor's scanner (MIT, same owner); the command line at the end is machine-queue's.
// Scans the files of the repository for private values before they are committed or published.
// Built-in patterns: IPv4 addresses, e-mail addresses, home folders. Plus a deny-list of words from an untracked local file
// (`.leakcheck.local`, one case-insensitive word or phrase per line, "#" starts a comment).
// PNG files are scanned for their text chunks (tEXt, zTXt, iTXt, eXIf), not for what the picture shows.
// scanHistory() does the same for every file version and commit message in the git history.

import { execFileSync } from 'node:child_process';
import { readFileSync, readdirSync, statSync, existsSync } from 'node:fs';
import { inflateSync } from 'node:zlib';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

export const DENY_FILE = '.leakcheck.local';

// /home/<name> is a hit unless <name> is one of the invented names of this repository's tests and docs (ALLOWED_HOME_NAMES).
// "a" and "demo" are only in older test fixtures: they stay allowed so the history scan does not flag them.
export const ALLOWED_HOME_NAMES = ['alice', 'demo', 'a'];
export const PATTERNS = [
  ['IPv4 address', /\b(?!127\.0\.0\.1\b|0\.0\.0\.0\b)(?:\d{1,3}\.){3}\d{1,3}\b/],
  ['e-mail address', /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/],
  ['Windows home folder', /[A-Za-z]:[\\/]+Users[\\/]/i],
  ['macOS home folder', /\/Users\//],
  ['Linux home folder', new RegExp(`/home/(?!(?:${ALLOWED_HOME_NAMES.join('|')})(?![\\w-]))[A-Za-z0-9._-]+`)],
];

const SKIP_EXT = new Set(['.jpg', '.jpeg', '.gif', '.ico', '.webp', '.woff', '.woff2']);
const SKIP_DIRS = new Set(['.git', 'node_modules']);
const MAX_BYTES = 1024 * 1024;

export function listFiles(root) {
  try {
    const out = execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard'], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    return out.split('\0').filter(Boolean);
  } catch {
    const files = [];
    const walk = (dir) => {
      for (const name of readdirSync(path.join(root, dir))) {
        const rel = path.join(dir, name);
        if (statSync(path.join(root, rel)).isDirectory()) {
          if (!SKIP_DIRS.has(name)) walk(rel);
        } else files.push(rel);
      }
    };
    walk('');
    return files;
  }
}

export function readDenyList(root) {
  const file = path.join(root, DENY_FILE);
  if (!existsSync(file)) return [];
  return readFileSync(file, 'utf8').split(/\r?\n/).map((l) => l.trim()).filter((l) => l && !l.startsWith('#')).map((l) => l.toLowerCase());
}

// The text held in the chunks of a PNG file (keywords and values), one entry per line.
export function pngText(buf) {
  if (buf.length < 8 || buf.readUInt32BE(0) !== 0x89504e47) return '';
  const out = [];
  const inflate = (b) => {
    try {
      return inflateSync(b).toString('utf8');
    } catch {
      return '';
    }
  };
  for (let off = 8; off + 12 <= buf.length; ) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString('latin1', off + 4, off + 8);
    const data = buf.subarray(off + 8, Math.min(buf.length, off + 8 + len));
    if (type === 'tEXt') out.push(data.toString('latin1').replace(/\0/g, '\n'));
    else if (type === 'zTXt') {
      const k = data.indexOf(0);
      if (k >= 0) out.push(data.toString('latin1', 0, k), inflate(data.subarray(k + 2)));
    } else if (type === 'iTXt') {
      // keyword NUL, compression flag, compression method, language tag NUL, translated keyword NUL, text
      const k = data.indexOf(0);
      if (k >= 0 && k + 2 < data.length) {
        const flag = data[k + 1];
        const lang = data.indexOf(0, k + 3);
        const translated = lang >= 0 ? data.indexOf(0, lang + 1) : -1;
        if (translated >= 0) {
          const body = data.subarray(translated + 1);
          out.push(data.toString('utf8', 0, k), data.toString('utf8', k + 3, lang), data.toString('utf8', lang + 1, translated), flag ? inflate(body) : body.toString('utf8'));
        }
      }
    } else if (type === 'eXIf') out.push(data.toString('latin1'));
    if (type === 'IEND') break;
    off += 12 + len;
  }
  return out.join('\n');
}

// Returns [{ file, line, what }] for one text. `label` names it, `suffix` is added to what.
function scanText(label, text, deny, suffix = '') {
  const hits = [];
  // The name itself must be clean too (line 0).
  [label, ...text.split(/\r?\n/)].forEach((line, i) => {
    for (const [what, re] of PATTERNS) if (re.test(line)) hits.push({ file: label, line: i, what: what + (i ? suffix : '') });
    const lower = line.toLowerCase();
    deny.forEach((word, n) => {
      if (lower.includes(word)) hits.push({ file: label, line: i, what: `deny-list entry #${n + 1}${i ? suffix : ''}` });
    });
  });
  return hits;
}

const isPng = (name) => path.extname(name).toLowerCase() === '.png';

// The text of a file's bytes to scan, or null when it is not scanned.
function textOf(name, buf) {
  if (SKIP_EXT.has(path.extname(name).toLowerCase())) return null;
  return isPng(name) ? pngText(buf) : buf.toString('utf8');
}

// Returns [{ file, line, what }]. A hit on the deny-list names its entry number, never its text.
export function scan(root, { files = listFiles(root), deny = readDenyList(root) } = {}) {
  const hits = [];
  for (const rel of files) {
    const norm = rel.split(path.sep).join('/');
    if (norm === DENY_FILE) continue;
    const full = path.join(root, rel);
    let text;
    try {
      if (statSync(full).size > MAX_BYTES) continue;
      text = textOf(rel, readFileSync(full));
    } catch {
      continue;
    }
    hits.push(...scanText(norm, text ?? '', deny, isPng(rel) ? ' (PNG metadata)' : ''));
  }
  return hits;
}

// Every file version (blob), commit message and commit e-mail address reachable from any ref of the git repository at `root`.
// Hits are labelled "history:<path>@<object>". A commit e-mail that is not a GitHub noreply address is a hit too: it is published with the history.
export function scanHistory(root, { deny = readDenyList(root) } = {}) {
  const git = (args, input) => execFileSync('git', args, { cwd: root, input, maxBuffer: 1 << 30, stdio: ['pipe', 'pipe', 'ignore'] });
  const names = new Map();
  const oids = [];
  for (const line of git(['rev-list', '--objects', '--all']).toString('utf8').split('\n')) {
    if (!line) continue;
    const [oid, ...name] = line.split(' ');
    oids.push(oid);
    if (name.length) names.set(oid, name.join(' '));
  }
  const buf = git(['cat-file', '--batch'], oids.join('\n') + '\n');
  const hits = [];
  for (let pos = 0; pos < buf.length; ) {
    const nl = buf.indexOf(10, pos);
    const [oid, type, size] = buf.toString('latin1', pos, nl).split(' ');
    if (type === 'missing') {
      pos = nl + 1;
      continue;
    }
    const body = buf.subarray(nl + 1, nl + 1 + Number(size));
    pos = nl + 1 + Number(size) + 1;
    const short = oid.slice(0, 8);
    if (type === 'blob') {
      const name = names.get(oid) || oid;
      const text = body.length > MAX_BYTES ? null : textOf(name, body);
      if (name !== oid || text !== null) hits.push(...scanText(`history:${name}@${short}`, text ?? '', deny, isPng(name) ? ' (PNG metadata)' : ''));
    } else if (type === 'commit' || type === 'tag') {
      const text = body.toString('utf8');
      const head = text.split(/\r?\n\r?\n/, 1)[0];
      const message = text.slice(head.length);
      hits.push(...scanText(`history:${type}@${short}`, message, deny));
      deny.forEach((word, n) => {
        if (head.toLowerCase().includes(word)) hits.push({ file: `history:${type}@${short}`, line: 0, what: `deny-list entry #${n + 1} (commit header)` });
      });
      const mails = [...head.matchAll(/^(?:author|committer|tagger) .*<([^>]*)>/gm)].map((m) => m[1]);
      if (mails.some((mail) => !/noreply/i.test(mail))) hits.push({ file: `history:${type}@${short}`, line: 0, what: 'commit e-mail address (not a noreply address)' });
    }
  }
  return hits;
}

export function formatHits(hits) {
  return hits.map((h) => `${h.file}${h.line ? `:${h.line}` : ' (file name)'}  ${h.what}`).join('\n');
}

// Command line: node dev/leakcheck.mjs [--history]. Scans the repository this file lives in. Exit code 1 on a hit.
function main(argv) {
  const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
  const history = argv.includes('--history');
  const unknown = argv.filter((a) => a !== '--history');
  if (unknown.length) {
    console.error('usage: node dev/leakcheck.mjs [--history]');
    return 2;
  }
  const hits = [...scan(root), ...(history ? scanHistory(root) : [])];
  console.log(hits.length ? `private values found:\n${formatHits(hits)}` : `no private values found${history ? ' (files and git history)' : ''}`);
  return hits.length ? 1 : 0;
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) process.exitCode = main(process.argv.slice(2));