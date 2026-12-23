#!/usr/bin/env node
// Decode HEIC files the profile never saw with the original libheif and with shaken builds, and
// compare the decoded RGBA pixels. Each decode runs in a fresh instance.
//   node scripts/heic_unseen.mjs <dir-of-heic-files> name=path.wasm [name=path.wasm ...]
// Outcomes per file: same (identical pixels), trap (WebAssembly.RuntimeError), WRONG (decoded but
// different pixels). Files the original itself cannot decode are skipped.
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const HEIF = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm');
const require = createRequire(import.meta.url);
const factory = require(path.join(HEIF, 'libheif.js'));
const [dir, ...specs] = process.argv.slice(2);
const builds = [['original', path.join(HEIF, 'libheif.wasm')], ...specs.map((s) => s.split('='))]
  .map(([name, p]) => ({ name, mod: new WebAssembly.Module(fs.readFileSync(p)), bytes: fs.statSync(p).size }));

// Emscripten runs parts of a decode from callbacks, so a trap can escape as an uncaught
// exception: route it to the decode in flight.
let onTrap = null;
process.on('uncaughtException', (e) => {
  if (e instanceof WebAssembly.RuntimeError && onTrap) onTrap(e); else throw e;
});

function decode(mod, buf) {
  return new Promise((resolve) => {
    onTrap = (e) => resolve({ trap: e.message });
    decodeInner(mod, buf).then(resolve);
  });
}

async function decodeInner(mod, buf) {
  try {
    const lib = factory({
      instantiateWasm(imports, cb) {
        const inst = new WebAssembly.Instance(mod, imports);
        cb(inst, mod);
        return inst.exports;
      },
    });
    const img = new lib.HeifDecoder().decode(buf)[0];
    if (!img) return { error: 'no image' };
    const w = img.get_width(), h = img.get_height();
    const data = new Uint8ClampedArray(w * h * 4);
    await new Promise((res, rej) => img.display({ data, width: w, height: h }, (d) => (d ? res() : rej(new Error('display failed')))));
    return { w, h, sha: crypto.createHash('sha256').update(data).digest('hex') };
  } catch (e) {
    return e instanceof WebAssembly.RuntimeError ? { trap: e.message } : { error: String(e.message || e) };
  }
}

const files = fs.readdirSync(dir).filter((f) => /\.hei[cf]$/i.test(f)).sort();
const tally = Object.fromEntries(builds.slice(1).map((b) => [b.name, { same: 0, trap: 0, wrong: 0 }]));
let skipped = 0;
for (const f of files) {
  const buf = new Uint8Array(fs.readFileSync(path.join(dir, f)));
  const ref = await decode(builds[0].mod, buf);
  if (!ref.sha) { skipped++; continue; }
  const row = [f.padEnd(26), `${ref.w}x${ref.h}`.padEnd(10)];
  for (const b of builds.slice(1)) {
    const r = await decode(b.mod, buf);
    const k = r.sha === ref.sha ? 'same' : r.trap ? 'trap' : 'wrong';
    tally[b.name][k]++;
    row.push(`${b.name}=${k === 'wrong' ? 'WRONG' : k}`);
  }
  console.log(row.join(' '));
}
console.log(`\n${files.length - skipped} files decoded by the original (${skipped} skipped)`);
for (const b of builds) console.log(`${b.name.padEnd(10)} ${(b.bytes / 1024).toFixed(0).padStart(6)} KiB  ${b.name in tally ? `same=${tally[b.name].same} trap=${tally[b.name].trap} WRONG=${tally[b.name].wrong}` : '(reference)'}`);
