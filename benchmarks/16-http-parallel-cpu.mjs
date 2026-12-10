// Benchmark 16: node:http — 16-core parallel CPU-bound HTTP server (/compute: pbkdf2Sync + gzipSync + JSON)
// 100% standard unmodified Node.js code (zero OTP shortcuts): 32 concurrent clients x 4 requests = 128 requests.
import http from 'node:http';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { performance } from 'node:perf_hooks';

const CONCURRENCY = 32;
const REQS_PER_CLIENT = 4;
const PBKDF2_ITERS = 8000;

const payloadTemplate = 'sunbeam-parallel-http-cpu-workload-record-0123456789abcdef\n'.repeat(36); // ~2KB

const server = http.createServer((req, res) => {
  const url = req.url || '/';
  const parts = url.split('/');
  const client = Number(parts[2] || 0);
  const seq = Number(parts[3] || 0);

  const dk = crypto.pbkdf2Sync(`client-${client}-seq-${seq}`, `salt-${client}`, PBKDF2_ITERS, 32, 'sha256');
  const dkHex = dk.toString('hex');
  const raw = Buffer.from(`${client}:${seq}:${dkHex}\n${payloadTemplate}`, 'utf8');
  const gz = zlib.gzipSync(raw);
  if (gz.length < 2 || gz[0] !== 0x1f || gz[1] !== 0x8b || gz.length >= raw.length) {
    res.writeHead(500);
    res.end('invalid gzip');
    return;
  }

  const w0 = dk.readUInt32BE(0);
  const w7 = dk.readUInt32BE(28);
  const hash = (Math.imul(w0 ^ w7 ^ raw.length, 16777619) + client * 31 + seq) >>> 0;
  const body = JSON.stringify({ ok: true, client, seq, dkPrefix: dkHex.slice(0, 16), rawLen: raw.length, hash });

  res.writeHead(200, {
    'Content-Type': 'application/json',
    'Content-Length': Buffer.byteLength(body),
  });
  res.end(body);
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

  const clientTasks = [];
  for (let c = 0; c < CONCURRENCY; c++) {
    clientTasks.push(
      (async () => {
        let localAcc = 0;
        for (let s = 0; s < REQS_PER_CLIENT; s++) {
          const data = await httpGetJson(`/compute/${c + 1}/${s + 1}`);
          if (!data.ok || data.client !== c + 1 || data.seq !== s + 1 || data.dkPrefix.length !== 16) {
            throw new Error(`Invalid /compute payload for client=${c + 1} seq=${s + 1}`);
          }
          localAcc = (localAcc + data.hash) >>> 0;
        }
        return localAcc;
      })()
    );
  }

  const results = await Promise.all(clientTasks);
  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < results.length; i++) {
    checksum = (checksum + results[i]) >>> 0;
  }

  const ops = CONCURRENCY * REQS_PER_CLIENT;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  await new Promise((resolve) => server.close(resolve));
}
