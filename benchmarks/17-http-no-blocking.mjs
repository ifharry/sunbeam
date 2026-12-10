// Benchmark 17: node:http — No Event-Loop Blocking under Heavy Sync CPU Load
// Standard HTTP server with /heavy (pbkdf2Sync 50,000 iters) + /ping (lightweight JSON).
// Simultaneously fires 16 /heavy + 64 /ping requests; measures total elapsed AND /ping p95/max latency!
import http from 'node:http';
import crypto from 'node:crypto';
import { performance } from 'node:perf_hooks';

const HEAVY_COUNT = 16;
const PING_COUNT = 64;
const HEAVY_ITERS = 50000;

const server = http.createServer((req, res) => {
  const url = req.url || '/';
  if (url.startsWith('/heavy/')) {
    const id = Number(url.slice(7) || 0);
    const dk = crypto.pbkdf2Sync(`heavy-pass-${id}`, `heavy-salt-${id}`, HEAVY_ITERS, 32, 'sha256');
    const hash = (dk.readUInt32BE(0) ^ dk.readUInt32BE(28) ^ Math.imul(id, 2654435761)) >>> 0;
    const body = JSON.stringify({ ok: true, kind: 'heavy', id, hash });
    res.writeHead(200, {
      'Content-Type': 'application/json',
      'Content-Length': Buffer.byteLength(body),
    });
    res.end(body);
    return;
  }

  if (url.startsWith('/ping/')) {
    const seq = Number(url.slice(6) || 0);
    const hash = (Math.imul(seq, 16777619) ^ 0x5a5a5a5a) >>> 0;
    const body = JSON.stringify({ ok: true, kind: 'ping', seq, hash });
    res.writeHead(200, {
      'Content-Type': 'application/json',
      'Content-Length': Buffer.byteLength(body),
    });
    res.end(body);
    return;
  }

  res.writeHead(404);
  res.end('not found');
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const { port } = server.address();

function httpGetJson(pathStr) {
  return new Promise((resolve, reject) => {
    const req = http.get({ host: '127.0.0.1', port, path: pathStr }, (res) => {
      if (res.statusCode !== 200) {
        reject(new Error(`Unexpected HTTP status ${res.statusCode} for ${pathStr}`));
        return;
      }
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
        } catch (err) {
          reject(err);
        }
      });
    });
    req.on('error', reject);
  });
}

try {
  const t0 = performance.now();

  const heavyPromises = [];
  for (let i = 1; i <= HEAVY_COUNT; i++) {
    heavyPromises.push(httpGetJson(`/heavy/${i}`));
  }

  // Launch 64 /ping requests concurrently alongside the 16 /heavy requests
  const pingLatencies = [];
  const pingPromises = [];
  for (let i = 1; i <= PING_COUNT; i++) {
    pingPromises.push(
      (async () => {
        const p0 = performance.now();
        const data = await httpGetJson(`/ping/${i}`);
        const dt = performance.now() - p0;
        pingLatencies.push(dt);
        return data;
      })()
    );
  }

  const [heavyResults, pingResults] = await Promise.all([
    Promise.all(heavyPromises),
    Promise.all(pingPromises),
  ]);
  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < heavyResults.length; i++) {
    const r = heavyResults[i];
    if (!r.ok || r.kind !== 'heavy') throw new Error(`Bad heavy response ${i}`);
    checksum = (checksum + r.hash) >>> 0;
  }
  for (let i = 0; i < pingResults.length; i++) {
    const r = pingResults[i];
    if (!r.ok || r.kind !== 'ping') throw new Error(`Bad ping response ${i}`);
    checksum = (checksum + r.hash) >>> 0;
  }

  pingLatencies.sort((a, b) => a - b);
  const p95Idx = Math.min(pingLatencies.length - 1, Math.floor(pingLatencies.length * 0.95));
  const pingP95 = pingLatencies[p95Idx];
  const pingMax = pingLatencies[pingLatencies.length - 1];

  const ops = HEAVY_COUNT + PING_COUNT;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec} ping_p95_ms=${pingP95.toFixed(2)} ping_max_ms=${pingMax.toFixed(2)}`
  );
} finally {
  await new Promise((resolve) => server.close(resolve));
}
