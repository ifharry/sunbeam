// Benchmark 06: node:http — live HTTP server on port 0, 32 concurrent clients x 20 requests = 640 JSON requests
import http from 'node:http';
import { performance } from 'node:perf_hooks';

const CONCURRENCY = 32;
const REQS_PER_CLIENT = 20;

const server = http.createServer((req, res) => {
  const url = req.url || '/';
  // Parse /item/<client>/<seq>
  const parts = url.split('/');
  const client = Number(parts[2] || 0);
  const seq = Number(parts[3] || 0);
  const hash = (Math.imul((client * 65537) ^ (seq * 2654435761), 16777619)) >>> 0;
  const body = JSON.stringify({ ok: true, client, seq, hash });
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
    const req = http.get(
      { host: '127.0.0.1', port, path: pathStr },
      (res) => {
        if (res.statusCode !== 200) {
          reject(new Error(`Unexpected HTTP status ${res.statusCode} for ${pathStr}`));
          return;
        }
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          try {
            const text = Buffer.concat(chunks).toString('utf8');
            resolve(JSON.parse(text));
          } catch (err) {
            reject(err);
          }
        });
      }
    );
    req.on('error', reject);
  });
}

try {
  const t0 = performance.now();

  const clientPromises = [];
  for (let c = 0; c < CONCURRENCY; c++) {
    clientPromises.push(
      (async () => {
        let localSum = 0;
        for (let s = 0; s < REQS_PER_CLIENT; s++) {
          const data = await httpGetJson(`/item/${c + 1}/${s + 1}`);
          if (!data.ok || data.client !== c + 1 || data.seq !== s + 1) {
            throw new Error(`Invalid JSON payload for client=${c + 1} seq=${s + 1}`);
          }
          localSum = (localSum + data.hash) >>> 0;
        }
        return localSum;
      })()
    );
  }

  const sums = await Promise.all(clientPromises);
  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < sums.length; i++) {
    checksum = (checksum + sums[i]) >>> 0;
  }

  const ops = CONCURRENCY * REQS_PER_CLIENT;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  await new Promise((resolve) => server.close(resolve));
}
