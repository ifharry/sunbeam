// Node.js compatibility test: node:buffer
import assert from 'node:assert/strict';
import { Buffer } from 'node:buffer';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [02-buffer] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('Buffer.from encodings (utf8, hex, base64, base64url, latin1, array, ArrayBuffer)', () => {
  const bUtf8 = Buffer.from('hello 🌍', 'utf8');
  assert.strictEqual(bUtf8.toString('utf8'), 'hello 🌍');
  assert.strictEqual(bUtf8.length, 10); // 6 ASCII + 4-byte emoji

  const bHex = Buffer.from('deadbeef', 'hex');
  assert.strictEqual(bHex.length, 4);
  assert.strictEqual(bHex[0], 0xde);
  assert.strictEqual(bHex[1], 0xad);
  assert.strictEqual(bHex[2], 0xbe);
  assert.strictEqual(bHex[3], 0xef);
  assert.strictEqual(bHex.toString('hex'), 'deadbeef');

  const bB64 = Buffer.from('SGVsbG8sIFdvcmxkIQ==', 'base64');
  assert.strictEqual(bB64.toString('utf8'), 'Hello, World!');
  assert.strictEqual(bB64.toString('base64'), 'SGVsbG8sIFdvcmxkIQ==');

  const bB64Url = Buffer.from([0xfb, 0xff, 0xfe]).toString('base64url');
  assert.strictEqual(bB64Url, '-__-');
  assert.deepStrictEqual(Buffer.from(bB64Url, 'base64url'), Buffer.from([0xfb, 0xff, 0xfe]));

  const bLatin1 = Buffer.from('café', 'latin1');
  assert.strictEqual(bLatin1.length, 4);
  assert.strictEqual(bLatin1[3], 0xe9);
  assert.strictEqual(bLatin1.toString('latin1'), 'café');

  const bArr = Buffer.from([1, 2, 255, 256]);
  assert.strictEqual(bArr.length, 4);
  assert.strictEqual(bArr[2], 255);
  assert.strictEqual(bArr[3], 0);

  const ab = new ArrayBuffer(6);
  const view = new Uint8Array(ab);
  view.set([10, 20, 30, 40, 50, 60]);
  const bFromAb = Buffer.from(ab, 1, 3);
  assert.strictEqual(bFromAb.length, 3);
  assert.deepStrictEqual([...bFromAb], [20, 30, 40]);

  const bCopy = Buffer.from(bHex);
  assert.ok(bCopy.equals(bHex));
  bCopy[0] = 0x00;
  assert.strictEqual(bHex[0], 0xde);
});

await check('Buffer.alloc, allocUnsafe, isBuffer, byteLength, concat, compare', () => {
  const zeroed = Buffer.alloc(8);
  assert.strictEqual(zeroed.length, 8);
  assert.deepStrictEqual([...zeroed], [0, 0, 0, 0, 0, 0, 0, 0]);

  const filled = Buffer.alloc(6, 'ab', 'utf8');
  assert.strictEqual(filled.toString(), 'ababab');

  const unsafe = Buffer.allocUnsafe(16);
  assert.strictEqual(unsafe.length, 16);
  assert.strictEqual(Buffer.isBuffer(unsafe), true);
  assert.strictEqual(Buffer.isBuffer(new Uint8Array(4)), false);
  assert.strictEqual(Buffer.isBuffer('abc'), false);
  assert.strictEqual(Buffer.isBuffer(null), false);

  assert.strictEqual(Buffer.byteLength('hello'), 5);
  assert.strictEqual(Buffer.byteLength('€'), 3);
  assert.strictEqual(Buffer.byteLength('🚀'), 4);
  assert.strictEqual(Buffer.byteLength('deadbeef', 'hex'), 4);
  assert.strictEqual(Buffer.byteLength('SGVsbG8=', 'base64'), 5);

  const cat = Buffer.concat([Buffer.from('foo'), Buffer.from('-'), Buffer.from('bar')]);
  assert.strictEqual(cat.toString(), 'foo-bar');
  const catTrunc = Buffer.concat([Buffer.from('abcdef'), Buffer.from('ghij')], 4);
  assert.strictEqual(catTrunc.toString(), 'abcd');
  assert.strictEqual(Buffer.concat([]).length, 0);

  assert.strictEqual(Buffer.compare(Buffer.from('abc'), Buffer.from('abc')), 0);
  assert.strictEqual(Buffer.compare(Buffer.from('abc'), Buffer.from('abd')), -1);
  assert.strictEqual(Buffer.compare(Buffer.from('abd'), Buffer.from('abc')), 1);
  assert.strictEqual(Buffer.from('abc').compare(Buffer.from('ab')), 1);
});

