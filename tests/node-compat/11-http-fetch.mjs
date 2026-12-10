// Node.js compatibility test: node:http & Web Fetch API
import assert from 'node:assert/strict';
import http from 'node:http';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [11-http-fetch] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('Headers, Request, Response, Response.json, FormData', async () => {
  const h = new Headers({ 'Content-Type': 'application/json', 'X-Custom': 'one' });
  assert.strictEqual(h.get('content-type'), 'application/json');
  assert.strictEqual(h.has('x-custom'), true);
  h.append('x-custom', 'two');
  assert.strictEqual(h.get('x-custom'), 'one, two');
  h.delete('x-custom');
  assert.strictEqual(h.has('x-custom'), false);

  const req = new Request('http://example.com/api', {
    method: 'POST',
    headers: { 'X-Test': 'abc' },
    body: JSON.stringify({ ok: true }),
  });
  assert.strictEqual(req.method, 'POST');
  assert.strictEqual(req.headers.get('x-test'), 'abc');
  assert.deepStrictEqual(await req.json(), { ok: true });

  const res = Response.json({ hello: 'world' }, { status: 201, headers: { 'X-Res': '1' } });
  assert.strictEqual(res.status, 201);
  assert.strictEqual(res.ok, true);
  assert.strictEqual(res.headers.get('x-res'), '1');
  assert.ok(res.headers.get('content-type').includes('application/json'));
  assert.deepStrictEqual(await res.json(), { hello: 'world' });

  const fd = new FormData();
  fd.append('name', 'alice');
  fd.append('tag', 'a');
  fd.append('tag', 'b');
  assert.strictEqual(fd.get('name'), 'alice');
  assert.deepStrictEqual(fd.getAll('tag'), ['a', 'b']);
  assert.strictEqual(fd.has('name'), true);
});

// Start a local HTTP server on port 0 for http.get, http.request, chunked, and fetch tests
let finishCount = 0;
const server = http.createServer((req, res) => {
  res.on('finish', () => {
    finishCount++;
  });

  if (req.url === '/hello') {
    res.setHeader('X-Server', 'sunbeam-test');
    assert.strictEqual(res.getHeader('x-server'), 'sunbeam-test');
    assert.strictEqual(res.hasHeader('x-server'), true);
    res.setHeader('X-Temp', 'remove-me');
    res.removeHeader('X-Temp');
    assert.strictEqual(res.hasHeader('x-temp'), false);
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('hello http');
    return;
  }

  if (req.url === '/echo' && req.method === 'POST') {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = Buffer.concat(chunks).toString('utf8');
      res.writeHead(200, {
        'Content-Type': 'application/json',
        'X-Req-Header': req.headers['x-client'] || '',
      });
      res.end(JSON.stringify({ method: req.method, body, client: req.headers['x-client'] || '' }));
    });
    return;
  }

  if (req.url === '/chunked') {
    res.writeHead(200, { 'Content-Type': 'text/plain', 'Transfer-Encoding': 'chunked' });
    res.write('part1-');
    res.write('part2-');
    res.end('part3');
    return;
  }

  if (req.url === '/redirect') {
    res.writeHead(302, { Location: '/hello' });
    res.end();
    return;
  }

  res.writeHead(404);
  res.end('not found');
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const { port } = server.address();
const baseUrl = `http://127.0.0.1:${port}`;

try {
  await check('http.get & ServerResponse headers & finish event', async () => {
    const result = await new Promise((resolve, reject) => {
      http.get(`${baseUrl}/hello`, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          resolve({
            statusCode: res.statusCode,
            headers: res.headers,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
      }).on('error', reject);
    });
    assert.strictEqual(result.statusCode, 200);
    assert.strictEqual(result.headers['x-server'], 'sunbeam-test');
    assert.strictEqual(result.headers['x-temp'], undefined);
    assert.strictEqual(result.body, 'hello http');
    assert.ok(finishCount >= 1);
  });

  await check('http.request POST with body & custom headers', async () => {
    const payload = JSON.stringify({ msg: 'ping' });
    const result = await new Promise((resolve, reject) => {
      const req = http.request(
        `${baseUrl}/echo`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Content-Length': Buffer.byteLength(payload),
            'X-Client': 'node-compat',
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))));
        }
      );
      req.on('error', reject);
      req.write(payload);
      req.end();
    });
    assert.strictEqual(result.method, 'POST');
    assert.strictEqual(result.body, payload);
    assert.strictEqual(result.client, 'node-compat');
  });

  await check('http.get chunked response', async () => {
    const body = await new Promise((resolve, reject) => {
      http.get(`${baseUrl}/chunked`, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      }).on('error', reject);
    });
    assert.strictEqual(body, 'part1-part2-part3');
  });

  await check('fetch GET, POST JSON, custom headers, and redirect following', async () => {
    const r1 = await fetch(`${baseUrl}/hello`);
    assert.strictEqual(r1.status, 200);
    assert.strictEqual(r1.headers.get('x-server'), 'sunbeam-test');
    assert.strictEqual(await r1.text(), 'hello http');

    const r2 = await fetch(`${baseUrl}/echo`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Client': 'fetch-client' },
      body: JSON.stringify({ a: 1 }),
    });
    assert.strictEqual(r2.status, 200);
    const data = await r2.json();
    assert.strictEqual(data.method, 'POST');
    assert.strictEqual(data.client, 'fetch-client');
    assert.deepStrictEqual(JSON.parse(data.body), { a: 1 });

    // Redirect
    const r3 = await fetch(`${baseUrl}/redirect`);
    assert.strictEqual(r3.status, 200);
    assert.strictEqual(await r3.text(), 'hello http');
  });
} finally {
  await new Promise((resolve) => server.close(resolve));
}

console.log(`11-http-fetch: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
