// Node.js compatibility test: worker_threads, string_decoder, vm, v8, module, console
import assert from 'node:assert/strict';
import workerThreads, { MessageChannel, isMainThread } from 'node:worker_threads';
import { StringDecoder } from 'node:string_decoder';
import vm from 'node:vm';
import v8 from 'node:v8';
import mod from 'node:module';
import { Console } from 'node:console';
import { Writable } from 'node:stream';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [15-worker-vm-v8-misc] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('worker_threads isMainThread, MessageChannel, MessagePort', async () => {
  assert.strictEqual(isMainThread, true);
  assert.strictEqual(workerThreads.isMainThread, true);

  const { port1, port2 } = new MessageChannel();
  const received = await new Promise((resolve) => {
    port2.once('message', (msg) => resolve(msg));
    port1.postMessage({ greeting: 'hello', nums: [1, 2, 3] });
  });
  assert.deepStrictEqual(received, { greeting: 'hello', nums: [1, 2, 3] });
  port1.close();
  port2.close();
});

await check('string_decoder split multi-byte UTF-8 emojis across buffers', () => {
  const decoder = new StringDecoder('utf8');
  // '🚀' is 4 bytes: F0 9F 9A 80; '€' is 3 bytes: E2 82 AC
  const rocket = Buffer.from('🚀', 'utf8');
  assert.strictEqual(rocket.length, 4);

  let out = '';
  out += decoder.write(rocket.subarray(0, 2)); // incomplete
  assert.strictEqual(out, '');
  out += decoder.write(rocket.subarray(2)); // completes 🚀
  assert.strictEqual(out, '🚀');

  const euro = Buffer.from([0xe2, 0x82, 0xac]);
  let euroOut = '';
  euroOut += decoder.write(euro.subarray(0, 1));
  euroOut += decoder.write(euro.subarray(1, 2));
  euroOut += decoder.end(euro.subarray(2));
  assert.strictEqual(euroOut, '€');
});

await check('node:vm runInNewContext, createContext, Script', () => {
  const res = vm.runInNewContext('x + y * 2', { x: 10, y: 5 });
  assert.strictEqual(res, 20);

  const ctx = vm.createContext({ count: 1 });
  const script = new vm.Script('count += 41; count');
  assert.strictEqual(script.runInContext(ctx), 42);
  assert.strictEqual(ctx.count, 42);
});

await check('node:v8 getHeapStatistics, serialize, deserialize', () => {
  const stats = v8.getHeapStatistics();
  assert.strictEqual(typeof stats.total_heap_size, 'number');
  assert.strictEqual(typeof stats.used_heap_size, 'number');
  assert.ok(stats.total_heap_size > 0);

  const original = { a: 1, b: 'text', c: [true, null, { nested: 3.14 }], d: new Date(1700000000000) };
  const buf = v8.serialize(original);
  assert.ok(Buffer.isBuffer(buf));
  const roundtrip = v8.deserialize(buf);
  assert.deepStrictEqual(roundtrip, original);
});

await check('node:module builtinModules & isBuiltin', () => {
  assert.ok(Array.isArray(mod.builtinModules));
  assert.ok(mod.builtinModules.includes('fs'));
  assert.ok(mod.builtinModules.includes('path'));
  assert.ok(mod.builtinModules.includes('http'));
  assert.strictEqual(mod.isBuiltin('fs'), true);
  assert.strictEqual(mod.isBuiltin('node:fs'), true);
  assert.strictEqual(mod.isBuiltin('node:path/posix'), true);
  assert.strictEqual(mod.isBuiltin('definitely-not-a-builtin-xyz'), false);
});

await check('node:console custom Console writing to Writable streams', () => {
  let outStr = '';
  let errStr = '';
  const outStream = new Writable({
    write(chunk, _enc, cb) {
      outStr += chunk.toString('utf8');
      cb();
    },
  });
  const errStream = new Writable({
    write(chunk, _enc, cb) {
      errStr += chunk.toString('utf8');
      cb();
    },
  });

  const c = new Console({ stdout: outStream, stderr: errStream });
  c.log('hello %s %d', 'console', 42);
  c.error('problem occurred');
  assert.strictEqual(outStr, 'hello console 42\n');
  assert.strictEqual(errStr, 'problem occurred\n');
});

console.log(`15-worker-vm-v8-misc: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
