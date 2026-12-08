// Benchmark 08: node:timers/promises + node:async_hooks (AsyncLocalStorage) — 4,000 concurrent isolated async contexts
import { setImmediate as setImmediatePromise } from 'node:timers/promises';
import { AsyncLocalStorage } from 'node:async_hooks';
import { performance } from 'node:perf_hooks';

const TASK_COUNT = 4000;
const als = new AsyncLocalStorage();

const t0 = performance.now();

const tasks = [];
for (let i = 0; i < TASK_COUNT; i++) {
  const taskId = i + 1;
  const token = (Math.imul(taskId, 2654435761) ^ 0x9e3779b9) >>> 0;
  tasks.push(
    als.run({ taskId, token }, async () => {
      const s1 = als.getStore();
      if (!s1 || s1.taskId !== taskId) {
        throw new Error(`ALS mismatch before await for task ${taskId}`);
      }
      const v = await setImmediatePromise(taskId * 3);
      const s2 = als.getStore();
      if (!s2 || s2.taskId !== taskId || s2.token !== token) {
        throw new Error(`ALS mismatch after setImmediate for task ${taskId}`);
      }
      await Promise.resolve();
      const s3 = als.getStore();
      if (!s3 || s3.taskId !== taskId) {
        throw new Error(`ALS mismatch after microtask for task ${taskId}`);
      }
      return (s3.token ^ v) >>> 0;
    })
  );
}

const results = await Promise.all(tasks);
const elapsed = performance.now() - t0;

if (als.getStore() !== undefined) {
  throw new Error('ALS store leaked to outer context');
}

let checksum = 0;
for (let i = 0; i < results.length; i++) {
  checksum = (checksum + results[i]) >>> 0;
}

const ops = TASK_COUNT;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
console.log(
  `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
