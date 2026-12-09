// Node.js compatibility test: deep JS ES2024 & Node runtime semantics
import assert from 'node:assert/strict';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [18-js-es2024-semantics] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('Object prototypes, setPrototypeOf, create, defineProperty, getOwnPropertyDescriptor, assign, entries, fromEntries, groupBy', () => {
  const proto = { kind: 'proto', greet() { return `hi ${this.name}`; } };
  const o = Object.create(proto);
  o.name = 'beam';
  assert.strictEqual(o.kind, 'proto');
  assert.strictEqual(o.greet(), 'hi beam');
  assert.strictEqual(Object.getPrototypeOf(o), proto);

  const plain = { x: 1 };
  Object.setPrototypeOf(plain, proto);
  assert.strictEqual(plain.kind, 'proto');

  let backing = 10;
  Object.defineProperty(plain, 'val', {
    get() { return backing; },
    set(v) { backing = v * 2; },
    enumerable: true,
    configurable: true,
  });
  assert.strictEqual(plain.val, 10);
  plain.val = 21;
  assert.strictEqual(plain.val, 42);
  const desc = Object.getOwnPropertyDescriptor(plain, 'val');
  assert.strictEqual(typeof desc.get, 'function');
  assert.strictEqual(typeof desc.set, 'function');
  assert.strictEqual(desc.enumerable, true);

  const merged = Object.assign({ a: 1 }, { b: 2 }, { a: 3 });
  assert.deepStrictEqual(merged, { a: 3, b: 2 });
  assert.deepStrictEqual(Object.entries({ a: 1, b: 2 }), [['a', 1], ['b', 2]]);
  assert.deepStrictEqual(Object.fromEntries([['x', 9], ['y', 8]]), { x: 9, y: 8 });

  const grouped = Object.groupBy([1, 2, 3, 4, 5], (n) => (n % 2 === 0 ? 'even' : 'odd'));
  assert.deepStrictEqual(grouped.odd, [1, 3, 5]);
  assert.deepStrictEqual(grouped.even, [2, 4]);
});

await check('Function length, name, call, apply, bind & Object.prototype.toString.call', () => {
  function sample(a, b, c = 3) {
    return [this?.tag, a, b, c];
  }
  assert.strictEqual(sample.name, 'sample');
  assert.strictEqual(sample.length, 2);
  assert.deepStrictEqual(sample.call({ tag: 'T' }, 1, 2), ['T', 1, 2, 3]);
  assert.deepStrictEqual(sample.apply({ tag: 'A' }, [4, 5, 6]), ['A', 4, 5, 6]);
  const bound = sample.bind({ tag: 'B' }, 7);
  assert.deepStrictEqual(bound(8), ['B', 7, 8, 3]);

  const toStr = (v) => Object.prototype.toString.call(v);
  assert.strictEqual(toStr(null), '[object Null]');
  assert.strictEqual(toStr(undefined), '[object Undefined]');
  assert.strictEqual(toStr(true), '[object Boolean]');
  assert.strictEqual(toStr(42), '[object Number]');
  assert.strictEqual(toStr('hi'), '[object String]');
  assert.strictEqual(toStr([]), '[object Array]');
  assert.strictEqual(toStr({}), '[object Object]');
  assert.strictEqual(toStr(() => {}), '[object Function]');
  assert.strictEqual(toStr(new Date()), '[object Date]');
  assert.strictEqual(toStr(/a/), '[object RegExp]');
  assert.strictEqual(toStr(new Map()), '[object Map]');
  assert.strictEqual(toStr(new Set()), '[object Set]');
  assert.strictEqual(toStr(new Error()), '[object Error]');
  assert.strictEqual(toStr(Promise.resolve()), '[object Promise]');
  assert.strictEqual(toStr(new Uint8Array(1)), '[object Uint8Array]');
});

await check('Array ES2024 methods (toSorted, toReversed, toSpliced, with, at, flatMap, findLast, findLastIndex)', () => {
  const arr = [3, 1, 4, 1, 5];
  assert.deepStrictEqual(arr.toSorted((a, b) => a - b), [1, 1, 3, 4, 5]);
  assert.deepStrictEqual(arr, [3, 1, 4, 1, 5]); // non-mutating
  assert.deepStrictEqual(arr.toReversed(), [5, 1, 4, 1, 3]);
  assert.deepStrictEqual(arr.toSpliced(1, 2, 99), [3, 99, 1, 5]);
  assert.deepStrictEqual(arr.with(-1, 42), [3, 1, 4, 1, 42]);
  assert.strictEqual(arr.at(-2), 1);
  assert.deepStrictEqual([1, 2, 3].flatMap((x) => [x, x * 10]), [1, 10, 2, 20, 3, 30]);
  assert.strictEqual(arr.findLast((x) => x < 4), 1);
  assert.strictEqual(arr.findLastIndex((x) => x === 1), 3);
});

