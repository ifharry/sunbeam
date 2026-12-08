// Node.js compatibility test: node:crypto
import assert from 'node:assert/strict';
import crypto from 'node:crypto';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [09-crypto] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('createHash (sha256, sha512, sha1, md5), copy(), crypto.hash()', () => {
  // Known NIST/RFC test vectors for "abc"
  assert.strictEqual(
    crypto.createHash('sha256').update('abc').digest('hex'),
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
  );
  assert.strictEqual(
    crypto.createHash('sha1').update('abc').digest('hex'),
    'a9993e364706816aba3e25717850c26c9cd0d89d'
  );
  assert.strictEqual(
    crypto.createHash('md5').update('abc').digest('hex'),
    '900150983cd24fb0d6963f7d28e17f72'
  );
  assert.strictEqual(
    crypto.createHash('sha512').update('abc').digest('hex'),
    'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f'
  );

  // Hash copy()
  const base = crypto.createHash('sha256').update('ab');
  const clone = base.copy();
  assert.strictEqual(base.update('c').digest('hex'), crypto.hash('sha256', 'abc'));
  assert.strictEqual(clone.update('d').digest('hex'), crypto.hash('sha256', 'abd'));
});

await check('createHmac', () => {
  // RFC 4231 Test Case 2: key = "Jefe", data = "what do ya want for nothing?"
  const mac = crypto
    .createHmac('sha256', 'Jefe')
    .update('what do ya want for nothing?')
    .digest('hex');
  assert.strictEqual(mac, '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
});

await check('randomBytes, randomFillSync, randomUUID, randomInt', () => {
  const rb = crypto.randomBytes(16);
  assert.ok(Buffer.isBuffer(rb));
  assert.strictEqual(rb.length, 16);

  const rf = Buffer.alloc(12);
  crypto.randomFillSync(rf);
  assert.strictEqual(rf.length, 12);

  const uuid = crypto.randomUUID();
  assert.match(uuid, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);

  for (let i = 0; i < 20; i++) {
    const n = crypto.randomInt(10, 20);
    assert.ok(n >= 10 && n < 20);
  }
});

await check('AES-256-GCM & AES-256-CBC encrypt/decrypt + authTag + AAD', () => {
  const key = Buffer.alloc(32, 0x11);
  const ivGcm = Buffer.alloc(12, 0x22);
  const aad = Buffer.from('header-aad');
  const plain = Buffer.from('secret message for AES-256-GCM');

  const cipher = crypto.createCipheriv('aes-256-gcm', key, ivGcm);
  cipher.setAAD(aad);
  const enc = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  assert.strictEqual(tag.length, 16);

  const decipher = crypto.createDecipheriv('aes-256-gcm', key, ivGcm);
  decipher.setAAD(aad);
  decipher.setAuthTag(tag);
  const dec = Buffer.concat([decipher.update(enc), decipher.final()]);
  assert.strictEqual(dec.toString('utf8'), plain.toString('utf8'));

  // Tampered tag must fail
  const badTag = Buffer.from(tag);
  badTag[0] ^= 0xff;
  const badDec = crypto.createDecipheriv('aes-256-gcm', key, ivGcm);
  badDec.setAAD(aad);
  badDec.setAuthTag(badTag);
  assert.throws(() => {
    badDec.update(enc);
    badDec.final();
  });

  // AES-256-CBC
  const ivCbc = Buffer.alloc(16, 0x33);
  const cbcEnc = crypto.createCipheriv('aes-256-cbc', key, ivCbc);
  const ct = Buffer.concat([cbcEnc.update('hello cbc mode!'), cbcEnc.final()]);
  const cbcDec = crypto.createDecipheriv('aes-256-cbc', key, ivCbc);
  const pt = Buffer.concat([cbcDec.update(ct), cbcDec.final()]);
  assert.strictEqual(pt.toString('utf8'), 'hello cbc mode!');
});

await check('pbkdf2Sync, pbkdf2, scryptSync (RFC 7914 vector)', async () => {
  // RFC 6070 / PBKDF2-HMAC-SHA1
  const dk1 = crypto.pbkdf2Sync('password', 'salt', 1, 20, 'sha1');
  assert.strictEqual(dk1.toString('hex'), '0c60c80f961f0e71f3a9b524af6012062fe037a6');

  const dkAsync = await new Promise((resolve, reject) => {
    crypto.pbkdf2('password', 'salt', 1, 20, 'sha1', (err, key) => (err ? reject(err) : resolve(key)));
  });
  assert.strictEqual(dkAsync.toString('hex'), '0c60c80f961f0e71f3a9b524af6012062fe037a6');

  // RFC 7914 scrypt test vector: P="", S="", N=16, r=1, p=1, dkLen=64
  const sc = crypto.scryptSync('', '', 64, { N: 16, r: 1, p: 1 });
  assert.strictEqual(
    sc.toString('hex'),
    '77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906'
  );
});

await check('Ed25519 generateKeyPairSync + sign/verify + timingSafeEqual', () => {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
  const msg = Buffer.from('sign this payload');
  const sig = crypto.sign(null, msg, privateKey);
  assert.strictEqual(crypto.verify(null, msg, publicKey, sig), true);
  assert.strictEqual(crypto.verify(null, Buffer.from('tampered'), publicKey, sig), false);

  assert.strictEqual(crypto.timingSafeEqual(Buffer.from('abcd'), Buffer.from('abcd')), true);
  assert.strictEqual(crypto.timingSafeEqual(Buffer.from('abcd'), Buffer.from('abce')), false);
});

await check('webcrypto.subtle.digest & getRandomValues', async () => {
  const arr = new Uint8Array(16);
  crypto.webcrypto.getRandomValues(arr);
  assert.strictEqual(arr.length, 16);

  const digestBuf = await crypto.webcrypto.subtle.digest('SHA-256', new TextEncoder().encode('abc'));
  const hex = Buffer.from(digestBuf).toString('hex');
  assert.strictEqual(hex, 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
});

console.log(`09-crypto: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
