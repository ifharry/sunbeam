// Benchmark 03: node:crypto — 64 concurrent pbkdf2(10k, sha256) + 2,000 sha256/hmac/aes-256-gcm ops
import crypto from 'node:crypto';
import { performance } from 'node:perf_hooks';

function pbkdf2Async(pass, salt, iterations, keylen, digest) {
  return new Promise((resolve, reject) => {
    crypto.pbkdf2(pass, salt, iterations, keylen, digest, (err, derivedKey) => {
      if (err) reject(err);
      else resolve(derivedKey);
    });
  });
}

const PBKDF2_COUNT = 64;
const PBKDF2_ITERS = 10000;
const SYMMETRIC_OPS = 2000;

const key = Buffer.alloc(32, 0x42);
const aad = Buffer.from('sunbeam-crypto-bench-aad-v1', 'utf8');
const basePayload = Buffer.from('The quick brown fox jumps over the lazy dog 0123456789! '.repeat(4), 'utf8');

const t0 = performance.now();

// 1. 64 concurrent PBKDF2-SHA256 (10,000 iterations each)
const pbkdf2Tasks = [];
for (let i = 0; i < PBKDF2_COUNT; i++) {
  pbkdf2Tasks.push(pbkdf2Async(`passphrase-${i}`, `salt-value-${i}`, PBKDF2_ITERS, 32, 'sha256'));
}
const derivedKeys = await Promise.all(pbkdf2Tasks);

// XOR-fold all derived keys
const xorAcc = Buffer.alloc(32, 0);
for (let i = 0; i < derivedKeys.length; i++) {
  const dk = derivedKeys[i];
  for (let b = 0; b < 32; b++) {
    xorAcc[b] ^= dk[b];
  }
}

// 2. 2,000 SHA-256 hashes + 2,000 HMAC-SHA256 + 2,000 AES-256-GCM encrypt+decrypt
const iv = Buffer.alloc(12, 0);
for (let i = 0; i < SYMMETRIC_OPS; i++) {
  const msg = `${i}:sunbeam-bench-payload:${i * 7}`;
  const h = crypto.createHash('sha256').update(msg).digest();
  const mac = crypto.createHmac('sha256', key).update(h).digest();

  iv[0] = i & 0xff;
  iv[1] = (i >>> 8) & 0xff;
  iv[2] = (i >>> 16) & 0xff;
  iv[3] = 0x5a;

  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(aad);
  const enc1 = cipher.update(basePayload);
  const enc2 = cipher.final();
  const enc = Buffer.concat([enc1, enc2]);
  const tag = cipher.getAuthTag();

  const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
  decipher.setAAD(aad);
  decipher.setAuthTag(tag);
  const dec1 = decipher.update(enc);
  const dec2 = decipher.final();
  const dec = Buffer.concat([dec1, dec2]);

  if (dec.length !== basePayload.length || dec[0] !== basePayload[0] || dec[dec.length - 1] !== basePayload[basePayload.length - 1]) {
    throw new Error(`AES-256-GCM decrypt mismatch at ${i}`);
  }

  for (let b = 0; b < 32; b++) {
    xorAcc[b] ^= h[b] ^ mac[b] ^ tag[b & 15] ^ enc[b];
  }
}

const elapsed = performance.now() - t0;
const checksum = crypto.createHash('sha256').update(xorAcc).digest('hex').slice(0, 16);
const ops = PBKDF2_COUNT + SYMMETRIC_OPS * 3;
const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

console.log(
  `OK checksum=${checksum} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
);