await check('String & RegExp ES2024 (replaceAll, matchAll, regex callback, $1/$&, named groups, lastIndex)', () => {
  assert.strictEqual('a-b-c'.replaceAll('-', '_'), 'a_b_c');

  const matches = [...'foo1 bar22'.matchAll(/(?<word>[a-z]+)(?<num>\d+)/g)];
  assert.strictEqual(matches.length, 2);
  assert.strictEqual(matches[0].groups.word, 'foo');
  assert.strictEqual(matches[0].groups.num, '1');
  assert.strictEqual(matches[1].groups.word, 'bar');
  assert.strictEqual(matches[1].groups.num, '22');

  assert.strictEqual('hello world'.replace(/(\w+)/g, '[$1]'), '[hello] [world]');
  assert.strictEqual('abc'.replace(/b/, '($&)'), 'a(b)c');
  assert.strictEqual(
    'x=2, y=5'.replace(/([a-z])=(\d+)/g, (_m, k, v) => `${k.toUpperCase()}:${Number(v) * 2}`),
    'X:4, Y:10'
  );

  const re = /\d+/g;
  assert.strictEqual(re.exec('a10b20')[0], '10');
  assert.strictEqual(re.lastIndex, 3);
  assert.strictEqual(re.exec('a10b20')[0], '20');
  assert.strictEqual(re.exec('a10b20'), null);
});

await check('Map, Set, WeakMap, WeakSet, Date, JSON replacer/reviver/toJSON', () => {
  const m = new Map([['a', 1], ['b', 2]]);
  m.set('c', 3);
  assert.strictEqual(m.size, 3);
  assert.strictEqual(m.get('b'), 2);
  m.delete('a');
  assert.deepStrictEqual([...m.keys()], ['b', 'c']);

  const s = new Set([1, 2, 2, 3]);
  assert.strictEqual(s.size, 3);
  assert.strictEqual(s.has(2), true);

  const k = {};
  const wm = new WeakMap();
  wm.set(k, 'secret');
  assert.strictEqual(wm.get(k), 'secret');
  assert.strictEqual(wm.has(k), true);

  const ws = new WeakSet();
  ws.add(k);
  assert.strictEqual(ws.has(k), true);

  const d = new Date('2025-06-15T12:30:00.000Z');
  assert.strictEqual(d.getUTCFullYear(), 2025);
  assert.strictEqual(d.getUTCMonth(), 5);
  assert.strictEqual(d.toISOString(), '2025-06-15T12:30:00.000Z');

  const custom = { a: 1, b: 2, secret: 99, toJSON() { return { a: this.a, b: this.b }; } };
  assert.strictEqual(JSON.stringify(custom), '{"a":1,"b":2}');
  assert.strictEqual(
    JSON.stringify({ x: 1, y: 2 }, (key, val) => (key === 'y' ? val * 10 : val)),
    '{"x":1,"y":20}'
  );
  assert.deepStrictEqual(
    JSON.parse('{"n":5}', (key, val) => (key === 'n' ? val + 1 : val)),
    { n: 6 }
  );
});

await check('BigInt, Symbol, TypedArray, DataView', () => {
  const big = 9007199254740993n;
  assert.strictEqual(big + 2n, 9007199254740995n);
  assert.strictEqual(big * 2n, 18014398509481986n);
  assert.strictEqual(typeof big, 'bigint');

  const s1 = Symbol('desc');
  const s2 = Symbol('desc');
  assert.notStrictEqual(s1, s2);
  assert.strictEqual(Symbol.for('shared'), Symbol.for('shared'));
  assert.strictEqual(Symbol.keyFor(Symbol.for('shared')), 'shared');

  const ab = new ArrayBuffer(8);
  const dv = new DataView(ab);
  dv.setUint32(0, 0x01020304, false);
  dv.setFloat32(4, 2.5, true);
  assert.strictEqual(dv.getUint32(0, false), 0x01020304);
  assert.strictEqual(dv.getFloat32(4, true), 2.5);
  const u8 = new Uint8Array(ab);
  assert.deepStrictEqual([...u8.subarray(0, 4)], [1, 2, 3, 4]);
});

await check('Proxy & Reflect', () => {
  const target = { a: 1, b: 2 };
  const traps = [];
  const p = new Proxy(target, {
    get(t, prop, receiver) {
      traps.push(`get:${String(prop)}`);
      return Reflect.get(t, prop, receiver);
    },
    set(t, prop, value, receiver) {
      traps.push(`set:${String(prop)}=${value}`);
      return Reflect.set(t, prop, value, receiver);
    },
    has(t, prop) {
      traps.push(`has:${String(prop)}`);
      return Reflect.has(t, prop);
    },
  });
  assert.strictEqual(p.a, 1);
  p.c = 3;
  assert.strictEqual('c' in p, true);
  assert.strictEqual(target.c, 3);
  assert.deepStrictEqual(traps, ['get:a', 'set:c=3', 'has:c']);
});

