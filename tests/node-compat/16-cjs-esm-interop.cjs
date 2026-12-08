// Node.js compatibility test: CommonJS require, module.exports, circular CJS, JSON, __filename/__dirname
'use strict';

const assert = require('node:assert/strict');
const path = require('node:path');

let passed = 0;
let failed = 0;
function check(name, fn) {
  try {
    fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [16-cjs-esm-interop] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

check('__filename and __dirname', () => {
  assert.strictEqual(typeof __filename, 'string');
  assert.strictEqual(typeof __dirname, 'string');
  assert.ok(__filename.endsWith('16-cjs-esm-interop.cjs'));
  assert.strictEqual(path.dirname(__filename), __dirname);
});

check('module.exports = fn + properties', () => {
  const multiply = require('./fixtures/cjs-fn.cjs');
  assert.strictEqual(typeof multiply, 'function');
  assert.strictEqual(multiply(6, 7), 42);
  assert.strictEqual(multiply.tag, 'cjs-fn');
});

check('require caching returns identical export reference', () => {
  const m1 = require('./fixtures/cjs-fn.cjs');
  const m2 = require('./fixtures/cjs-fn.cjs');
  assert.strictEqual(m1, m2);
});

check('circular CJS require semantics', () => {
  const a = require('./fixtures/cjs-circ-a.cjs');
  const b = require('./fixtures/cjs-circ-b.cjs');
  // When b required a, a had not finished yet (a.done was false)
  assert.strictEqual(b.aDoneWhenLoaded, false);
  // When a resumed after requiring b, b had finished (b.done was true)
  assert.strictEqual(a.bDoneWhenLoaded, true);
  assert.strictEqual(a.done, true);
  assert.strictEqual(b.done, true);
});

check('require inside function & try/catch MODULE_NOT_FOUND', () => {
  function loadInside(spec) {
    return require(spec);
  }
  const fn = loadInside('./fixtures/cjs-fn.cjs');
  assert.strictEqual(fn(3, 9), 27);

  let caught = null;
  try {
    loadInside('./fixtures/nonexistent-module-xyz-12345.cjs');
  } catch (e) {
    caught = e;
  }
  assert.ok(caught instanceof Error);
  assert.strictEqual(caught.code, 'MODULE_NOT_FOUND');
});

check('require .json file', () => {
  const data = require('./fixtures/data.json');
  assert.strictEqual(data.name, 'compat-fixture');
  assert.strictEqual(data.version, '1.2.3');
  assert.deepStrictEqual(data.nested.items, [10, 20, 30]);
});

check('require built-in node modules (with and without node: prefix)', () => {
  const p1 = require('path');
  const p2 = require('node:path');
  assert.strictEqual(p1.join('a', 'b'), 'a/b');
  assert.strictEqual(p2.join('a', 'b'), 'a/b');
});

console.log(`16-cjs-esm-interop: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
