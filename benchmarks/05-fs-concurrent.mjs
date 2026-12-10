// Benchmark 05: node:fs & node:fs/promises — 256 files, 4 rounds of concurrent readFile + stat (2,048 ops)
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { performance } from 'node:perf_hooks';

const FILE_COUNT = 256;
const ROUNDS = 4;

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'sunbeam-bench-fs-'));
const filePaths = [];

try {
  // Setup: create 256 deterministic 4KB files (outside timed read/stat workload, or include write?
  // Brief: create 256 temp files, read & stat all 256 concurrently across 4 rounds (1,024 readFile + 1,024 stat ops))
  const template = 'abcdefghijklmnopqrstuvwxyz0123456789-SUNBEAM-FS-BENCH-\n'.repeat(75); // ~4050 bytes
  const t0 = performance.now();

  const writePromises = [];
  for (let i = 0; i < FILE_COUNT; i++) {
    const p = path.join(tmpDir, `file-${String(i).padStart(3, '0')}.txt`);
    filePaths.push(p);
    const content = `HEADER:${i}:${i * 31}\n${template}`;
    writePromises.push(fsp.writeFile(p, content, 'utf8'));
  }
  await Promise.all(writePromises);

  let totalBytes = 0;
  let checksum = 0;

  for (let r = 0; r < ROUNDS; r++) {
    const roundResults = await Promise.all(
      filePaths.map(async (fp, idx) => {
        const [data, st] = await Promise.all([fsp.readFile(fp), fsp.stat(fp)]);
        if (data.length !== st.size) {
          throw new Error(`Size mismatch for ${fp}: ${data.length} vs ${st.size}`);
        }
        // Checksum over start, middle, end 32-bit words + size + index
        const w0 = data.readUInt32BE(0);
        const w1 = data.readUInt32BE(data.length >>> 1);
        const w2 = data.readUInt32BE(data.length - 4);
        return {
          size: data.length,
          h: (Math.imul(w0 ^ w1 ^ w2 ^ data.length, 16777619) + idx + r) >>> 0,
        };
      })
    );
    for (let i = 0; i < roundResults.length; i++) {
      totalBytes += roundResults[i].size;
      checksum = (checksum + roundResults[i].h) >>> 0;
    }
  }

  const elapsed = performance.now() - t0;
  checksum = (checksum ^ totalBytes) >>> 0;

  const ops = FILE_COUNT + FILE_COUNT * ROUNDS * 2;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
