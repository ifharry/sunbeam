// Benchmark 02: node:worker_threads (Worker + MessageChannel) — 16 concurrent worker pipelines exchanging 50,000 messages
import { Worker, MessageChannel, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { fileURLToPath } from 'node:url';
import { performance } from 'node:perf_hooks';

if (!isMainThread) {
  const { workerId, messagesPerWorker } = workerData;
  const { port1, port2 } = new MessageChannel();
  let handled = 0;

  port2.on('message', (msg) => {
    const outVal = (Math.imul(msg.val ^ workerId, 16777619) + msg.seq) >>> 0;
    parentPort.postMessage({ seq: msg.seq, val: outVal });
    handled++;
    if (handled >= messagesPerWorker) {
      port1.close();
      port2.close();
      parentPort.close();
    }
  });

  parentPort.on('message', (msg) => {
    port1.postMessage(msg);
  });
} else {
  const WORKER_COUNT = 16;
  // 16 workers * 1563 round-trips * 2 directions = 50,016 worker messages (+ 25,008 internal MessageChannel hops)
  const ROUND_TRIPS = 1563;
  const WINDOW = 16;
  const scriptPath = fileURLToPath(import.meta.url);

  const t0 = performance.now();

  const workerPromises = [];
  for (let wIdx = 0; wIdx < WORKER_COUNT; wIdx++) {
    const workerId = wIdx + 1;
    workerPromises.push(
      new Promise((resolve, reject) => {
        const w = new Worker(scriptPath, {
          workerData: { workerId, messagesPerWorker: ROUND_TRIPS },
        });
        let sent = 0;
        let received = 0;
        let acc = 0;
        let exited = false;
        let settled = false;

        const pump = () => {
          while (sent < ROUND_TRIPS && sent - received < WINDOW) {
            const seq = sent + 1;
            const val = ((workerId * 1315423911) ^ (seq * 2654435761)) >>> 0;
            w.postMessage({ seq, val });
            sent++;
          }
        };

        const maybeDone = () => {
          if (!settled && received === ROUND_TRIPS && exited) {
            settled = true;
            resolve(acc);
          }
        };

        w.on('message', (reply) => {
          acc = (acc + reply.val) >>> 0;
          received++;
          if (sent < ROUND_TRIPS) {
            pump();
          } else {
            maybeDone();
          }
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
            reject(new Error(`Worker ${workerId} exited with code ${code}`));
            return;
          }
          exited = true;
          maybeDone();
        });

        pump();
      })
    );
  }

  const partialSums = await Promise.all(workerPromises);
  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < partialSums.length; i++) {
    checksum = (checksum + partialSums[i]) >>> 0;
  }

  const ops = WORKER_COUNT * ROUND_TRIPS * 2;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
}