await check('Promise.all, race, allSettled, any, withResolvers', async () => {
  assert.deepStrictEqual(await Promise.all([Promise.resolve(1), 2, Promise.resolve(3)]), [1, 2, 3]);
  assert.strictEqual(await Promise.race([Promise.resolve('fast'), new Promise(() => {})]), 'fast');

  const settled = await Promise.allSettled([Promise.resolve('ok'), Promise.reject('no')]);
  assert.deepStrictEqual(settled, [
    { status: 'fulfilled', value: 'ok' },
    { status: 'rejected', reason: 'no' },
  ]);

  assert.strictEqual(await Promise.any([Promise.reject('e1'), Promise.resolve('win')]), 'win');

  const { promise, resolve } = Promise.withResolvers();
  setTimeout(() => resolve('resolved-via-withResolvers'), 2);
  assert.strictEqual(await promise, 'resolved-via-withResolvers');
});

await check('structuredClone, atob/btoa, Error.captureStackTrace, AggregateError', () => {
  const orig = { a: 1, b: [2, 3], d: new Date(1000), m: new Map([['k', 'v']]), s: new Set([4, 5]) };
  orig.self = orig;
  const cloned = structuredClone(orig);
  assert.notStrictEqual(cloned, orig);
  assert.strictEqual(cloned.self, cloned);
  assert.strictEqual(cloned.d.getTime(), 1000);
  assert.strictEqual(cloned.m.get('k'), 'v');
  assert.strictEqual(cloned.s.has(5), true);

  assert.strictEqual(btoa('hello world'), 'aGVsbG8gd29ybGQ=');
  assert.strictEqual(atob('aGVsbG8gd29ybGQ='), 'hello world');

  const customErr = {};
  Error.captureStackTrace(customErr);
  assert.strictEqual(typeof customErr.stack, 'string');
  assert.ok(customErr.stack.length > 0);

  const agg = new AggregateError([new Error('e1'), new Error('e2')], 'multiple');
  assert.ok(agg instanceof Error);
  assert.strictEqual(agg.message, 'multiple');
  assert.strictEqual(agg.errors.length, 2);
});

await check('generators, yield*, async generators, for await', async () => {
  function* inner() {
    yield 2;
    yield 3;
  }
  function* outer() {
    yield 1;
    yield* inner();
    yield 4;
  }
  assert.deepStrictEqual([...outer()], [1, 2, 3, 4]);

  async function* asyncGen() {
    yield await Promise.resolve('x');
    yield await Promise.resolve('y');
    yield await Promise.resolve('z');
  }
  const out = [];
  for await (const item of asyncGen()) {
    out.push(item);
  }
  assert.deepStrictEqual(out, ['x', 'y', 'z']);
});

await check('object spread, rest, and Object.assign copy enumerable Symbol keys', () => {
  const sym = Symbol('tag');
  const hidden = Symbol('hidden');
  const proto = {
    a: 1,
    [sym]: 42,
    [Symbol.iterator]() {
      return [10, 20][Symbol.iterator]();
    },
  };
  Object.defineProperty(proto, hidden, { value: 99, enumerable: false });

  const spread = { ...proto };
  assert.strictEqual(spread.a, 1);
  assert.strictEqual(spread[sym], 42);
  assert.strictEqual(spread[hidden], undefined);
  assert.deepStrictEqual([...spread], [10, 20]);

  const { a: _omit, ...rest } = proto;
  assert.strictEqual(rest[sym], 42);
  assert.strictEqual(rest[hidden], undefined);

  const assigned = Object.assign({}, proto);
  assert.strictEqual(assigned[sym], 42);
  assert.strictEqual(assigned[hidden], undefined);
});

await check('TypedArray.from (array-like + mapFn) and %TypedArray%.prototype getters', () => {
  const fromArrayLike = Uint8Array.from({ length: 4 }, (_, i) => i * 10);
  assert.deepStrictEqual(Array.from(fromArrayLike), [0, 10, 20, 30]);

  const fromStr = Uint8Array.from('abc', (c) => c.charCodeAt(0));
  assert.deepStrictEqual(Array.from(fromStr), [97, 98, 99]);

  const taProto = Object.getPrototypeOf(Uint8Array.prototype);
  const getBuf = Object.getOwnPropertyDescriptor(taProto, 'buffer')?.get;
  const getByteLen = Object.getOwnPropertyDescriptor(taProto, 'byteLength')?.get;
  const getByteOff = Object.getOwnPropertyDescriptor(taProto, 'byteOffset')?.get;
  const getLen = Object.getOwnPropertyDescriptor(taProto, 'length')?.get;

  assert.strictEqual(typeof getBuf, 'function');
  assert.strictEqual(typeof getByteLen, 'function');
  assert.strictEqual(typeof getByteOff, 'function');
  assert.strictEqual(typeof getLen, 'function');

  const slice = new Uint16Array(new ArrayBuffer(16), 4, 3);
  assert.strictEqual(getBuf.call(slice).byteLength, 16);
  assert.strictEqual(getByteLen.call(slice), 6);
  assert.strictEqual(getByteOff.call(slice), 4);
  assert.strictEqual(getLen.call(slice), 3);
});

console.log(`18-js-es2024-semantics: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
