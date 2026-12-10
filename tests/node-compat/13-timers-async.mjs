// Node.js compatibility test: node:timers, timers/promises, async_hooks, perf_hooks, diagnostics_channel
import assert from 'node:assert/strict';
import timers from 'node:timers';
import timersPromises from 'node:timers/promises';
import { AsyncLocalStorage } from 'node:async_hooks';
import { performance } from 'node:perf_hooks';
import diagnosticsChannel from 'node:diagnostics_channel';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [13-timers-async] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('process.nextTick, queueMicrotask, Promise, setTimeout ordering', async () => {
  const order = [];
  await new Promise((resolve) => {
    setTimeout(() => {
      setTimeout(() => {
        order.push('timeout');
        resolve();
      }, 5);
      queueMicrotask(() => order.push('microtask'));
      Promise.resolve().then(() => order.push('promise'));
      process.nextTick(() => order.push('nextTick'));
      order.push('sync');
    }, 0);
  });
  assert.strictEqual(order[0], 'sync');
  assert.strictEqual(order[1], 'nextTick');
  // microtask & promise both run before timeout
  assert.ok(order.indexOf('microtask') < order.indexOf('timeout'));
  assert.ok(order.indexOf('promise') < order.indexOf('timeout'));
  assert.strictEqual(order[order.length - 1], 'timeout');
});

await check('setTimeout/clearTimeout, setInterval/clearInterval, setImmediate/clearImmediate', async () => {
  let cancelledFired = false;
  const t = timers.setTimeout(() => {
    cancelledFired = true;
  }, 5);
  timers.clearTimeout(t);

  let immCancelled = false;
  const im = timers.setImmediate(() => {
    immCancelled = true;
  });
  timers.clearImmediate(im);

  let immFired = false;
  await new Promise((resolve) => {
    timers.setImmediate(() => {
      immFired = true;
      resolve();
    });
  });

  let ticks = 0;
  await new Promise((resolve) => {
    const iv = timers.setInterval(() => {
      ticks++;
      if (ticks === 3) {
        timers.clearInterval(iv);
        resolve();
      }
    }, 3);
  });

  await timersPromises.setTimeout(15);
  assert.strictEqual(cancelledFired, false);
  assert.strictEqual(immCancelled, false);
  assert.strictEqual(immFired, true);
  assert.strictEqual(ticks, 3);
});

await check('timers/promises setTimeout & setImmediate return values', async () => {
  const v1 = await timersPromises.setTimeout(5, 'resolved-val');
  assert.strictEqual(v1, 'resolved-val');
  const v2 = await timersPromises.setImmediate('imm-val');
  assert.strictEqual(v2, 'imm-val');
});

await check('AsyncLocalStorage nested run(), enterWith(), propagation across await/setTimeout/Promise.then', async () => {
  const als = new AsyncLocalStorage();
  assert.strictEqual(als.getStore(), undefined);

  const results = [];
  await als.run({ reqId: 'outer' }, async () => {
    results.push(als.getStore().reqId);

    await Promise.resolve().then(() => {
      results.push(`then:${als.getStore().reqId}`);
    });

    await new Promise((resolve) => {
      setTimeout(() => {
        results.push(`timer:${als.getStore().reqId}`);
        resolve();
      }, 5);
    });

    als.run({ reqId: 'inner' }, () => {
      results.push(`nested:${als.getStore().reqId}`);
    });

    results.push(`after-nested:${als.getStore().reqId}`);
  });

  assert.strictEqual(als.getStore(), undefined);
  assert.deepStrictEqual(results, [
    'outer',
    'then:outer',
    'timer:outer',
    'nested:inner',
    'after-nested:outer',
  ]);

  // enterWith inside an isolated run scope
  const als2 = new AsyncLocalStorage();
  let enteredVal;
  als2.run('initial', () => {
    als2.enterWith('replaced');
    enteredVal = als2.getStore();
  });
  assert.strictEqual(enteredVal, 'replaced');
});

await check('perf_hooks performance.now, mark, measure', async () => {
  const t0 = performance.now();
  performance.mark('start-op');
  await timersPromises.setTimeout(5);
  performance.mark('end-op');
  const m = performance.measure('op-duration', 'start-op', 'end-op');
  const t1 = performance.now();

  assert.strictEqual(typeof t0, 'number');
  assert.ok(t1 >= t0);
  assert.strictEqual(m.name, 'op-duration');
  assert.strictEqual(typeof m.duration, 'number');
  assert.ok(m.duration >= 0);
});

await check('diagnostics_channel channel, subscribe, publish, unsubscribe', () => {
  const ch = diagnosticsChannel.channel('sunbeam:test-chan');
  assert.strictEqual(ch.hasSubscribers, false);

  const received = [];
  const sub = (msg, name) => {
    received.push([name, msg]);
  };
  ch.subscribe(sub);
  assert.strictEqual(ch.hasSubscribers, true);

  ch.publish({ value: 42 });
  assert.deepStrictEqual(received, [['sunbeam:test-chan', { value: 42 }]]);

  ch.unsubscribe(sub);
  assert.strictEqual(ch.hasSubscribers, false);
  ch.publish({ value: 99 });
  assert.strictEqual(received.length, 1);
});

console.log(`13-timers-async: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
