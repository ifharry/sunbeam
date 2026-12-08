// Node.js compatibility test: node:stream, stream/promises, stream/web, stream/consumers
import assert from 'node:assert/strict';
import { Readable, Writable, Duplex, Transform, PassThrough } from 'node:stream';
import { pipeline, finished } from 'node:stream/promises';
import { ReadableStream, WritableStream, TransformStream } from 'node:stream/web';
import { text, json, buffer } from 'node:stream/consumers';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [08-stream] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('Readable.from & async iteration (for await)', async () => {
  const r = Readable.from(['hello', ' ', 'stream']);
  const out = [];
  for await (const chunk of r) {
    out.push(chunk);
  }
  assert.deepStrictEqual(out, ['hello', ' ', 'stream']);
});

await check('Readable -> Transform -> PassThrough -> Writable via .pipe()', async () => {
  const chunks = [];
  const src = Readable.from([Buffer.from('abc'), Buffer.from('def')]);
  const upper = new Transform({
    transform(chunk, _enc, cb) {
      cb(null, Buffer.from(chunk.toString('utf8').toUpperCase()));
    },
  });
  const pt = new PassThrough();
  const sink = new Writable({
    write(chunk, _enc, cb) {
      chunks.push(chunk.toString('utf8'));
      cb();
    },
  });

  src.pipe(upper).pipe(pt).pipe(sink);
  await finished(sink);
  assert.strictEqual(chunks.join(''), 'ABCDEF');
});

await check('stream/promises pipeline & Duplex', async () => {
  const collected = [];
  const duplex = new Duplex({
    read() {
      this.push('dup-1-');
      this.push('dup-2');
      this.push(null);
    },
    write(chunk, _enc, cb) {
      collected.push(chunk.toString('utf8'));
      cb();
    },
  });

  const out = [];
  const sink = new Writable({
    write(chunk, _enc, cb) {
      out.push(chunk.toString('utf8'));
      cb();
    },
  });

  await pipeline(duplex, sink);
  assert.strictEqual(out.join(''), 'dup-1-dup-2');

  await pipeline(Readable.from(['in-a', 'in-b']), duplex);
  assert.strictEqual(collected.join(''), 'in-ain-b');
});

await check('stream/consumers text, json, buffer', async () => {
  assert.strictEqual(await text(Readable.from(['foo', 'bar'])), 'foobar');
  assert.deepStrictEqual(await json(Readable.from(['{"k":', '42}'])), { k: 42 });
  const buf = await buffer(Readable.from([Buffer.from([1, 2]), Buffer.from([3, 4])]));
  assert.ok(Buffer.isBuffer(buf));
  assert.deepStrictEqual([...buf], [1, 2, 3, 4]);
});

await check('stream/web ReadableStream, TransformStream, WritableStream', async () => {
  const rs = new ReadableStream({
    start(controller) {
      controller.enqueue('hello');
      controller.enqueue(' ');
      controller.enqueue('web');
      controller.close();
    },
  });

  const ts = new TransformStream({
    transform(chunk, controller) {
      controller.enqueue(chunk.toUpperCase());
    },
  });

  const results = [];
  const ws = new WritableStream({
    write(chunk) {
      results.push(chunk);
    },
  });

  await rs.pipeThrough(ts).pipeTo(ws);
  assert.strictEqual(results.join(''), 'HELLO WEB');
});

console.log(`08-stream: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
