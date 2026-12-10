// Node.js compatibility test: node:fs & node:fs/promises
import assert from 'node:assert/strict';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [05-fs] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'sunbeam-compat-fs-'));

try {
  await check('sync writeFile, readFile, appendFile, existsSync, stat, truncate, access', () => {
    const f = path.join(tmpDir, 'sync.txt');
    fs.writeFileSync(f, 'hello', 'utf8');
    assert.strictEqual(fs.existsSync(f), true);
    assert.strictEqual(fs.readFileSync(f, 'utf8'), 'hello');
    assert.ok(Buffer.isBuffer(fs.readFileSync(f)));

    fs.appendFileSync(f, ' world');
    assert.strictEqual(fs.readFileSync(f, 'utf8'), 'hello world');

    const st = fs.statSync(f);
    assert.strictEqual(st.isFile(), true);
    assert.strictEqual(st.isDirectory(), false);
    assert.strictEqual(st.size, 11);

    fs.truncateSync(f, 5);
    assert.strictEqual(fs.readFileSync(f, 'utf8'), 'hello');

    fs.accessSync(f, fs.constants.R_OK | fs.constants.W_OK);
  });

  await check('sync mkdir recursive, readdir (withFileTypes & recursive), copyFile, rename, cp, rm', () => {
    const nested = path.join(tmpDir, 'a', 'b', 'c');
    fs.mkdirSync(nested, { recursive: true });
    fs.writeFileSync(path.join(tmpDir, 'a', 'top.txt'), 'top');
    fs.writeFileSync(path.join(nested, 'deep.txt'), 'deep');

    const entries = fs.readdirSync(path.join(tmpDir, 'a'), { withFileTypes: true });
    const names = entries.map((e) => e.name).sort();
    assert.deepStrictEqual(names, ['b', 'top.txt']);
    const dirEntry = entries.find((e) => e.name === 'b');
    const fileEntry = entries.find((e) => e.name === 'top.txt');
    assert.strictEqual(dirEntry.isDirectory(), true);
    assert.strictEqual(fileEntry.isFile(), true);

    const rec = fs.readdirSync(path.join(tmpDir, 'a'), { recursive: true }).sort();
    assert.ok(rec.includes('top.txt'));
    assert.ok(rec.includes(path.join('b', 'c', 'deep.txt')));

    const copied = path.join(tmpDir, 'copied.txt');
    fs.copyFileSync(path.join(tmpDir, 'a', 'top.txt'), copied);
    assert.strictEqual(fs.readFileSync(copied, 'utf8'), 'top');

    const renamed = path.join(tmpDir, 'renamed.txt');
    fs.renameSync(copied, renamed);
    assert.strictEqual(fs.existsSync(copied), false);
    assert.strictEqual(fs.readFileSync(renamed, 'utf8'), 'top');

    const cpDst = path.join(tmpDir, 'a-copy');
    fs.cpSync(path.join(tmpDir, 'a'), cpDst, { recursive: true });
    assert.strictEqual(fs.readFileSync(path.join(cpDst, 'b', 'c', 'deep.txt'), 'utf8'), 'deep');

    fs.rmSync(cpDst, { recursive: true, force: true });
    assert.strictEqual(fs.existsSync(cpDst), false);
    // force: true on nonexistent does not throw
    fs.rmSync(cpDst, { recursive: true, force: true });
  });

  await check('symlink, readlink, lstat, realpath', () => {
    const target = path.join(tmpDir, 'link-target.txt');
    const link = path.join(tmpDir, 'my-link.txt');
    fs.writeFileSync(target, 'linked content');
    fs.symlinkSync(target, link);

    assert.strictEqual(fs.readlinkSync(link), target);
    const lst = fs.lstatSync(link);
    assert.strictEqual(lst.isSymbolicLink(), true);
    assert.strictEqual(fs.readFileSync(link, 'utf8'), 'linked content');
    assert.strictEqual(fs.realpathSync(link), fs.realpathSync(target));
  });

  await check('openSync / writeSync / readSync / closeSync', () => {
    const f = path.join(tmpDir, 'fd-test.bin');
    const fd = fs.openSync(f, 'w+');
    try {
      const src = Buffer.from('0123456789abcdef');
      const written = fs.writeSync(fd, src, 0, src.length, 0);
      assert.strictEqual(written, 16);

      const dst = Buffer.alloc(6);
      const bytesRead = fs.readSync(fd, dst, 0, 6, 4);
      assert.strictEqual(bytesRead, 6);
      assert.strictEqual(dst.toString('utf8'), '456789');
    } finally {
      fs.closeSync(fd);
    }
  });

  await check('POSIX error codes ENOENT & EEXIST', () => {
    let errNoEnt;
    try {
      fs.readFileSync(path.join(tmpDir, 'does-not-exist-xyz'));
    } catch (e) {
      errNoEnt = e;
    }
    assert.ok(errNoEnt);
    assert.strictEqual(errNoEnt.code, 'ENOENT');

    const existingDir = path.join(tmpDir, 'exists-dir');
    fs.mkdirSync(existingDir);
    let errExist;
    try {
      fs.mkdirSync(existingDir);
    } catch (e) {
      errExist = e;
    }
    assert.ok(errExist);
    assert.strictEqual(errExist.code, 'EEXIST');
  });

  await check('callback API (writeFile, readFile, stat, readdir)', async () => {
    const f = path.join(tmpDir, 'cb.txt');
    await new Promise((resolve, reject) => {
      fs.writeFile(f, 'callback-data', 'utf8', (err) => (err ? reject(err) : resolve()));
    });
    const content = await new Promise((resolve, reject) => {
      fs.readFile(f, 'utf8', (err, data) => (err ? reject(err) : resolve(data)));
    });
    assert.strictEqual(content, 'callback-data');
    const st = await new Promise((resolve, reject) => {
      fs.stat(f, (err, s) => (err ? reject(err) : resolve(s)));
    });
    assert.strictEqual(st.size, 13);
  });

  await check('fs/promises (writeFile, readFile, appendFile, stat, mkdir, readdir, mkdtemp, rm, ENOENT)', async () => {
    const sub = await fsp.mkdtemp(path.join(tmpDir, 'prom-'));
    const f = path.join(sub, 'p.txt');
    await fsp.writeFile(f, 'alpha');
    await fsp.appendFile(f, '-beta');
    assert.strictEqual(await fsp.readFile(f, 'utf8'), 'alpha-beta');
    const st = await fsp.stat(f);
    assert.strictEqual(st.isFile(), true);
    assert.strictEqual(st.size, 10);

    const list = await fsp.readdir(sub);
    assert.deepStrictEqual(list, ['p.txt']);

    await assert.rejects(() => fsp.readFile(path.join(sub, 'missing.txt')), { code: 'ENOENT' });
    await fsp.rm(sub, { recursive: true, force: true });
    assert.strictEqual(fs.existsSync(sub), false);
  });

  await check('createWriteStream & createReadStream', async () => {
    const f = path.join(tmpDir, 'stream.txt');
    await new Promise((resolve, reject) => {
      const ws = fs.createWriteStream(f);
      ws.on('error', reject);
      ws.on('finish', resolve);
      ws.write('chunk1-');
      ws.write('chunk2-');
      ws.end('chunk3');
    });

    const data = await new Promise((resolve, reject) => {
      const chunks = [];
      const rs = fs.createReadStream(f, { encoding: 'utf8', highWaterMark: 4 });
      rs.on('data', (c) => chunks.push(c));
      rs.on('error', reject);
      rs.on('end', () => resolve(chunks.join('')));
    });
    assert.strictEqual(data, 'chunk1-chunk2-chunk3');
  });
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}

console.log(`05-fs: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
