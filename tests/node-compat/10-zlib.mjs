// Node.js compatibility test: node:zlib
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { Readable, Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [10-zlib] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

const sample = Buffer.from('The quick brown fox jumps over the lazy dog. '.repeat(25), 'utf8');

await check('gzipSync / gunzipSync / unzipSync', () => {
  const gz = zlib.gzipSync(sample);
  assert.ok(Buffer.isBuffer(gz));
  assert.ok(gz.length < sample.length);
  assert.deepStrictEqual(zlib.gunzipSync(gz), sample);
  assert.deepStrictEqual(zlib.unzipSync(gz), sample);
});

await check('deflateSync / inflateSync / unzipSync', () => {
  const def = zlib.deflateSync(sample);
  assert.ok(def.length < sample.length);
  assert.deepStrictEqual(zlib.inflateSync(def), sample);
  assert.deepStrictEqual(zlib.unzipSync(def), sample);
});

await check('deflateRawSync / inflateRawSync', () => {
  const raw = zlib.deflateRawSync(sample);
  assert.ok(raw.length < sample.length);
  assert.deepStrictEqual(zlib.inflateRawSync(raw), sample);
});

await check('async callback variants (gzip/gunzip, deflate/inflate)', async () => {
  const gz = await new Promise((resolve, reject) => {
    zlib.gzip(sample, (err, res) => (err ? reject(err) : resolve(res)));
  });
  const ungz = await new Promise((resolve, reject) => {
    zlib.gunzip(gz, (err, res) => (err ? reject(err) : resolve(res)));
  });
  assert.deepStrictEqual(ungz, sample);

  const def = await new Promise((resolve, reject) => {
    zlib.deflate(sample, (err, res) => (err ? reject(err) : resolve(res)));
  });
  const inf = await new Promise((resolve, reject) => {
    zlib.inflate(def, (err, res) => (err ? reject(err) : resolve(res)));
  });
  assert.deepStrictEqual(inf, sample);
});

await check('streaming createGzip().pipe(createGunzip())', async () => {
  const chunks = [];
  const sink = new Writable({
    write(chunk, _enc, cb) {
      chunks.push(chunk);
      cb();
    },
  });

  await pipeline(
    Readable.from([sample.subarray(0, 200), sample.subarray(200)]),
    zlib.createGzip(),
    zlib.createGunzip(),
    sink
  );
  assert.deepStrictEqual(Buffer.concat(chunks), sample);
});

console.log(`10-zlib: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
