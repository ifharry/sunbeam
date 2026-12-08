// Node.js compatibility test: node:util & node:util/types
import assert from 'node:assert/strict';
import util, {
  format,
  inspect,
  promisify,
  callbackify,
  inherits,
  deprecate,
  isDeepStrictEqual,
  TextEncoder,
  TextDecoder,
  parseArgs,
  stripVTControlCharacters,
} from 'node:util';
import types from 'node:util/types';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [07-util] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('util.format all specifiers (%s, %d, %i, %f, %j, %o, %%)', () => {
  assert.strictEqual(format('%s:%s', 'foo', 'bar', 'baz'), 'foo:bar baz');
  assert.strictEqual(format('num=%d int=%i flt=%f', 42.5, '19px', '3.14'), 'num=42.5 int=19 flt=3.14');
  assert.strictEqual(format('json=%j', { a: 1 }), 'json={"a":1}');
  assert.strictEqual(format('pct=%% %s', 'ok'), 'pct=% ok');
  assert.ok(format('obj=%o', { x: 1 }).includes('x'));
  assert.strictEqual(format('no placeholders', 1, 2), 'no placeholders 1 2');
});

await check('util.inspect (nested, circular refs, types)', () => {
  const obj = { a: 1, b: [2, 'three'], c: { nested: true } };
  const s = inspect(obj);
  assert.ok(s.includes('a: 1'));
  assert.ok(s.includes('nested: true'));

  const circ = { name: 'root' };
  circ.self = circ;
  const cs = inspect(circ);
  assert.ok(cs.includes('Circular') || cs.includes('ref'));
  assert.ok(cs.includes('root'));
});

await check('util.promisify & util.callbackify', async () => {
  function asyncAdd(a, b, cb) {
    setTimeout(() => cb(null, a + b), 2);
  }
  function asyncFail(cb) {
    setTimeout(() => cb(new Error('cb-fail')), 2);
  }
  const addP = promisify(asyncAdd);
  const failP = promisify(asyncFail);
  assert.strictEqual(await addP(3, 4), 7);
  await assert.rejects(() => failP(), /cb-fail/);

  const cbFn = callbackify(async (x) => x * 10);
  const res = await new Promise((resolve, reject) => {
    cbFn(5, (err, val) => (err ? reject(err) : resolve(val)));
  });
  assert.strictEqual(res, 50);

  const cbErrFn = callbackify(async () => {
    throw new Error('rej-err');
  });
  await assert.rejects(
    () =>
      new Promise((resolve, reject) => {
        cbErrFn((err, val) => (err ? reject(err) : resolve(val)));
      }),
    /rej-err/
  );
});

await check('util.inherits & util.deprecate', () => {
  function Base() {
    this.kind = 'base';
  }
  Base.prototype.greet = function () {
    return `hi:${this.kind}`;
  };
  function Child() {
    Base.call(this);
    this.kind = 'child';
  }
  inherits(Child, Base);
  const c = new Child();
  assert.ok(c instanceof Base);
  assert.ok(c instanceof Child);
  assert.strictEqual(c.greet(), 'hi:child');
  assert.strictEqual(Child.super_, Base);

  const dep = deprecate((x) => x + 1, 'old fn', 'DEP_TEST_0001');
  assert.strictEqual(dep(41), 42);
});

await check('util.isDeepStrictEqual edge cases', () => {
  assert.strictEqual(isDeepStrictEqual(NaN, NaN), true);
  assert.strictEqual(isDeepStrictEqual(+0, -0), false);
  assert.strictEqual(isDeepStrictEqual(1, '1'), false);
  assert.strictEqual(isDeepStrictEqual(new Date(1000), new Date(1000)), true);
  assert.strictEqual(isDeepStrictEqual(new Date(1000), new Date(2000)), false);
  assert.strictEqual(isDeepStrictEqual(/abc/gi, /abc/gi), true);
  assert.strictEqual(isDeepStrictEqual(/abc/g, /abc/i), false);
  assert.strictEqual(
    isDeepStrictEqual(new Map([['a', { x: 1 }]]), new Map([['a', { x: 1 }]])),
    true
  );
  assert.strictEqual(isDeepStrictEqual(new Set([1, 2]), new Set([1, 2])), true);
  assert.strictEqual(isDeepStrictEqual(new Set([1, 2]), new Set([1, 3])), false);
  assert.strictEqual(isDeepStrictEqual(Buffer.from('ab'), Buffer.from('ab')), true);
  assert.strictEqual(isDeepStrictEqual(Buffer.from('ab'), Buffer.from('ac')), false);
});

await check('TextEncoder & TextDecoder', () => {
  const enc = new TextEncoder();
  const dec = new TextDecoder('utf-8');
  const bytes = enc.encode('hello 日本語 🚀');
  assert.ok(bytes instanceof Uint8Array);
  assert.strictEqual(dec.decode(bytes), 'hello 日本語 🚀');
});

await check('util.parseArgs & util.stripVTControlCharacters', () => {
  const { values, positionals } = parseArgs({
    args: ['-f', '--bar', 'hello', 'pos1', 'pos2'],
    options: {
      foo: { type: 'boolean', short: 'f' },
      bar: { type: 'string' },
    },
    allowPositionals: true,
  });
  assert.strictEqual(values.foo, true);
  assert.strictEqual(values.bar, 'hello');
  assert.deepStrictEqual(positionals, ['pos1', 'pos2']);

  assert.strictEqual(stripVTControlCharacters('\u001b[31mred\u001b[0m text'), 'red text');
});

await check('node:util/types checks', () => {
  assert.strictEqual(types.isDate(new Date()), true);
  assert.strictEqual(types.isDate('2025-01-01'), false);
  assert.strictEqual(types.isRegExp(/abc/), true);
  assert.strictEqual(types.isMap(new Map()), true);
  assert.strictEqual(types.isSet(new Set()), true);
  assert.strictEqual(types.isPromise(Promise.resolve(1)), true);
  assert.strictEqual(types.isPromise({ then() {} }), false);
  assert.strictEqual(types.isUint8Array(new Uint8Array(2)), true);
  assert.strictEqual(types.isTypedArray(new Int32Array(2)), true);
  assert.strictEqual(types.isArrayBuffer(new ArrayBuffer(4)), true);
  assert.strictEqual(types.isDataView(new DataView(new ArrayBuffer(4))), true);
  assert.strictEqual(types.isNativeError(new TypeError('x')), true);
  assert.strictEqual(types.isAsyncFunction(async () => {}), true);
  assert.strictEqual(types.isAsyncFunction(() => {}), false);
  assert.strictEqual(types.isGeneratorFunction(function* () {}), true);
  assert.strictEqual(types.isBoxedPrimitive(new Number(1)), true);
  assert.strictEqual(types.isBoxedPrimitive(1), false);
  assert.strictEqual(util.types.isMap(new Map()), true);
});

console.log(`07-util: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
