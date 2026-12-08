// Node.js compatibility test: node:url & node:querystring
import assert from 'node:assert/strict';
import url, { URL, URLSearchParams, fileURLToPath, pathToFileURL } from 'node:url';
import querystring from 'node:querystring';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [06-url-querystring] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('URL getters, setters, relative base, live searchParams', () => {
  const u = new URL('https://user:pass@example.com:8443/p/a/t/h?a=1&b=two#frag');
  assert.strictEqual(u.protocol, 'https:');
  assert.strictEqual(u.username, 'user');
  assert.strictEqual(u.password, 'pass');
  assert.strictEqual(u.hostname, 'example.com');
  assert.strictEqual(u.port, '8443');
  assert.strictEqual(u.host, 'example.com:8443');
  assert.strictEqual(u.origin, 'https://example.com:8443');
  assert.strictEqual(u.pathname, '/p/a/t/h');
  assert.strictEqual(u.search, '?a=1&b=two');
  assert.strictEqual(u.hash, '#frag');

  // Setters
  u.pathname = '/new/path';
  u.port = '9000';
  u.hash = 'sec';
  assert.strictEqual(u.href, 'https://user:pass@example.com:9000/new/path?a=1&b=two#sec');

  // Live searchParams sync
  u.searchParams.append('c', '3');
  assert.strictEqual(u.search, '?a=1&b=two&c=3');
  u.searchParams.delete('a');
  assert.strictEqual(u.search, '?b=two&c=3');

  // Relative URL with base
  const rel = new URL('../other?x=1', 'https://example.com/dir/page.html');
  assert.strictEqual(rel.href, 'https://example.com/other?x=1');
});

await check('URL.canParse & URL.parse', () => {
  assert.strictEqual(URL.canParse('https://example.com/ok'), true);
  assert.strictEqual(URL.canParse('/rel', 'https://example.com'), true);
  assert.strictEqual(URL.canParse('not a valid url'), false);

  const parsed = URL.parse('https://example.com/test?q=1');
  assert.ok(parsed instanceof URL);
  assert.strictEqual(parsed.pathname, '/test');
  assert.strictEqual(URL.parse(':::bad:::'), null);
});

await check('URLSearchParams CRUD, sort, size, iterators', () => {
  const sp = new URLSearchParams('b=2&a=1&a=3');
  assert.strictEqual(sp.size, 3);
  assert.strictEqual(sp.get('a'), '1');
  assert.deepStrictEqual(sp.getAll('a'), ['1', '3']);
  assert.strictEqual(sp.get('missing'), null);
  assert.strictEqual(sp.has('b'), true);
  assert.strictEqual(sp.has('a', '3'), true);
  assert.strictEqual(sp.has('a', '999'), false);

  sp.set('b', '20');
  assert.strictEqual(sp.get('b'), '20');
  sp.append('c', 'hello world');
  assert.strictEqual(sp.toString(), 'b=20&a=1&a=3&c=hello+world');

  sp.sort();
  assert.deepStrictEqual([...sp.entries()], [
    ['a', '1'],
    ['a', '3'],
    ['b', '20'],
    ['c', 'hello world'],
  ]);
  assert.deepStrictEqual([...sp.keys()], ['a', 'a', 'b', 'c']);
  assert.deepStrictEqual([...sp.values()], ['1', '3', '20', 'hello world']);

  sp.delete('a', '1');
  assert.deepStrictEqual(sp.getAll('a'), ['3']);
  sp.delete('a');
  assert.strictEqual(sp.has('a'), false);
});

await check('fileURLToPath & pathToFileURL', () => {
  const fileUrl = pathToFileURL('/tmp/hello world/test.txt');
  assert.ok(fileUrl instanceof URL);
  assert.strictEqual(fileUrl.protocol, 'file:');
  assert.strictEqual(fileUrl.href, 'file:///tmp/hello%20world/test.txt');
  assert.strictEqual(fileURLToPath(fileUrl), '/tmp/hello world/test.txt');
  assert.strictEqual(fileURLToPath('file:///var/log/app.log'), '/var/log/app.log');
});

await check('legacy url.parse, url.format, url.resolve', () => {
  const p = url.parse('http://example.com:8080/foo/bar?x=1&y=2#top', true);
  assert.strictEqual(p.protocol, 'http:');
  assert.strictEqual(p.hostname, 'example.com');
  assert.strictEqual(p.port, '8080');
  assert.strictEqual(p.pathname, '/foo/bar');
  assert.strictEqual(p.hash, '#top');
  assert.deepStrictEqual({ ...p.query }, { x: '1', y: '2' });

  const formatted = url.format({
    protocol: 'https',
    hostname: 'node.test',
    pathname: '/api',
    query: { page: '2' },
  });
  assert.strictEqual(formatted, 'https://node.test/api?page=2');

  assert.strictEqual(url.resolve('http://example.com/one/two', '../three'), 'http://example.com/three');
});

await check('node:querystring parse, stringify, escape, unescape, repeated keys, custom sep/eq', () => {
  const parsed = querystring.parse('foo=bar&abc=xyz&abc=123');
  assert.strictEqual(parsed.foo, 'bar');
  assert.deepStrictEqual(parsed.abc, ['xyz', '123']);

  assert.strictEqual(
    querystring.stringify({ foo: 'bar', baz: ['qux', 'quux'], corge: '' }),
    'foo=bar&baz=qux&baz=quux&corge='
  );

  const custom = querystring.parse('a:1;b:two;a:3', ';', ':');
  assert.deepStrictEqual(custom.a, ['1', '3']);
  assert.strictEqual(custom.b, 'two');
  assert.strictEqual(querystring.stringify({ a: '1', b: 'two' }, ';', ':'), 'a:1;b:two');

  assert.strictEqual(querystring.escape('hello world/a&b'), 'hello%20world%2Fa%26b');
  assert.strictEqual(querystring.unescape('hello%20world%21'), 'hello world!');
  assert.strictEqual(querystring.parse('msg=hello+world%21').msg, 'hello world!');
});

console.log(`06-url-querystring: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
