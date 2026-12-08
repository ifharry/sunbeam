// Node.js compatibility test: ESM named, default, namespace, re-export, circular live bindings, CJS interop
import assert from 'node:assert/strict';
import defaultFn, { counter, increment, greeting } from './fixtures/esm-named.mjs';
import * as ns from './fixtures/esm-named.mjs';
import {
  counter as reCounter,
  increment as reIncrement,
  renamedGreeting,
  importedDefault,
  extra,
} from './fixtures/esm-reexport.mjs';
import { getA, setA, readBFromA } from './fixtures/esm-circ-a.mjs';
import { readAFromB } from './fixtures/esm-circ-b.mjs';
import cjsMultiply from './fixtures/cjs-fn.cjs';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [16-esm-loader] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('ESM default, named, and namespace imports', () => {
  assert.strictEqual(defaultFn(5), 105);
  assert.strictEqual(greeting, 'hello-esm');
  assert.strictEqual(ns.greeting, 'hello-esm');
  assert.strictEqual(ns.default(10), 110);
});

await check('ESM live bindings across direct, namespace, and re-export imports', () => {
  assert.strictEqual(counter, 0);
  assert.strictEqual(ns.counter, 0);
  assert.strictEqual(reCounter, 0);

  assert.strictEqual(increment(), 1);
  assert.strictEqual(counter, 1);
  assert.strictEqual(ns.counter, 1);
  assert.strictEqual(reCounter, 1);

  assert.strictEqual(reIncrement(), 2);
  assert.strictEqual(counter, 2);
  assert.strictEqual(ns.counter, 2);
  assert.strictEqual(reCounter, 2);
});

await check('ESM re-exports', () => {
  assert.strictEqual(renamedGreeting, 'hello-esm');
  assert.strictEqual(importedDefault(7), 107);
  assert.strictEqual(extra, 999);
});

await check('ESM circular imports with live bindings', () => {
  assert.strictEqual(getA(), 'initialA');
  assert.strictEqual(readAFromB(), 'initialA');
  assert.strictEqual(readBFromA(), 'initialB');

  setA('updatedA');
  assert.strictEqual(getA(), 'updatedA');
  assert.strictEqual(readAFromB(), 'updatedA');
});

await check('ESM importing a CJS module', () => {
  assert.strictEqual(typeof cjsMultiply, 'function');
  assert.strictEqual(cjsMultiply(8, 9), 72);
  assert.strictEqual(cjsMultiply.tag, 'cjs-fn');
});

console.log(`16-esm-loader: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
