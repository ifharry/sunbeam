// Benchmark 04: node:zlib — 64 concurrent async gzip+gunzip on 64KB payloads + 32 sync gzipSync/gunzipSync
import zlib from 'node:zlib';
import { performance } from 'node:perf_hooks';

function gzipAsync(buf) {
  return new Promise((resolve, reject) => {
    zlib.gzip(buf, (err, out) => (err ? reject(err) : resolve(out)));
  });
}

function gunzipAsync(buf) {
  return new Promise((resolve, reject) => {
    zlib.gunzip(buf, (err, out) => (err ? reject(err) : resolve(out)));
  });
}

function sampleWordsHash(buf) {
  const w0 = buf.readUInt32BE(0);
  const w1 = buf.readUInt32BE(buf.length >>> 2);
  const w2 = buf.readUInt32BE(buf.length >>> 1);
  const w3 = buf.readUInt32BE(buf.length - 4);
  return (Math.imul(w0 ^ w1 ^ w2 ^ w3 ^ buf.length, 16777619)) >>> 0;
}

// Build 64KB structured JSON-lines text payload
const lines = [];
for (let i = 0; i < 640; i++) {
  lines.push(
    `{"id":${i},"service":"api-gateway","status":${200 + (i % 5)},"latency_ms":${(i * 17) % 1000},"msg":"request processed cleanly for user_${i % 37}"}`
  );
}
const baseText = lines.join('\n');
const payload64k = Buffer.from(baseText, 'utf8').subarray(0, 65536);

// Pre-build 64 slightly varied 64KB buffers so each task compresses distinct data
const ASYNC_COUNT = 64;
const SYNC_COUNT = 32;
const payloads = [];
for (let i = 0; i < ASYNC_COUNT; i++) {
  const b = Buffer.from(payload64k);
  b[0] = 65 + (i % 26);
  b[b.length - 1] = 48 + (i % 10);
  payloads.push(b);
}

const t0 = performance.now();

// 1. 64 concurrent async gzip + gunzip via Promise.all
const asyncResults = await Promise.all(
  payloads.map(async (buf, idx) => {
    const gz = await gzipAsync(buf);
    const out = await gunzipAsync(gz);
    if (!out.equals(buf)) {
      throw new Error(`Async zlib roundtrip mismatch at ${idx}`);
    }
    return sampleWordsHash(out);
  })
);

// 2. 32 sync gzipSync + gunzipSync
let syncAcc = 0;
for (let i = 0; i < SYNC_COUNT; i++) {
  const buf = payloads[i];
  const gz = zlib.gzipSync(buf);
  const out = zlib.gunzipSync(gz);
  if (!out.equals(buf)) {
    throw new Error(`Sync zlib roundtrip mismatch at ${i}`);
  }
  syncAcc = (syncAcc ^ sampleWordsHash(out)) >>> 0;
}

const elapsed = performance.now() - t0;

let checksum = syncAcc;
for (let i = 0; i < asyncResults.length; i++) {
  checksum = (checksum + asyncResults[i]) >>> 0;
}

const ops = (ASYNC_COUNT + SYNC_COUNT) * 2;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
