// Benchmark 07: node:net — live TCP echo server on port 0, 32 concurrent sockets x 64KB = 2MB verified data
import net from 'node:net';
import { performance } from 'node:perf_hooks';

const SOCKET_COUNT = 32;
const CHUNK_SIZE = 4096;
const CHUNKS_PER_SOCKET = 16; // 64KB per socket -> 2MB total
const BYTES_PER_SOCKET = CHUNK_SIZE * CHUNKS_PER_SOCKET;

const server = net.createServer((socket) => {
  socket.on('data', (chunk) => {
    socket.write(chunk);
  });
  socket.on('end', () => {
    socket.end();
  });
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const { port } = server.address();

// Pre-build deterministic 64KB buffers (16 x 4KB chunks) per socket
const socketPayloads = [];
for (let s = 0; s < SOCKET_COUNT; s++) {
  const full = Buffer.alloc(BYTES_PER_SOCKET);
  for (let off = 0; off < BYTES_PER_SOCKET; off += 4) {
    full.writeUInt32BE((Math.imul(s + 1, 2654435761) ^ off) >>> 0, off);
  }
  const chunks = [];
  for (let c = 0; c < CHUNKS_PER_SOCKET; c++) {
    chunks.push(full.subarray(c * CHUNK_SIZE, (c + 1) * CHUNK_SIZE));
  }
  socketPayloads.push({ full, chunks });
}

try {
  const t0 = performance.now();

  const results = await Promise.all(
    socketPayloads.map(({ full, chunks }, idx) => {
      return new Promise((resolve, reject) => {
        const received = [];
        let rxBytes = 0;
        const client = net.createConnection({ host: '127.0.0.1', port }, () => {
          for (let c = 0; c < chunks.length; c++) {
            client.write(chunks[c]);
          }
          client.end();
        });
        client.on('data', (d) => {
          received.push(d);
          rxBytes += d.length;
        });
        client.on('end', () => {
          const echoed = Buffer.concat(received);
          if (rxBytes !== BYTES_PER_SOCKET || !echoed.equals(full)) {
            reject(new Error(`TCP echo mismatch on socket ${idx}: got ${rxBytes} bytes`));
            return;
          }
          const w0 = echoed.readUInt32BE(0);
          const w1 = echoed.readUInt32BE(BYTES_PER_SOCKET >>> 1);
          const w2 = echoed.readUInt32BE(BYTES_PER_SOCKET - 4);
          resolve((w0 ^ w1 ^ w2 ^ rxBytes) >>> 0);
        });
        client.on('error', reject);
      });
    })
  );

  const elapsed = performance.now() - t0;

  let checksum = 0;
  for (let i = 0; i < results.length; i++) {
    checksum = (checksum + results[i]) >>> 0;
  }

  const ops = SOCKET_COUNT * CHUNKS_PER_SOCKET;
  const opsPerSec = elapsed > 0 ? Math.round((ops * 1000) / elapsed) : 0;
  console.log(
    `OK checksum=${checksum.toString(16).padStart(8, '0')} elapsed_ms=${elapsed.toFixed(2)} ops=${ops} ops_per_sec=${opsPerSec}`
  );
} finally {
  await new Promise((resolve) => server.close(resolve));
}
