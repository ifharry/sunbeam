// Node.js compatibility test: node:events
import assert from 'node:assert/strict';
import events, { EventEmitter, once } from 'node:events';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [03-events] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('EventEmitter on/emit/addListener/removeListener/off/removeAllListeners', () => {
  const ee = new EventEmitter();
  const seen = [];
  const fn1 = (a, b) => seen.push(['fn1', a, b]);
  const fn2 = (a) => seen.push(['fn2', a]);

  assert.strictEqual(ee.on('ping', fn1), ee);
  assert.strictEqual(ee.addListener('ping', fn2), ee);
  assert.strictEqual(ee.listenerCount('ping'), 2);
  assert.deepStrictEqual(ee.eventNames(), ['ping']);
  assert.deepStrictEqual(ee.listeners('ping'), [fn1, fn2]);

  assert.strictEqual(ee.emit('ping', 1, 2), true);
  assert.strictEqual(ee.emit('nonexistent'), false);
  assert.deepStrictEqual(seen, [['fn1', 1, 2], ['fn2', 1]]);

  ee.removeListener('ping', fn1);
  assert.strictEqual(ee.listenerCount('ping'), 1);
  ee.off('ping', fn2);
  assert.strictEqual(ee.listenerCount('ping'), 0);
  assert.strictEqual(ee.emit('ping', 3), false);

  ee.on('a', fn1);
  ee.on('b', fn2);
  ee.removeAllListeners('a');
  assert.strictEqual(ee.listenerCount('a'), 0);
  assert.strictEqual(ee.listenerCount('b'), 1);
  ee.removeAllListeners();
  assert.deepStrictEqual(ee.eventNames(), []);
});

await check('EventEmitter once, prependListener, prependOnceListener, rawListeners', () => {
  const ee = new EventEmitter();
  const order = [];

  ee.on('ev', () => order.push('normal'));
  ee.once('ev', () => order.push('once'));
  ee.prependListener('ev', () => order.push('prepend'));
  ee.prependOnceListener('ev', () => order.push('prependOnce'));

  const raw = ee.rawListeners('ev');
  assert.strictEqual(raw.length, 4);

  ee.emit('ev');
  assert.deepStrictEqual(order, ['prependOnce', 'prepend', 'normal', 'once']);

  order.length = 0;
  ee.emit('ev');
  assert.deepStrictEqual(order, ['prepend', 'normal']);
});

await check('EventEmitter setMaxListeners / getMaxListeners / error event', () => {
  const ee = new EventEmitter();
  assert.strictEqual(ee.getMaxListeners(), EventEmitter.defaultMaxListeners);
  assert.strictEqual(ee.setMaxListeners(25), ee);
  assert.strictEqual(ee.getMaxListeners(), 25);

  // Unhandled error event throws
  assert.throws(() => ee.emit('error', new Error('unhandled boom')), /unhandled boom/);

  // Handled error event does not throw
  let caught = null;
  ee.on('error', (err) => {
    caught = err;
  });
  assert.strictEqual(ee.emit('error', new Error('handled')), true);
  assert.strictEqual(caught.message, 'handled');
});

await check('events.once(emitter, name) async', async () => {
  const ee = new EventEmitter();
  setTimeout(() => ee.emit('ready', 'a', 42), 5);
  const args = await once(ee, 'ready');
  assert.deepStrictEqual(args, ['a', 42]);

  // Error rejects once()
  const ee2 = new EventEmitter();
  setTimeout(() => ee2.emit('error', new Error('once-err')), 5);
  await assert.rejects(() => events.once(ee2, 'data'), /once-err/);
});

await check('EventTarget, Event, CustomEvent', () => {
  const et = new EventTarget();
  const calls = [];
  const handler = (ev) => {
    calls.push([ev.type, ev.detail, ev.target === et]);
  };
  et.addEventListener('hello', handler);
  et.dispatchEvent(new CustomEvent('hello', { detail: { x: 7 } }));
  assert.deepStrictEqual(calls, [['hello', { x: 7 }, true]]);

  et.removeEventListener('hello', handler);
  et.dispatchEvent(new Event('hello'));
  assert.strictEqual(calls.length, 1);

  // once option
  let onceCount = 0;
  et.addEventListener('single', () => onceCount++, { once: true });
  et.dispatchEvent(new Event('single'));
  et.dispatchEvent(new Event('single'));
  assert.strictEqual(onceCount, 1);
});

await check('AbortController & AbortSignal', () => {
  const ac = new AbortController();
  const { signal } = ac;
  assert.strictEqual(signal.aborted, false);

  let fired = 0;
  signal.addEventListener('abort', () => {
    fired++;
  });
  ac.abort('cancelled');
  assert.strictEqual(signal.aborted, true);
  assert.strictEqual(signal.reason, 'cancelled');
  assert.strictEqual(fired, 1);

  const preAborted = AbortSignal.abort('already');
  assert.strictEqual(preAborted.aborted, true);
  assert.strictEqual(preAborted.reason, 'already');
});

await check('Mixing EventEmitter.prototype onto custom object & function via Object.setPrototypeOf', () => {
  // Pattern heavily used by Express (`app = function(req, res) {}` + `Object.setPrototypeOf(app, ...)`)
  const obj = {};
  Object.setPrototypeOf(obj, EventEmitter.prototype);
  EventEmitter.call(obj);
  let objVal = 0;
  obj.on('inc', (n) => {
    objVal += n;
  });
  obj.emit('inc', 5);
  assert.strictEqual(objVal, 5);

  function app(x) {
    return x * 2;
  }
  Object.setPrototypeOf(app, EventEmitter.prototype);
  EventEmitter.call(app);
  let mounted = false;
  app.on('mount', () => {
    mounted = true;
  });
  app.emit('mount');
  assert.strictEqual(mounted, true);
  assert.strictEqual(app(21), 42);
});

console.log(`03-events: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
