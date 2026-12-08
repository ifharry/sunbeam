// Node.js compatibility test: node:net, node:dgram, node:dns & node:dns/promises
import assert from 'node:assert/strict';
import net from 'node:net';
import dgram from 'node:dgram';
import dns from 'node:dns';
import dnsPromises from 'node:dns/promises';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [12-net-dgram-dns] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('net.isIP, isIPv4, isIPv6', () => {
  assert.strictEqual(net.isIP('127.0.0.1'), 4);
  assert.strictEqual(net.isIP('::1'), 6);
  assert.strictEqual(net.isIP('2001:db8::1'), 6);
  assert.strictEqual(net.isIP('not-an-ip'), 0);
  assert.strictEqual(net.isIPv4('192.168.0.1'), true);
  assert.strictEqual(net.isIPv4('::1'), false);
  assert.strictEqual(net.isIPv6('::1'), true);
  assert.strictEqual(net.isIPv6('127.0.0.1'), false);
});

await check('net TCP server/client echo, multiple chunks, half-close, address()', async () => {
  const server = net.createServer({ allowHalfOpen: true }, (socket) => {
    const received = [];
    socket.on('data', (chunk) => {
      received.push(chunk);
    });
    socket.on('end', () => {
      const full = Buffer.concat(received).toString('utf8');
      socket.end(`ECHO:${full}`);
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  assert.strictEqual(addr.address, '127.0.0.1');
  assert.strictEqual(typeof addr.port, 'number');
  assert.ok(addr.port > 0);

  try {
    const reply = await new Promise((resolve, reject) => {
      const client = net.createConnection({ host: '127.0.0.1', port: addr.port }, () => {
        client.write('chunk-1|');
        client.write('chunk-2|');
        client.end('chunk-3'); // half-close write side
      });
      const chunks = [];
      client.on('data', (c) => chunks.push(c));
      client.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      client.on('error', reject);
    });
    assert.strictEqual(reply, 'ECHO:chunk-1|chunk-2|chunk-3');
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

await check('dgram UDP echo', async () => {
  const server = dgram.createSocket('udp4');
  const client = dgram.createSocket('udp4');

  await new Promise((resolve) => server.bind(0, '127.0.0.1', resolve));
  const srvAddr = server.address();

  server.on('message', (msg, rinfo) => {
    server.send(Buffer.from(`UDP:${msg.toString('utf8')}`), rinfo.port, rinfo.address);
  });

  try {
    const reply = await new Promise((resolve, reject) => {
      client.on('error', reject);
      client.on('message', (msg) => resolve(msg.toString('utf8')));
      client.send(Buffer.from('hello-udp'), srvAddr.port, '127.0.0.1');
    });
    assert.strictEqual(reply, 'UDP:hello-udp');
  } finally {
    await new Promise((resolve) => client.close(resolve));
    await new Promise((resolve) => server.close(resolve));
  }
});

await check('dns.lookup & dns/promises.lookup localhost', async () => {
  const cbRes = await new Promise((resolve, reject) => {
    dns.lookup('localhost', (err, address, family) => {
      if (err) reject(err);
      else resolve({ address, family });
    });
  });
  assert.ok(cbRes.address === '127.0.0.1' || cbRes.address === '::1');
  assert.ok(cbRes.family === 4 || cbRes.family === 6);

  const promRes = await dnsPromises.lookup('localhost');
  assert.ok(promRes.address === '127.0.0.1' || promRes.address === '::1');
  assert.ok(promRes.family === 4 || promRes.family === 6);
});

console.log(`12-net-dgram-dns: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
