// Benchmark 12: JSON.parse/stringify + node:util (format, isDeepStrictEqual, TextEncoder, TextDecoder)
import util from 'node:util';
import { performance } from 'node:perf_hooks';

const ITERS = 5000;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

const templateA = {
  id: 42,
  name: 'sunbeam-service',
  active: true,
  tags: ['beam', 'otp29', 'node24', 'jit'],
  metrics: { latency: 1.25, errors: 0, region: 'us-west-2' },
};

const templateB = {
  id: 42,
  name: 'sunbeam-service',
  active: true,
  tags: ['beam', 'otp29', 'node24', 'jit'],
  metrics: { latency: 1.25, errors: 0, region: 'us-west-2' },
};

const t0 = performance.now();

let checksum = 0;
for (let i = 0; i < ITERS; i++) {
  const payload = {
    seq: i,
    user: `user_${i & 63}`,
    ok: (i & 1) === 0,
    scores: [i, i + 1, i + 2, i * 3],
    meta: { env: 'prod', version: 29, nested: { key: `k-${i & 15}` } },
  };
  const json = JSON.stringify(payload);
  const parsed = JSON.parse(json);

  const formatted = util.format('seq=%d user=%s len=%d', parsed.seq, parsed.user, json.length);
  const encoded = encoder.encode(formatted);
  const decoded = decoder.decode(encoded);
  const eq = util.isDeepStrictEqual(templateA, templateB) ? 1 : 0;

  const h = (json.length + parsed.scores[3] + encoded.length + decoded.length + eq) >>> 0;
  checksum = (Math.imul(checksum ^ h, 16777619) + i) >>> 0;
}

const elapsed = performance.now() - t0;
const ops = ITERS * 6;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
