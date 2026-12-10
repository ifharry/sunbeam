// Node.js compatibility test: node:os, node:process, node:child_process
import assert from 'node:assert/strict';
import os from 'node:os';
import proc from 'node:process';
import cp from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

let passed = 0;
let failed = 0;
async function check(name, fn) {
  try {
    await fn();
    passed++;
  } catch (err) {
    failed++;
    console.error(`FAIL [14-os-process-child] ${name}: ${err && err.stack ? err.stack : err}`);
  }
}

await check('node:os basic system info', () => {
  assert.strictEqual(typeof os.platform(), 'string');
  assert.ok(os.platform().length > 0);
  assert.strictEqual(typeof os.arch(), 'string');
  assert.ok(Array.isArray(os.cpus()));
  assert.ok(os.cpus().length >= 1);
  assert.ok(os.totalmem() > 0);
  assert.ok(os.freemem() > 0);
  assert.strictEqual(typeof os.hostname(), 'string');
  assert.ok(os.hostname().length > 0);
  assert.strictEqual(typeof os.homedir(), 'string');
  assert.strictEqual(typeof os.tmpdir(), 'string');
  assert.ok(os.endianness() === 'LE' || os.endianness() === 'BE');
  assert.ok(os.EOL === '\n' || os.EOL === '\r\n');
  assert.strictEqual(typeof os.networkInterfaces(), 'object');
  assert.ok(os.availableParallelism() >= 1);
});

await check('node:process argv, env, cwd/chdir, pid, hrtime.bigint, memoryUsage, uptime, EventEmitter', () => {
  assert.ok(Array.isArray(proc.argv));
  assert.ok(proc.argv.length >= 1);

  proc.env.SUNBEAM_COMPAT_VAR = 'hello123';
  assert.strictEqual(proc.env.SUNBEAM_COMPAT_VAR, 'hello123');
  delete proc.env.SUNBEAM_COMPAT_VAR;
  assert.strictEqual(proc.env.SUNBEAM_COMPAT_VAR, undefined);

  const origCwd = proc.cwd();
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'sunbeam-chdir-'));
  try {
    proc.chdir(tmp);
    assert.strictEqual(fs.realpathSync(proc.cwd()), fs.realpathSync(tmp));
  } finally {
    proc.chdir(origCwd);
    fs.rmSync(tmp, { recursive: true, force: true });
  }

  assert.strictEqual(typeof proc.pid, 'number');
  assert.ok(proc.pid > 0);

  const t1 = proc.hrtime.bigint();
  const t2 = proc.hrtime.bigint();
  assert.strictEqual(typeof t1, 'bigint');
  assert.ok(t2 >= t1);

  const mem = proc.memoryUsage();
  assert.strictEqual(typeof mem.rss, 'number');
  assert.ok(mem.rss > 0);
  assert.strictEqual(typeof proc.uptime(), 'number');
  assert.ok(proc.uptime() >= 0);

  // process is an EventEmitter
  let gotCustom = false;
  const handler = () => {
    gotCustom = true;
  };
  proc.on('sunbeamCompatEvent', handler);
  proc.emit('sunbeamCompatEvent');
  proc.off('sunbeamCompatEvent', handler);
  assert.strictEqual(gotCustom, true);
});

await check('child_process execSync & spawnSync (stdout, stderr, status, stdin, env, cwd)', () => {
  const out = cp.execSync('echo hello-exec', { encoding: 'utf8' });
  assert.strictEqual(out.trim(), 'hello-exec');

  const sp = cp.spawnSync('sh', ['-c', 'echo "out:$MY_VAR"; echo "err-msg" >&2; cat'], {
    input: 'from-stdin',
    encoding: 'utf8',
    env: { ...process.env, MY_VAR: 'val42' },
    cwd: os.tmpdir(),
  });
  assert.strictEqual(sp.status, 0);
  assert.ok(sp.stdout.includes('out:val42'));
  assert.ok(sp.stdout.includes('from-stdin'));
  assert.ok(sp.stderr.includes('err-msg'));

  const failSp = cp.spawnSync('sh', ['-c', 'exit 7']);
  assert.strictEqual(failSp.status, 7);
});

await check('child_process exec & spawn async', async () => {
  const execOut = await new Promise((resolve, reject) => {
    cp.exec('printf "async-exec"', (err, stdout) => (err ? reject(err) : resolve(stdout)));
  });
  assert.strictEqual(execOut, 'async-exec');

  const spawnRes = await new Promise((resolve, reject) => {
    const child = cp.spawn('sh', ['-c', 'read line; echo "got:$line"; echo "e1" >&2; exit 0']);
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => {
      stdout += d.toString('utf8');
    });
    child.stderr.on('data', (d) => {
      stderr += d.toString('utf8');
    });
    child.on('error', reject);
    child.on('close', (code) => resolve({ code, stdout, stderr }));
    child.stdin.write('hello-pipe\n');
    child.stdin.end();
  });
  assert.strictEqual(spawnRes.code, 0);
  assert.strictEqual(spawnRes.stdout.trim(), 'got:hello-pipe');
  assert.strictEqual(spawnRes.stderr.trim(), 'e1');
});

console.log(`14-os-process-child: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
