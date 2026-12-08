// Node.js compatibility test: node:path, node:path/posix, node:path/win32
import assert from 'node:assert/strict';
import path from 'node:path';
import posix from 'node:path/posix';
import win32 from 'node:path/win32';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [04-path] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('posix join & normalize', () => {
  assert.strictEqual(posix.join('/foo', 'bar', 'baz/asdf', 'quux', '..'), '/foo/bar/baz/asdf');
  assert.strictEqual(posix.join('foo', '', 'bar'), 'foo/bar');
  assert.strictEqual(posix.join(), '.');
  assert.strictEqual(posix.join('.', 'x/b', '..', '/b/c.js'), 'x/b/c.js');
  assert.strictEqual(posix.join('/a', '/b'), '/a/b');
  assert.strictEqual(posix.join('a/', 'b/'), 'a/b/');

  assert.strictEqual(posix.normalize('/foo/bar//baz/asdf/quux/..'), '/foo/bar/baz/asdf');
  assert.strictEqual(posix.normalize(''), '.');
  assert.strictEqual(posix.normalize('./a/b/../c/'), 'a/c/');
  assert.strictEqual(posix.normalize('/../..'), '/');
  assert.strictEqual(posix.normalize('a/../../b'), '../b');
});

await check('posix resolve & isAbsolute & relative', () => {
  assert.strictEqual(posix.resolve('/foo/bar', './baz'), '/foo/bar/baz');
  assert.strictEqual(posix.resolve('/foo/bar', '/tmp/file/'), '/tmp/file');
  assert.strictEqual(posix.resolve('/a/b', '../c', 'd'), '/a/c/d');

  assert.strictEqual(posix.isAbsolute('/foo/bar'), true);
  assert.strictEqual(posix.isAbsolute('/'), true);
  assert.strictEqual(posix.isAbsolute('foo/bar'), false);
  assert.strictEqual(posix.isAbsolute('.'), false);
  assert.strictEqual(posix.isAbsolute(''), false);

  assert.strictEqual(posix.relative('/data/orandea/test/aaa', '/data/orandea/impl/bbb'), '../../impl/bbb');
  assert.strictEqual(posix.relative('/a/b', '/a/b'), '');
  assert.strictEqual(posix.relative('/a/b', '/a/b/c/d'), 'c/d');
  assert.strictEqual(posix.relative('/a/b/c', '/a'), '../..');
});

await check('posix dirname, basename, extname (dot files & trailing slashes)', () => {
  assert.strictEqual(posix.dirname('/foo/bar/baz/asdf/quux'), '/foo/bar/baz/asdf');
  assert.strictEqual(posix.dirname('/foo/bar/'), '/foo');
  assert.strictEqual(posix.dirname('/foo'), '/');
  assert.strictEqual(posix.dirname('/'), '/');
  assert.strictEqual(posix.dirname('foo'), '.');
  assert.strictEqual(posix.dirname(''), '.');

  assert.strictEqual(posix.basename('/foo/bar/baz/asdf/quux.html'), 'quux.html');
  assert.strictEqual(posix.basename('/foo/bar/baz/asdf/quux.html', '.html'), 'quux');
  assert.strictEqual(posix.basename('/foo/bar/'), 'bar');
  assert.strictEqual(posix.basename('/'), '');
  assert.strictEqual(posix.basename('.bashrc'), '.bashrc');
  assert.strictEqual(posix.basename('.bashrc', '.bashrc'), '');

  assert.strictEqual(posix.extname('index.html'), '.html');
  assert.strictEqual(posix.extname('index.coffee.md'), '.md');
  assert.strictEqual(posix.extname('index.'), '.');
  assert.strictEqual(posix.extname('index'), '');
  assert.strictEqual(posix.extname('.index'), '');
  assert.strictEqual(posix.extname('.index.md'), '.md');
  assert.strictEqual(posix.extname('..'), '');
  assert.strictEqual(posix.extname('.'), '');
  assert.strictEqual(posix.extname('/a.b/c'), '');
});

await check('posix parse & format', () => {
  const parsed = posix.parse('/home/user/dir/file.txt');
  assert.deepStrictEqual(parsed, {
    root: '/',
    dir: '/home/user/dir',
    base: 'file.txt',
    ext: '.txt',
    name: 'file',
  });
  assert.strictEqual(posix.format(parsed), '/home/user/dir/file.txt');

  assert.deepStrictEqual(posix.parse('.gitignore'), {
    root: '',
    dir: '',
    base: '.gitignore',
    ext: '',
    name: '.gitignore',
  });

  assert.strictEqual(posix.format({ dir: '/a/b', name: 'c', ext: '.js' }), '/a/b/c.js');
  assert.strictEqual(posix.format({ root: '/', base: 'file.txt' }), '/file.txt');
  assert.strictEqual(posix.sep, '/');
  assert.strictEqual(posix.delimiter, ':');
});

await check('win32 paths (drive letters, backslashes, parse/format/isAbsolute/dirname/basename/extname)', () => {
  assert.strictEqual(win32.sep, '\\');
  assert.strictEqual(win32.delimiter, ';');

  assert.strictEqual(win32.isAbsolute('C:\\foo\\bar'), true);
  assert.strictEqual(win32.isAbsolute('C:/foo/bar'), true);
  assert.strictEqual(win32.isAbsolute('//server/share'), true);
  assert.strictEqual(win32.isAbsolute('\\foo'), true);
  assert.strictEqual(win32.isAbsolute('foo\\bar'), false);
  assert.strictEqual(win32.isAbsolute('C:foo'), false);

  assert.strictEqual(win32.normalize('C:\\temp\\\\foo\\bar\\..\\'), 'C:\\temp\\foo\\');
  assert.strictEqual(win32.join('C:\\foo', 'bar', '..', 'baz\\qux'), 'C:\\foo\\baz\\qux');
  assert.strictEqual(win32.dirname('C:\\path\\dir\\file.txt'), 'C:\\path\\dir');
  assert.strictEqual(win32.basename('C:\\path\\dir\\file.txt'), 'file.txt');
  assert.strictEqual(win32.basename('C:\\path\\dir\\file.txt', '.txt'), 'file');
  assert.strictEqual(win32.extname('C:\\path\\file.tar.gz'), '.gz');

  const wp = win32.parse('C:\\path\\dir\\file.txt');
  assert.deepStrictEqual(wp, {
    root: 'C:\\',
    dir: 'C:\\path\\dir',
    base: 'file.txt',
    ext: '.txt',
    name: 'file',
  });
  assert.strictEqual(win32.format(wp), 'C:\\path\\dir\\file.txt');
  assert.strictEqual(win32.relative('C:\\orandea\\test\\aaa', 'C:\\orandea\\impl\\bbb'), '..\\..\\impl\\bbb');
});

await check('default path exports posix & win32 namespaces', () => {
  assert.strictEqual(path.posix, posix);
  assert.strictEqual(path.win32, win32);
  assert.strictEqual(typeof path.join, 'function');
  assert.strictEqual(typeof path.resolve, 'function');
});

console.log(`04-path: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
