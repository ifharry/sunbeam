// Node.js compatibility test: node:test runner, hooks, subtests, skip/todo, diagnostics, mocks, plan, after
import assert from 'node:assert/strict';
import test, { describe, it, before, after, beforeEach, afterEach, mock } from 'node:test';

test('synchronous test and nested t.test() with t.diagnostic & t.after', async (t) => {
  const events = [];
  t.diagnostic('running nested subtests');
  t.after(() => {
    events.push('parent-after');
  });

  await t.test('child 1', (st) => {
    events.push('child-1');
    st.after(() => events.push('child-1-after'));
    assert.strictEqual(1 + 1, 2);
  });

  await t.test('child 2 async', async () => {
    await new Promise((r) => setTimeout(r, 5));
    events.push('child-2');
    assert.strictEqual('ab'.length, 2);
  });

  assert.deepStrictEqual(events, ['child-1', 'child-1-after', 'child-2']);
});

test('t.plan() verifies assertion count', (t) => {
  t.plan(2);
  t.assert.strictEqual(2 * 3, 6);
  t.assert.ok(true);
});

test('t.skip and t.todo inside test', async (t) => {
  await t.test('skipped subtest', (st) => {
    st.skip('intentionally skipped');
  });
  await t.test('todo subtest', (st) => {
    st.todo('planned feature');
  });
});

test.skip('top-level test.skip does not run', () => {
  throw new Error('should never execute');
});

test.todo('top-level test.todo');

describe('describe / it with before, after, beforeEach, afterEach hooks', () => {
  const log = [];

  before(() => {
    log.push('before');
  });
  beforeEach(() => {
    log.push('beforeEach');
  });
  afterEach(() => {
    log.push('afterEach');
  });
  after(() => {
    log.push('after');
    assert.deepStrictEqual(log, [
      'before',
      'beforeEach',
      'test-1',
      'afterEach',
      'beforeEach',
      'test-2',
      'afterEach',
      'after',
    ]);
  });

  it('first case', () => {
    log.push('test-1');
    assert.strictEqual(true, true);
  });

  it('second async case', async () => {
    await Promise.resolve();
    log.push('test-2');
    assert.strictEqual(2 + 2, 4);
  });
});

test('mock.fn() and mock.method() call tracking', () => {
  const fn = mock.fn((a, b) => a + b);
  assert.strictEqual(fn(2, 3), 5);
  assert.strictEqual(fn(10, 20), 30);
  assert.strictEqual(fn.mock.callCount(), 2);
  assert.deepStrictEqual(fn.mock.calls[0].arguments, [2, 3]);
  assert.strictEqual(fn.mock.calls[0].result, 5);
  assert.deepStrictEqual(fn.mock.calls[1].arguments, [10, 20]);
  assert.strictEqual(fn.mock.calls[1].result, 30);

  const obj = {
    greet(name) {
      return `hello ${name}`;
    },
  };
  const m = mock.method(obj, 'greet');
  assert.strictEqual(obj.greet('world'), 'hello world');
  assert.strictEqual(m.mock.callCount(), 1);
  assert.deepStrictEqual(m.mock.calls[0].arguments, ['world']);
  assert.strictEqual(m.mock.calls[0].result, 'hello world');
  m.mock.restore();
  assert.strictEqual(obj.greet('after'), 'hello after');
});
