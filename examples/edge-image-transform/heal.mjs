#!/usr/bin/env node
// Self-healing loop for the edge image worker.
//
//   npm run heal -- --logs=<file>              # any text containing the worker's cold-trap lines
//   npm run heal -- --from-cloudflare[=24]     # query Workers Logs for the last N hours (needs .env)
//   npm run heal -- ... --rebuild              # then rebuild the codecs (then `npm run deploy`)
//   npm run heal -- ... --pr                   # rebuild, run the e2e suite, open a PR (never deploys)
//
// The profile-shaken codecs are split: when an input needs code the training never covered, the
// cold half loads (once per isolate) and the worker logs `wasmshake.cold_load` with the stack.
// This maps each logged load back to the original function behind the trampoline (`wasmshake heal
// --secondary`, via verify-shake on the linked pair) and records it, plus everything it calls, in
// heal/<codec>.trace.json. build_codecs.mjs merges those traces, so the next deploy keeps that
// code in the hot half and the same input no longer needs the cold load.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '../..');
const BIN = path.join(ROOT, 'wasmshake');
const HEAL = path.join(HERE, 'heal');
const CODECS = [
  ['photon', 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm'],
  ['webp_enc', 'corpus/real-world/node_modules/@jsquash/webp/codec/enc/webp_enc_simd.wasm'],
  ['avif_enc', 'out/edge-image-deps/node_modules/@jsquash/avif/codec/enc/avif_enc.wasm'],
];

const args = process.argv.slice(2);
const opt = (name) => args.find((a) => a === `--${name}` || a.startsWith(`--${name}=`));
const val = (name, dflt) => { const a = opt(name); return a && a.includes('=') ? a.slice(a.indexOf('=') + 1) : dflt; };

async function cloudflareLogs(hours) {
  const { CLOUDFLARE_API_TOKEN: token, CLOUDFLARE_ACCOUNT_ID: account } = process.env;
  if (!token || !account) throw new Error('--from-cloudflare needs CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID (source the repo .env)');
  const to = Date.now(), from = to - hours * 3600_000;
  const res = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}/workers/observability/telemetry/query`, {
    method: 'POST',
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: JSON.stringify({
      queryId: 'wasmshake-cold-traps',
      timeframe: { from, to },
      view: 'events',
      limit: 2000,
      parameters: {
        filters: [
          { key: '$metadata.service', operation: 'eq', type: 'string', value: 'wasmshake-edge-image-transform' },
          // The worker logs JSON, which Workers Logs parses into top-level fields.
          { key: 'event', operation: 'eq', type: 'string', value: 'wasmshake.cold_load' },
        ],
      },
    }),
  });
  const body = await res.json();
  if (!res.ok || body.success === false) throw new Error(`Workers Logs query failed (${res.status}): ${JSON.stringify(body.errors ?? body).slice(0, 400)}`);
  const events = body.result?.events?.events ?? [];
  console.log(`Workers Logs: ${events.length} cold load(s) in the last ${hours}h`);
  return events.map((e) => `${e.source?.codec ?? ''} ${String(e.source?.stack ?? '').replace(/\n/g, ' ')}`).join('\n');
}

// --pr commits only the healed files, on a branch, without touching the checkout's branch or index,
// so those paths must start clean.
const OWNED = [path.relative(ROOT, HEAL), path.relative(ROOT, path.join(HERE, 'wasm'))];
const git = (...a) => execFileSync('git', a, { cwd: ROOT, encoding: 'utf8' }).trim();
if (opt('pr') && git('status', '--porcelain', '--', ...OWNED)) {
  console.error(`--pr needs ${OWNED.join(' and ')} to have no uncommitted changes`);
  process.exit(1);
}
if (opt('pr')) {
  git('fetch', '-q', 'origin', 'main');
  if (git('rev-parse', 'HEAD') !== git('rev-parse', 'origin/main')) {
    console.error('--pr needs HEAD to match origin/main, so the PR holds only the healed files');
    process.exit(1);
  }
}

let logs;
if (opt('logs')) logs = fs.readFileSync(val('logs'), 'utf8');
else if (opt('from-cloudflare')) logs = await cloudflareLogs(Number(val('from-cloudflare', '24')));
else { console.error('usage: npm run heal -- --logs=<file> | --from-cloudflare[=hours] [--rebuild | --pr]'); process.exit(2); }

// A logged event names its codec; give each codec only its own stacks (untagged lines go to all).
const tagOf = (line) => /"codec"\s*:\s*"(\w+)"/.exec(line)?.[1] ?? CODECS.find(([n]) => line.startsWith(`${n} `))?.[0];
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-heal-'));
fs.chmodSync(tmpDir, 0o700);
try {
  const logFile = path.join(tmpDir, 'cold.log');
  fs.mkdirSync(HEAL, { recursive: true });
  let changed = 0;
  for (const [name, orig] of CODECS) {
    fs.writeFileSync(logFile, logs.split('\n').filter((l) => (tagOf(l) ?? name) === name).join('\n'), { mode: 0o600 });
    const healed = path.join(HEAL, `${name}.trace.json`);
    const trace = fs.existsSync(healed) ? healed : path.join(ROOT, 'out/edge-image-build', `${name}.trace.json`);
    const out = execFileSync(BIN, ['heal', path.join(ROOT, orig), path.join(HERE, 'wasm', `${name}.wasm`),
      `--secondary=${path.join(HERE, 'wasm', `${name}_cold.wasm`)}`, `--trace=${trace}`, `--logs=${logFile}`, '-o', healed,
      '--host-table-calls'], { encoding: 'utf8' });
    const lines = out.trim().split('\n').filter((l) => !/not a site in this binary/.test(l));
    console.log(`${name}:\n  ${lines.join('\n  ')}`);
    if (/\+[1-9]\d* function/.test(out)) changed++;
  }

  if (!changed) {
    console.log('\nnothing to heal');
  } else if (opt('pr')) {
    const restore = () => { git('checkout', 'HEAD', '--', ...OWNED); git('clean', '-fq', '--', ...OWNED); };
    let verified = true;
    try {
      // build_codecs proves every codec with verify-shake; the e2e suite runs the real worker bundle.
      execFileSync(process.execPath, [path.join(HERE, 'build_codecs.mjs')], { stdio: 'inherit' });
      execFileSync(process.execPath, [path.join(HERE, 'verify_edge_worker.mjs')], { stdio: 'inherit' });
    } catch {
      restore();
      console.error('\nrebuild or e2e failed; healed files discarded, no PR opened');
      process.exitCode = 1;
      verified = false;
    }
    if (verified) {
      const branch = `heal/${new Date().toISOString().slice(0, 16).replace(/[-:T]/g, '')}`;
      const index = path.join(tmpDir, 'git-index');
      const env = { ...process.env, GIT_INDEX_FILE: index };
      const g = (...a) => execFileSync('git', a, { cwd: ROOT, encoding: 'utf8', env }).trim();
      g('read-tree', 'HEAD');
      g('add', '--', ...OWNED);
      const summary = `Heal edge codecs from ${opt('from-cloudflare') ? 'production cold loads' : 'logged stacks'}: ${changed} codec(s)`;
      const commit = g('commit-tree', g('write-tree'), '-p', 'HEAD', '-m', summary);
      git('push', 'origin', `${commit}:refs/heads/${branch}`);
      restore();
      const body = [
        'Automated self-heal of the edge image worker.',
        '',
        `Workers Logs recorded cold loads (code the training never covered), so \`wasmshake heal\` moved those functions, plus everything they call, into the hot half of ${changed} codec(s).`,
        '',
        '- Every rebuilt codec is proven fail-stop by `verify-shake`.',
        '- The edge e2e suite passed against the rebuilt worker bundle.',
        '',
        'Merge, then `npm run deploy` in `examples/edge-image-transform`.',
      ].join('\n');
      execFileSync('gh', ['pr', 'create', '--head', branch, '--base', 'main', '--title', summary, '--body', body], { cwd: ROOT, stdio: 'inherit' });
    }
  } else if (opt('rebuild')) {
    execFileSync(process.execPath, [path.join(HERE, 'build_codecs.mjs')], { stdio: 'inherit' });
    console.log('\nrebuilt with the healed traces; deploy with `npm run deploy`');
  } else {
    console.log('\nhealed traces written to heal/; rebuild with `node build_codecs.mjs` (or rerun with --rebuild), then `npm run deploy`');
  }
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
