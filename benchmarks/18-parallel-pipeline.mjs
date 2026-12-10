// Benchmark 18: node:fs/promises + node:crypto + node:zlib — 64-way concurrent multi-stage pipeline
// Creates 64 real 16KB files, then concurrently reads each file, derives a PBKDF2-SHA256 key,
// gzips+gunzips (file + derivedKey), and verifies exact byte-for-byte integrity and checksum!
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import util from 'node:util';
import { performance } from 'node:perf_hooks';

const pbkdf2Async = util.promisify(crypto.pbkdf2);
const gzipAsync = util.promisify(zlib.gzip);
const gunzipAsync = util.promisify(zlib.gunzip);

const FILE_COUNT = 64;
const PBKDF2_ITERS = 10000;

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'sunbeam-bench-pipe-'));
const filePaths = [];

try {
  // Setup: create 64 deterministic ~16KB structured files
  const bodyLines = [];
  for (let l = 0; l < 180; l++) {
    bodyLines.push(`{"line":${l},"service":"ingest","ok":true,"val":${(l * 131) % 997},"msg":"pipeline_record_${l & 31}"}`);
  }
  const baseBody = bodyLines.join('\n');

  for (let i = 0; i < FILE_COUNT; i++) {
    const fp = path.join(tmpDir, `doc-${String(i).padStart(3, '0')}.jsonl`);
    filePaths.push(fp);
    fs.writeFileSync(fp, `DOC:${i}:${i * 73}\n${baseBody}\n`, 'utf8');
  }

  const t0 = performance.now();

  const results = await Promise.all(
    filePaths.map(async (fp, idx) => {
      const data = await fsp.readFile(fp);
      const dk = await pbkdf2Async(data.subarray(0, 128), `pipe-salt-${idx}`, PBKDF2_ITERS, 32, 'sha256');
      const combined = Buffer.concat([data, dk]);
      const gz = await gzipAsync(combined);
      const ungz = await gunzipAsync(gz);
      if (!ungz.equals(combined)) {
        throw new Error(`Pipeline roundtrip mismatch for file ${idx}`);
      }
      const w0 = data.readUInt32BE(0);
      const w1 = data.readUInt32BE(data.length >>> 1);
      const k0 = dk.readUInt32BE(0);
      const k7 = dk.readUInt32BE(28);
      return (Math.imul(w0 ^ w1 ^ k0 ^ k7 ^ ungz.length, 16777619) + idx) >>> 0;
    })
  );

  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < results.length; i++) {
    checksum = (checksum + results[i]) >>> 0;
  }

  const ops = FILE_COUNT * 4; // 64 readFile + 64 pbkdf2 + 64 gzip + 64 gunzip
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
