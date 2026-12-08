// Benchmark 15: node:worker_threads — 1,024 concurrent Workers fan-out (real Node.js API, zero OTP shortcuts)
import { Worker, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { fileURLToPath } from 'node:url';
import { performance } from 'node:perf_hooks';

function computeWork(id, seed, rounds) {
  let h = (seed ^ (id * 2654435761)) >>> 0;
  for (let i = 0; i < rounds; i++) {
    h = Math.imul(h ^ (i + 1), 16777619) >>> 0;
    h = ((h << 13) | (h >>> 19)) >>> 0;
    h = (h + id + i) >>> 0;
  }
  return h;
}

if (!isMainThread) {
  const { id, seed, rounds } = workerData;
  const hash = computeWork(id, seed, rounds);
  parentPort.postMessage({ id, hash });
} else {
  const WORKER_COUNT = 1024;
  const ROUNDS = 500;
  const scriptPath = fileURLToPath(import.meta.url);

  const t0 = performance.now();
  const promises = [];
  for (let i = 0; i < WORKER_COUNT; i++) {
    promises.push(
      new Promise((resolve, reject) => {
        const w = new Worker(scriptPath, {
          workerData: { id: i + 1, seed: 0x811c9dc5, rounds: ROUNDS },
        });
        let msgResult = null;
        let exited = false;
        let settled = false;
        const maybeDone = () => {
          if (!settled && msgResult !== null && exited) {
            settled = true;
            resolve(msgResult);
          }
        };
        w.on('message', (msg) => {
          msgResult = msg;
          maybeDone();
        });
        w.on('error', (err) => {
          if (!settled) {
            settled = true;
            reject(err);
          }
        });
        w.on('exit', (code) => {
          if (code !== 0 && !settled) {
            settled = true;
            reject(new Error(`Worker ${i + 1} exited with code ${code}`));
            return;
          }
          exited = true;
          maybeDone();
        });
      })
    );
  }

  const results = await Promise.all(promises);
  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < results.length; i++) {
    checksum = (checksum + results[i].hash) >>> 0;
    checksum = (checksum ^ Math.imul(results[i].id, 2246822519)) >>> 0;
  }

  const ops = WORKER_COUNT;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
}
