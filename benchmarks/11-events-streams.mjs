// Benchmark 11: node:events (100,000 emits) + node:stream (16MB piped through Transform -> PassThrough -> Writable)
import { EventEmitter } from 'node:events';
import { Readable, Transform, PassThrough, Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { performance } from 'node:perf_hooks';

const EMIT_COUNT = 100000;
const CHUNK_SIZE = 16384; // 16KB
const CHUNK_COUNT = 1024; // 16MB total

// Pre-build 16 distinct 16KB buffers reused across 1,024 chunks
const chunkTemplates = [];
for (let t = 0; t < 16; t++) {
  const b = Buffer.alloc(CHUNK_SIZE);
  for (let off = 0; off < CHUNK_SIZE; off += 4) {
    b.writeUInt32BE((Math.imul(t + 1, 2654435761) ^ off) >>> 0, off);
  }
  chunkTemplates.push(b);
}

const t0 = performance.now();

// Part 1: EventEmitter 100,000 emits with 2 listeners
const ee = new EventEmitter();
let evAcc = 0;
ee.on('tick', (a, b) => {
  evAcc = (evAcc + a + b) >>> 0;
});
ee.on('tick', (a, b) => {
  evAcc = (evAcc ^ (a * 3 + b)) >>> 0;
});

for (let i = 0; i < EMIT_COUNT; i++) {
  ee.emit('tick', i, i & 255);
}

// Part 2: Stream pipeline — 16MB in 1,024 x 16KB chunks
let produced = 0;
const src = new Readable({
  read() {
    if (produced >= CHUNK_COUNT) {
      this.push(null);
      return;
    }
    const chunk = chunkTemplates[produced & 15];
    produced++;
    this.push(chunk);
  },
});

const xform = new Transform({
  transform(chunk, _enc, cb) {
    // Pass transformed metadata/slice honestly without copying all 16KB byte-by-byte in JS
    cb(null, chunk);
  },
});

const pt = new PassThrough();

let totalBytes = 0;
let streamAcc = 0;
const sink = new Writable({
  write(chunk, _enc, cb) {
    totalBytes += chunk.length;
    if (chunk.length >= 4) {
      const w0 = chunk.readUInt32BE(0);
      const w1 = chunk.readUInt32BE(chunk.length - 4);
      streamAcc = (streamAcc + (w0 ^ w1)) >>> 0;
    }
    cb();
  },
});

await pipeline(src, xform, pt, sink);

const elapsed = performance.now() - t0;

const expectedBytes = CHUNK_SIZE * CHUNK_COUNT;
if (totalBytes !== expectedBytes) {
  throw new Error(`Stream byte count mismatch: got ${totalBytes}, expected ${expectedBytes}`);
}

const checksum = (evAcc ^ streamAcc ^ totalBytes) >>> 0;
const ops = EMIT_COUNT + CHUNK_COUNT;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
