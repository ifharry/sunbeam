// Node.js compatibility test: node:assert & node:assert/strict
import assert from 'node:assert';
import strictAssert from 'node:assert/strict';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [01-assert] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('assert & assert.ok', () => {
  assert(true);
  assert(1);
  assert('non-empty');
  assert.ok(true);
  assert.ok({});

  for (const falsy of [false, 0, '', null, undefined, NaN]) {
    let threw = false;
    try {
      assert.ok(falsy, 'expected truthy');
    } catch (e) {
      threw = true;
      if (!(e instanceof assert.AssertionError)) {
        throw new Error(`Expected AssertionError for ${String(falsy)}, got ${e}`);
      }
      if (e.code !== 'ERR_ASSERTION') {
        throw new Error(`Expected code ERR_ASSERTION, got ${e.code}`);
      }
      if (e.actual !== falsy && !(Number.isNaN(falsy) && Number.isNaN(e.actual))) {
        throw new Error(`Expected actual ${String(falsy)}, got ${String(e.actual)}`);
      }
      if (e.expected !== true) {
        throw new Error(`Expected expected=true, got ${e.expected}`);
      }
    }
    if (!threw) throw new Error(`assert.ok(${String(falsy)}) did not throw`);
  }
});

await check('equal / notEqual (loose) vs strictEqual / notStrictEqual', () => {
  assert.equal(1, '1');
  assert.equal(null, undefined);
  assert.notEqual(1, 2);

  assert.strictEqual(42, 42);
  assert.strictEqual(NaN, NaN);
  assert.notStrictEqual(1, '1');
  assert.notStrictEqual(+0, -0);

  // strictAssert.equal behaves as strictEqual
  strictAssert.equal(10, 10);
  strictAssert.throws(() => strictAssert.equal(1, '1'), assert.AssertionError);
  strictAssert.notEqual(1, '1');
});

await check('deepEqual / notDeepEqual / deepStrictEqual / notDeepStrictEqual', () => {
  assert.deepEqual({ a: 1, b: [2, 3] }, { a: '1', b: ['2', 3] });
  assert.notDeepEqual({ a: 1 }, { a: 2 });

  assert.deepStrictEqual(
    { a: 1, b: [2, { c: 'x' }], d: new Date(1000), r: /abc/gi },
    { a: 1, b: [2, { c: 'x' }], d: new Date(1000), r: /abc/gi }
  );
  assert.deepStrictEqual(new Map([['k', 1]]), new Map([['k', 1]]));
  assert.deepStrictEqual(new Set([1, 2, 3]), new Set([1, 2, 3]));
  assert.deepStrictEqual(Buffer.from('hello'), Buffer.from('hello'));
  assert.deepStrictEqual(NaN, NaN);

  assert.notDeepStrictEqual({ a: 1 }, { a: '1' });
  assert.notDeepStrictEqual(+0, -0);
  assert.notDeepStrictEqual([1, 2], [1, 2, 3]);
  assert.notDeepStrictEqual(new Date(1000), new Date(2000));
  assert.notDeepStrictEqual(/a/g, /a/i);

  // strictAssert.deepEqual behaves as deepStrictEqual
  strictAssert.throws(() => strictAssert.deepEqual({ a: 1 }, { a: '1' }), assert.AssertionError);
});

await check('throws / doesNotThrow', () => {
  assert.throws(() => {
    throw new TypeError('bad type');
  });
  assert.throws(() => {
    throw new TypeError('bad type');
  }, TypeError);
  assert.throws(() => {
    throw new TypeError('bad type');
  }, /bad type/);
  assert.throws(() => {
    throw new TypeError('bad type');
  }, { name: 'TypeError', message: /bad/ });
  assert.throws(
    () => {
      throw new RangeError('out of bounds');
    },
    (err) => err instanceof RangeError && err.message.includes('bounds')
  );

  // Verify throws fails when function does NOT throw
  let threw = false;
  try {
    assert.throws(() => 123);
  } catch (e) {
    threw = e instanceof assert.AssertionError;
  }
  assert.strictEqual(threw, true);

  assert.doesNotThrow(() => 42);
  let dntFailed = false;
  try {
    assert.doesNotThrow(() => {
      throw new Error('boom');
    });
  } catch (e) {
    dntFailed = e instanceof assert.AssertionError;
  }
  assert.strictEqual(dntFailed, true);
});

await check('rejects / doesNotReject', async () => {
  await assert.rejects(async () => {
    throw new TypeError('async boom');
  }, TypeError);

  await assert.rejects(Promise.reject(new RangeError('range fail')), /range fail/);

  await assert.rejects(
    async () => {
      const e = new Error('custom');
      e.code = 'ERR_CUSTOM';
      throw e;
    },
    { code: 'ERR_CUSTOM' }
  );

  await assert.doesNotReject(async () => 'ok');
  await assert.doesNotReject(Promise.resolve(123));

  let rejectsFailed = false;
  try {
    await assert.rejects(async () => 'did not reject');
  } catch (e) {
    rejectsFailed = e instanceof assert.AssertionError;
  }
  assert.strictEqual(rejectsFailed, true);

  let dnrFailed = false;
  try {
    await assert.doesNotReject(Promise.reject(new Error('unexpected')));
  } catch (e) {
    dnrFailed = e instanceof assert.AssertionError;
  }
  assert.strictEqual(dnrFailed, true);
});

await check('match / doesNotMatch', () => {
  assert.match('hello world 123', /world \d+/);
  assert.doesNotMatch('hello world', /\d+/);

  assert.throws(() => assert.match('abc', /xyz/), assert.AssertionError);
  assert.throws(() => assert.doesNotMatch('abc', /b/), assert.AssertionError);
});

await check('ifError / fail', () => {
  assert.ifError(null);
  assert.ifError(undefined);
  assert.throws(() => assert.ifError(new Error('boom')), /boom/);
  assert.throws(() => assert.ifError('some truthy error'));

  assert.throws(() => assert.fail('explicit failure'), (err) => {
    assert.ok(err instanceof assert.AssertionError);
    assert.strictEqual(err.message, 'explicit failure');
    assert.strictEqual(err.operator, 'fail');
    assert.strictEqual(err.code, 'ERR_ASSERTION');
    return true;
  });
});

await check('AssertionError properties', () => {
  const err = new assert.AssertionError({
    message: 'custom msg',
    actual: 1,
    expected: 2,
    operator: 'strictEqual',
  });
  assert.ok(err instanceof Error);
  assert.ok(err instanceof assert.AssertionError);
  assert.strictEqual(err.name, 'AssertionError');
  assert.strictEqual(err.code, 'ERR_ASSERTION');
  assert.strictEqual(err.actual, 1);
  assert.strictEqual(err.expected, 2);
  assert.strictEqual(err.operator, 'strictEqual');
  assert.ok(err.message.includes('custom msg'));

  const msgOnly = new assert.AssertionError({ message: 'only msg' });
  assert.strictEqual(msgOnly.message, 'only msg');

  let caught;
  try {
    assert.strictEqual('foo', 'bar');
  } catch (e) {
    caught = e;
  }
  assert.ok(caught instanceof assert.AssertionError);
  assert.strictEqual(caught.actual, 'foo');
  assert.strictEqual(caught.expected, 'bar');
  assert.strictEqual(caught.operator, 'strictEqual');
  assert.strictEqual(caught.code, 'ERR_ASSERTION');
});

console.log(`01-assert: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
