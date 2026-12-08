// Benchmark 10: node:path, node:url, node:querystring — 20,000 ops
import path from 'node:path';
import { URL, URLSearchParams } from 'node:url';
import querystring from 'node:querystring';
import { performance } from 'node:perf_hooks';

// 2,500 iterations x 8 distinct ops = 20,000 ops
const ITERS = 2500;

const t0 = performance.now();

let checksum = 0;
for (let i = 0; i < ITERS; i++) {
  const joined = path.join('/var/app', 'services', `svc-${i & 31}`, '..', 'handlers', `item_${i}.json`);
  const norm = path.normalize(`/a/b/../c/./d/file_${i}.mjs`);
  const resolved = path.resolve('/srv/data', './nested', `../bucket_${i & 15}`, `doc_${i}.txt`);
  const parsed = path.parse(joined);

  const u = new URL(`https://api.example.com:8443/v2/items/${i}?filter=active&page=${i & 63}&tag=ts%20beam#sec${i & 7}`);
  const params = new URLSearchParams(u.search);
  params.append('sort', 'desc');
  const qsStr = querystring.stringify({ id: String(i), name: `user ${i & 15}`, ok: 'true' });
  const qsParsed = querystring.parse(qsStr);

  const h =
    (joined.length +
      norm.length +
      resolved.length +
      parsed.base.length +
      parsed.ext.length +
      u.hostname.length +
      u.pathname.length +
      params.get('page').length +
      qsParsed.name.length +
      qsStr.length) >>>
    0;

  checksum = (Math.imul(checksum ^ h, 16777619) + i) >>> 0;
}

const elapsed = performance.now() - t0;
const ops = ITERS * 8;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
