// Node.js compatibility test: node:sqlite (DatabaseSync)
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [19-node-sqlite] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('in-memory DatabaseSync: exec, prepare, positional ? params, run/get/all, UPDATE, DELETE, ORDER BY, LIMIT', () => {
  const db = new DatabaseSync(':memory:');
  try {
    db.exec(`
      CREATE TABLE users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        score INTEGER NOT NULL
      );
    `);

    const insert = db.prepare('INSERT INTO users (name, score) VALUES (?, ?)');
    const r1 = insert.run('Alice', 95);
    const r2 = insert.run('Bob', 80);
    const r3 = insert.run('Carol', 90);
    assert.strictEqual(Number(r1.changes), 1);
    assert.strictEqual(Number(r1.lastInsertRowid), 1);
    assert.strictEqual(Number(r2.lastInsertRowid), 2);
    assert.strictEqual(Number(r3.lastInsertRowid), 3);

    const getByName = db.prepare('SELECT id, name, score FROM users WHERE name = ?');
    const alice = getByName.get('Alice');
    assert.strictEqual(alice.name, 'Alice');
    assert.strictEqual(alice.score, 95);
    assert.strictEqual(getByName.get('Nobody'), undefined);

    const topTwo = db.prepare('SELECT name, score FROM users ORDER BY score DESC LIMIT ?').all(2);
    assert.strictEqual(topTwo.length, 2);
    assert.strictEqual(topTwo[0].name, 'Alice');
    assert.strictEqual(topTwo[1].name, 'Carol');

    const upd = db.prepare('UPDATE users SET score = ? WHERE name = ?').run(99, 'Bob');
    assert.strictEqual(Number(upd.changes), 1);
    assert.strictEqual(getByName.get('Bob').score, 99);

    const del = db.prepare('DELETE FROM users WHERE name = ?').run('Carol');
    assert.strictEqual(Number(del.changes), 1);
    const remaining = db.prepare('SELECT name FROM users ORDER BY name ASC').all();
    assert.deepStrictEqual(remaining.map((r) => r.name), ['Alice', 'Bob']);
  } finally {
    db.close();
  }
});

await check('named parameters ($name / :name) & file-backed persistence', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'sunbeam-sqlite-'));
  const dbPath = path.join(tmpDir, 'test.sqlite');
  try {
    const db1 = new DatabaseSync(dbPath);
    db1.exec('CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)');
    const ins = db1.prepare('INSERT INTO kv (k, v) VALUES (:key, :val)');
    ins.run({ key: 'lang', val: 'TypeScript' });
    ins.run({ key: 'vm', val: 'BEAM' });
    db1.close();

    // Reopen from disk to verify persistence
    const db2 = new DatabaseSync(dbPath);
    try {
      const sel = db2.prepare('SELECT v FROM kv WHERE k = :key');
      assert.strictEqual(sel.get({ key: 'lang' }).v, 'TypeScript');
      assert.strictEqual(sel.get({ key: 'vm' }).v, 'BEAM');
    } finally {
      db2.close();
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

console.log(`19-node-sqlite: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