await check('slice, subarray, copy, write, equals, indexOf, lastIndexOf, includes, fill, toJSON', () => {
  const buf = Buffer.from('hello world');
  assert.strictEqual(buf.subarray(0, 5).toString(), 'hello');
  assert.strictEqual(buf.slice(6).toString(), 'world');
  assert.strictEqual(buf.subarray(-5).toString(), 'world');

  // subarray shares memory
  const sub = buf.subarray(0, 5);
  sub[0] = 0x48; // 'H'
  assert.strictEqual(buf.toString(), 'Hello world');

  const dst = Buffer.alloc(10, 0x2e); // '..........'
  const copied = Buffer.from('12345').copy(dst, 2, 1, 4); // copies '234' to offset 2
  assert.strictEqual(copied, 3);
  assert.strictEqual(dst.toString(), '..234.....');

  const wbuf = Buffer.alloc(10, 0x5f);
  const written = wbuf.write('abc', 2, 3, 'utf8');
  assert.strictEqual(written, 3);
  assert.strictEqual(wbuf.toString(), '__abc_____');

  assert.strictEqual(Buffer.from('abc').equals(Buffer.from('abc')), true);
  assert.strictEqual(Buffer.from('abc').equals(Buffer.from('abd')), false);

  const hay = Buffer.from('this is a test, this is only a test');
  assert.strictEqual(hay.indexOf('test'), 10);
  assert.strictEqual(hay.indexOf('test', 11), 31);
  assert.strictEqual(hay.indexOf('missing'), -1);
  assert.strictEqual(hay.lastIndexOf('test'), 31);
  assert.strictEqual(hay.includes('only'), true);
  assert.strictEqual(hay.includes('nope'), false);
  assert.strictEqual(hay.indexOf(0x74), 0); // 't'

  const f = Buffer.alloc(6);
  f.fill('xy', 1, 5);
  assert.deepStrictEqual([...f], [0, 120, 121, 120, 121, 0]);

  const json = Buffer.from([1, 2, 3]).toJSON();
  assert.deepStrictEqual(json, { type: 'Buffer', data: [1, 2, 3] });
});

await check('read*/write* Int8/UInt8/Int16/UInt16/Int32/UInt32/Float/Double/BigInt64/BigUInt64 BE & LE', () => {
  const b = Buffer.alloc(32);

  b.writeInt8(-42, 0);
  assert.strictEqual(b.readInt8(0), -42);

  b.writeUInt8(250, 1);
  assert.strictEqual(b.readUInt8(1), 250);

  b.writeInt16BE(-12345, 2);
  assert.strictEqual(b.readInt16BE(2), -12345);
  b.writeInt16LE(-12345, 4);
  assert.strictEqual(b.readInt16LE(4), -12345);

  b.writeUInt16BE(0xabcd, 6);
  assert.strictEqual(b.readUInt16BE(6), 0xabcd);
  assert.strictEqual(b[6], 0xab);
  assert.strictEqual(b[7], 0xcd);
  b.writeUInt16LE(0xabcd, 8);
  assert.strictEqual(b.readUInt16LE(8), 0xabcd);
  assert.strictEqual(b[8], 0xcd);
  assert.strictEqual(b[9], 0xab);

  b.writeInt32BE(-0x12345678, 10);
  assert.strictEqual(b.readInt32BE(10), -0x12345678);
  b.writeInt32LE(-0x12345678, 14);
  assert.strictEqual(b.readInt32LE(14), -0x12345678);

  b.writeUInt32BE(0xdeadbeef, 18);
  assert.strictEqual(b.readUInt32BE(18), 0xdeadbeef);
  b.writeUInt32LE(0xdeadbeef, 22);
  assert.strictEqual(b.readUInt32LE(22), 0xdeadbeef);

  const bf = Buffer.alloc(24);
  bf.writeFloatBE(3.5, 0);
  assert.strictEqual(bf.readFloatBE(0), 3.5);
  bf.writeFloatLE(-12.25, 4);
  assert.strictEqual(bf.readFloatLE(4), -12.25);

  bf.writeDoubleBE(Math.PI, 8);
  assert.strictEqual(bf.readDoubleBE(8), Math.PI);
  bf.writeDoubleLE(-Math.E, 16);
  assert.strictEqual(bf.readDoubleLE(16), -Math.E);

  const bbi = Buffer.alloc(32);
  bbi.writeBigInt64BE(-0x0123456789abcdefn, 0);
  assert.strictEqual(bbi.readBigInt64BE(0), -0x0123456789abcdefn);
  bbi.writeBigInt64LE(-0x0123456789abcdefn, 8);
  assert.strictEqual(bbi.readBigInt64LE(8), -0x0123456789abcdefn);
  bbi.writeBigUInt64BE(0xfedcba9876543210n, 16);
  assert.strictEqual(bbi.readBigUInt64BE(16), 0xfedcba9876543210n);
  bbi.writeBigUInt64LE(0xfedcba9876543210n, 24);
  assert.strictEqual(bbi.readBigUInt64LE(24), 0xfedcba9876543210n);
});

await check('swap16, swap32, swap64', () => {
  const s16 = Buffer.from([1, 2, 3, 4]);
  s16.swap16();
  assert.deepStrictEqual([...s16], [2, 1, 4, 3]);

  const s32 = Buffer.from([1, 2, 3, 4, 5, 6, 7, 8]);
  s32.swap32();
  assert.deepStrictEqual([...s32], [4, 3, 2, 1, 8, 7, 6, 5]);

  const s64 = Buffer.from([1, 2, 3, 4, 5, 6, 7, 8]);
  s64.swap64();
  assert.deepStrictEqual([...s64], [8, 7, 6, 5, 4, 3, 2, 1]);
});

console.log(`02-buffer: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
