// Benchmark 09: node:buffer — 50,000 ops (from/toString hex+base64, concat, indexOf, equals, fill, swap32, read/writeUInt32BE)
import { Buffer } from 'node:buffer';
import { performance } from 'node:perf_hooks';

// 5,000 iterations x 10 distinct Buffer ops = 50,000 ops
const ITERS = 5000;
const needle = Buffer.from('BEAM', 'utf8');
const suffix = Buffer.from('-suffix-01234567', 'utf8');
const scratch = Buffer.alloc(32);

const t0 = performance.now();

let checksum = 0;
for (let i = 0; i < ITERS; i++) {
  const b1 = Buffer.from(`payload-${i}-SUNBEAM-data-${i & 255}`, 'utf8');
  const hex = b1.toString('hex');
  const fromHex = Buffer.from(hex, 'hex');
  const b64 = fromHex.toString('base64');
  const fromB64 = Buffer.from(b64, 'base64');
  const eq = fromB64.equals(b1) ? 1 : 0;
  const combined = Buffer.concat([fromB64, suffix]);
  const pos = combined.indexOf(needle);

  scratch.fill((i & 0x7f) + 1);
  scratch.writeUInt32BE((i * 2654435761) >>> 0, 0);
  scratch.writeUInt32BE((pos * 16777619) >>> 0, 4);
  scratch.swap32();
  const r0 = scratch.readUInt32BE(0);
  const r1 = scratch.readUInt32BE(4);

  checksum = (checksum + eq + pos + combined.length + r0 + r1) >>> 0;
}

const elapsed = performance.now() - t0;
const ops = ITERS * 10;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
