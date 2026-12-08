// Benchmark 13: node:sqlite (DatabaseSync) — 2,000 prepared INSERTs, 2,000 SELECT get(), 200 UPDATEs, 200 ORDER BY LIMIT all()
import { DatabaseSync } from 'node:sqlite';
import { performance } from 'node:perf_hooks';

const ROW_COUNT = 2000;
const QUERY_ROUNDS = 200;

const t0 = performance.now();

const db = new DatabaseSync(':memory:');
try {
  db.exec(`
    CREATE TABLE items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      code TEXT NOT NULL,
      category INTEGER NOT NULL,
      score INTEGER NOT NULL
    );
  `);

  const insertStmt = db.prepare('INSERT INTO items (code, category, score) VALUES (?, ?, ?)');
  const getStmt = db.prepare('SELECT id, code, score FROM items WHERE id = ?');
  const updateStmt = db.prepare('UPDATE items SET score = ? WHERE id = ?');
  const topStmt = db.prepare('SELECT id, score FROM items WHERE category = ? ORDER BY score DESC LIMIT ?');

  let checksum = 0;

  for (let i = 1; i <= ROW_COUNT; i++) {
    const res = insertStmt.run(`item-${i}`, i & 15, (i * 37) % 10000);
    checksum = (checksum + Number(res.lastInsertRowid)) >>> 0;
  }

  for (let i = 1; i <= ROW_COUNT; i++) {
    const row = getStmt.get(i);
    if (!row || row.id !== i) {
      throw new Error(`Missing row ${i}`);
    }
    checksum = (Math.imul(checksum ^ row.score, 16777619) + row.code.length) >>> 0;
  }

  for (let i = 1; i <= QUERY_ROUNDS; i++) {
    const id = (i * 7) % ROW_COUNT + 1;
    updateStmt.run((i * 101) % 10000, id);
  }

  for (let i = 0; i < QUERY_ROUNDS; i++) {
    const rows = topStmt.all(i & 15, 5);
    for (let j = 0; j < rows.length; j++) {
      checksum = (checksum + rows[j].id + rows[j].score) >>> 0;
    }
  }

  const elapsed = performance.now() - t0;
  const ops = ROW_COUNT * 2 + QUERY_ROUNDS * 2;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;

  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  db.close();
}
