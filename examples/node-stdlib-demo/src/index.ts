import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import os from "node:os";
import process from "node:process";
import { Buffer } from "node:buffer";
import { EventEmitter } from "node:events";
import { Readable, Writable, Transform, pipeline } from "node:stream";
import util from "node:util";
import { URL, URLSearchParams, fileURLToPath, pathToFileURL } from "node:url";
import querystring from "node:querystring";
import assert from "node:assert";
import strictAssert from "node:assert/strict";
import timers from "node:timers";
import timersPromises from "node:timers/promises";
import crypto from "node:crypto";
import zlib from "node:zlib";
import http from "node:http";
import net from "node:net";
import dgram from "node:dgram";
import dns from "node:dns";
import { execSync, spawnSync } from "node:child_process";
import { Worker, MessageChannel, isMainThread, threadId } from "node:worker_threads";
import { performance } from "node:perf_hooks";
import { AsyncLocalStorage } from "node:async_hooks";
import vm from "node:vm";
import nodeModule from "node:module";
import v8 from "node:v8";
import diagnostics_channel from "node:diagnostics_channel";
import { StringDecoder } from "node:string_decoder";
import nodeTest from "node:test";
import { DatabaseSync } from "node:sqlite";

async function testFsAndPath() {
  const tmpBase = fs.mkdtempSync(path.join(os.tmpdir(), "sunbeam-node-"));
  try {
    const fileA = path.join(tmpBase, "a.txt");
    fs.writeFileSync(fileA, "hello ");
    fs.appendFileSync(fileA, "beam");
    strictAssert.strictEqual(fs.existsSync(fileA), true);
    strictAssert.strictEqual(fs.readFileSync(fileA, "utf8"), "hello beam");
    const st = fs.statSync(fileA);
    strictAssert.strictEqual(st.isFile(), true);
    strictAssert.strictEqual(st.size, 10);

    const fileB = path.join(tmpBase, "b.txt");
    await fsp.writeFile(fileB, "async-content");
    const contentB = await fsp.readFile(fileB, "utf8");
    strictAssert.strictEqual(contentB, "async-content");

    const entries = fs.readdirSync(tmpBase).sort();
    strictAssert.deepStrictEqual(entries, ["a.txt", "b.txt"]);

    // path
    strictAssert.strictEqual(path.basename("/a/b/c.ts"), "c.ts");
    strictAssert.strictEqual(path.dirname("/a/b/c.ts"), "/a/b");
    strictAssert.strictEqual(path.extname("/a/b/c.ts"), ".ts");
    strictAssert.strictEqual(path.isAbsolute("/a/b"), true);
    strictAssert.strictEqual(path.isAbsolute("a/b"), false);
    strictAssert.strictEqual(path.normalize("/a/b/../c"), "/a/c");
  } finally {
    fs.rmSync(tmpBase, { recursive: true, force: true });
  }
}

function testOsProcessBuffer() {
  // os
  assert.ok(os.platform().length > 0);
  assert.ok(os.arch().length > 0);
  assert.ok(os.hostname().length > 0);
  assert.ok(os.tmpdir().length > 0);
  assert.ok(os.totalmem() > 0);
  assert.ok(Array.isArray(os.cpus()));

  // process
  assert.ok(typeof process.pid === "number" && process.pid > 0);
  assert.ok(process.cwd().length > 0);
  assert.ok(typeof process.hrtime.bigint() === "bigint");
  assert.ok(typeof process.uptime() === "number");

  // buffer
  const b1 = Buffer.from("Hello, BEAM!", "utf8");
  strictAssert.strictEqual(Buffer.isBuffer(b1), true);
  strictAssert.strictEqual(b1.toString("utf8"), "Hello, BEAM!");
  const hex = b1.toString("hex");
  strictAssert.strictEqual(Buffer.from(hex, "hex").toString("utf8"), "Hello, BEAM!");
  const b64 = b1.toString("base64");
  strictAssert.strictEqual(Buffer.from(b64, "base64").toString("utf8"), "Hello, BEAM!");

  const bNum = Buffer.alloc(4);
  bNum.writeUInt32BE(0x12345678, 0);
  strictAssert.strictEqual(bNum.readUInt32BE(0), 0x12345678);

  const combined = Buffer.concat([Buffer.from("foo"), Buffer.from("bar")]);
  strictAssert.strictEqual(combined.toString("utf8"), "foobar");
}

async function testEventsAndStreams() {
  // events
  const ee = new EventEmitter();
  const seen: string[] = [];
  const onMsg = (m: string) => seen.push(`on:${m}`);
  ee.on("msg", onMsg);
  ee.once("msg", (m: string) => seen.push(`once:${m}`));
  ee.emit("msg", "first");
  ee.emit("msg", "second");
  ee.off("msg", onMsg);
  ee.emit("msg", "third");
  strictAssert.deepStrictEqual(seen, ["on:first", "once:first", "on:second"]);

  // stream: Readable -> Transform -> Writable via pipeline
  const chunks: string[] = [];
  const src = Readable.from(["hello ", "stream ", "world"]);
  const upper = new Transform({
    transform(chunk: Buffer | string, _enc: string, cb: (err?: Error | null, data?: any) => void) {
      cb(null, String(chunk).toUpperCase());
    },
  });
  const sink = new Writable({
    write(chunk: Buffer | string, _enc: string, cb: (err?: Error | null) => void) {
      chunks.push(String(chunk));
      cb();
    },
  });

  await new Promise<void>((resolve, reject) => {
    pipeline(src, upper, sink, (err: Error | null) => {
      if (err) reject(err);
      else resolve();
    });
  });
  strictAssert.strictEqual(chunks.join(""), "HELLO STREAM WORLD");
}

async function testUtilUrlQsAssertTimers() {
  // util
  strictAssert.strictEqual(util.format("x=%d y=%s", 42, "ok"), "x=42 y=ok");
  assert.ok(util.inspect({ a: 1 }).includes("1"));
  strictAssert.strictEqual(util.isDeepStrictEqual({ a: [1, 2] }, { a: [1, 2] }), true);
  strictAssert.strictEqual(util.isDeepStrictEqual({ a: [1, 2] }, { a: [1, 3] }), false);

  const enc = new util.TextEncoder();
  const dec = new util.TextDecoder();
  strictAssert.strictEqual(dec.decode(enc.encode("utf8-✓")), "utf8-✓");

  const asyncCbFn = util.promisify((x: number, cb: (err: Error | null, val?: number) => void) => {
    cb(null, x + 10);
  });
  strictAssert.strictEqual(await asyncCbFn(32), 42);

  // url
  const u = new URL("https://example.com:8080/a/b?foo=1&bar=two#hash");
  strictAssert.strictEqual(u.hostname, "example.com");
  strictAssert.strictEqual(u.port, "8080");
  strictAssert.strictEqual(u.pathname, "/a/b");
  strictAssert.strictEqual(u.searchParams.get("foo"), "1");
  strictAssert.strictEqual(u.searchParams.get("bar"), "two");
  const sp = new URLSearchParams("k=1&k=2");
  sp.append("m", "3");
  strictAssert.strictEqual(sp.get("m"), "3");
  const fileUrl = pathToFileURL("/tmp/demo.txt");
  strictAssert.strictEqual(fileURLToPath(fileUrl), "/tmp/demo.txt");

  // querystring
  const parsedQs = querystring.parse("a=1&b=hello%20world");
  strictAssert.strictEqual(parsedQs.a, "1");
  strictAssert.strictEqual(parsedQs.b, "hello world");
  strictAssert.strictEqual(querystring.stringify({ x: "1", y: "2" }), "x=1&y=2");

  // assert.throws
  strictAssert.throws(() => {
    throw new TypeError("expected");
  });

  // timers & timers/promises
  let fired = false;
  await new Promise<void>((resolve) => {
    timers.setTimeout(() => {
      fired = true;
      resolve();
    }, 10);
  });
  strictAssert.strictEqual(fired, true);

  const timerVal = await timersPromises.setTimeout(10, "timer-ok");
  strictAssert.strictEqual(timerVal, "timer-ok");
}

function testCryptoAndZlib() {
  // sha256
  const hash = crypto.createHash("sha256").update("sunbeam").digest("hex");
  strictAssert.strictEqual(hash.length, 64);
  strictAssert.strictEqual(
    crypto.createHash("sha256").update("hello").digest("hex"),
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
  );

  // hmac
  const hmac = crypto.createHmac("sha256", "secret").update("payload").digest("hex");
  strictAssert.strictEqual(hmac.length, 64);

  // randomUUID & pbkdf2Sync
  const uuid = crypto.randomUUID();
  strictAssert.strictEqual(uuid.length, 36);
  const dk = crypto.pbkdf2Sync("password", "salt", 1000, 32, "sha256");
  strictAssert.strictEqual(dk.length, 32);

  // aes-256-gcm encrypt + decrypt
  const key = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv("aes-256-gcm", key, iv);
  const enc1 = cipher.update("Top secret BEAM message", "utf8");
  const enc2 = cipher.final();
  const ciphertext = Buffer.concat([enc1, enc2]);
  const tag = cipher.getAuthTag();

  const decipher = crypto.createDecipheriv("aes-256-gcm", key, iv);
  decipher.setAuthTag(tag);
  const dec1 = decipher.update(ciphertext);
  const dec2 = decipher.final();
  const plaintext = Buffer.concat([dec1, dec2]).toString("utf8");
  strictAssert.strictEqual(plaintext, "Top secret BEAM message");

  // zlib gzip/gunzip & deflate/inflate
  const raw = Buffer.from("compress me on OTP 29! ".repeat(20), "utf8");
  const gz = zlib.gzipSync(raw);
  assert.ok(gz.length < raw.length);
  strictAssert.strictEqual(zlib.gunzipSync(gz).toString("utf8"), raw.toString("utf8"));

  const def = zlib.deflateSync(raw);
  strictAssert.strictEqual(zlib.inflateSync(def).toString("utf8"), raw.toString("utf8"));
}

async function testHttpNetDgramDns() {
  // 1. Live HTTP server + http.get + global fetch on ephemeral port
  const server = http.createServer((req, res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true, url: req.url }));
  });

  await new Promise<void>((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve());
  });
  const addr = server.address() as { port: number };
  const port = addr.port;
  assert.ok(port > 0);

  try {
    // http.get
    const bodyViaHttpGet = await new Promise<string>((resolve, reject) => {
      http
        .get(`http://127.0.0.1:${port}/hello`, (res) => {
          let data = "";
          res.on("data", (chunk: Buffer | string) => {
            data += String(chunk);
          });
          res.on("end", () => resolve(data));
        })
        .on("error", reject);
    });
    const parsedGet = JSON.parse(bodyViaHttpGet);
    strictAssert.strictEqual(parsedGet.ok, true);
    strictAssert.strictEqual(parsedGet.url, "/hello");

    // global fetch
    const resp = await fetch(`http://127.0.0.1:${port}/via-fetch`);
    strictAssert.strictEqual(resp.status, 200);
    const parsedFetch = (await resp.json()) as { ok: boolean; url: string };
    strictAssert.strictEqual(parsedFetch.ok, true);
    strictAssert.strictEqual(parsedFetch.url, "/via-fetch");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }

  // 2. Live TCP echo server + client via node:net
  const tcpServer = net.createServer((socket) => {
    socket.on("data", (data: Buffer | string) => {
      socket.write(`echo:${String(data)}`);
    });
  });
  await new Promise<void>((resolve) => tcpServer.listen(0, "127.0.0.1", () => resolve()));
  const tcpPort = (tcpServer.address() as { port: number }).port;

  try {
    const echoed = await new Promise<string>((resolve, reject) => {
      const client = net.createConnection({ host: "127.0.0.1", port: tcpPort }, () => {
        client.write("ping-tcp");
      });
      client.on("data", (chunk: Buffer | string) => {
        client.end();
        resolve(String(chunk));
      });
      client.on("error", reject);
    });
    strictAssert.strictEqual(echoed, "echo:ping-tcp");
  } finally {
    await new Promise<void>((resolve) => tcpServer.close(() => resolve()));
  }

  // 3. Live UDP via node:dgram
  const udpRecv = dgram.createSocket("udp4");
  const udpSend = dgram.createSocket("udp4");
  try {
    const udpMsg = await new Promise<string>((resolve, reject) => {
      udpRecv.on("error", reject);
      udpRecv.on("message", (msg: Buffer | string) => {
        resolve(String(msg));
      });
      udpRecv.bind(0, "127.0.0.1", () => {
        const uPort = (udpRecv.address() as { port: number }).port;
        udpSend.send("hello-udp", uPort, "127.0.0.1");
      });
    });
    strictAssert.strictEqual(udpMsg, "hello-udp");
  } finally {
    udpRecv.close();
    udpSend.close();
  }

  // 4. DNS lookup
  const dnsAddr = await new Promise<string>((resolve, reject) => {
    dns.lookup("localhost", (err: Error | null, address: string) => {
      if (err) reject(err);
      else resolve(address);
    });
  });
  assert.ok(dnsAddr === "127.0.0.1" || dnsAddr === "::1");
}

async function testChildProcessWorkersHooksAndExtras() {
  // child_process
  const out = execSync("echo sunbeam-child").toString().trim();
  strictAssert.strictEqual(out, "sunbeam-child");
  const sp = spawnSync("echo", ["spawn-ok"], { encoding: "utf8" });
  strictAssert.strictEqual(sp.status, 0);
  strictAssert.strictEqual(String(sp.stdout).trim(), "spawn-ok");

  // worker_threads: MessageChannel + real Worker
  strictAssert.strictEqual(isMainThread, true);
  assert.ok(typeof threadId === "number");

  const mc = new MessageChannel();
  const chMsg = await new Promise<string>((resolve) => {
    mc.port1.on("message", (val: string) => resolve(val));
    mc.port2.postMessage("beam-channel-msg");
  });
  strictAssert.strictEqual(chMsg, "beam-channel-msg");
  mc.port1.close();
  mc.port2.close();

  const workerResult = await new Promise<any>((resolve, reject) => {
    const w = new Worker("parentPort.postMessage(workerData.x * 2)", {
      eval: true,
      workerData: { x: 21 },
    });
    w.on("message", (msg: any) => resolve(msg));
    w.on("error", reject);
  });
  strictAssert.strictEqual(workerResult, 42);

  // perf_hooks
  const t0 = performance.now();
  performance.mark("start-work");
  performance.mark("end-work");
  performance.measure("work", "start-work", "end-work");
  const t1 = performance.now();
  assert.ok(t1 >= t0);

  // async_hooks: AsyncLocalStorage
  const als = new AsyncLocalStorage<{ reqId: string }>();
  const alsVal = await als.run({ reqId: "req-777" }, async () => {
    await timersPromises.setTimeout(5);
    return als.getStore()?.reqId;
  });
  strictAssert.strictEqual(alsVal, "req-777");

  // vm
  const vmRes = vm.runInNewContext("a + b", { a: 19, b: 23 });
  strictAssert.strictEqual(vmRes, 42);

  // module
  assert.ok(Array.isArray(nodeModule.builtinModules));
  strictAssert.strictEqual(nodeModule.isBuiltin("node:fs"), true);
  strictAssert.strictEqual(nodeModule.isBuiltin("not-a-builtin-xyz"), false);

  // v8
  const heap = v8.getHeapStatistics();
  assert.ok(heap.total_heap_size > 0);
  const ser = v8.serialize({ k: "v", n: 99 });
  strictAssert.deepStrictEqual(v8.deserialize(ser), { k: "v", n: 99 });

  // diagnostics_channel
  const dc = diagnostics_channel.channel("sunbeam:test");
  let dcReceived: any = null;
  const sub = (msg: any) => {
    dcReceived = msg;
  };
  dc.subscribe(sub);
  dc.publish({ event: "ping" });
  dc.unsubscribe(sub);
  strictAssert.deepStrictEqual(dcReceived, { event: "ping" });

  // string_decoder (multi-byte UTF-8 split across chunks: € = 0xE2 0x82 0xAC)
  const sd = new StringDecoder("utf8");
  const part1 = sd.write(Buffer.from([0xe2, 0x82]));
  const part2 = sd.write(Buffer.from([0xac]));
  strictAssert.strictEqual(part1 + part2 + sd.end(), "€");

  // node:test
  assert.ok(typeof nodeTest.test === "function");
  assert.ok(typeof nodeTest.describe === "function");

  // node:sqlite
  const db = new DatabaseSync(":memory:");
  db.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER)");
  const ins = db.prepare("INSERT INTO kv (k, v) VALUES (?, ?)");
  ins.run("beam", 29);
  ins.run("ts", 5);
  const row = db.prepare("SELECT k, v FROM kv WHERE k = ?").get("beam") as { k: string; v: number };
  strictAssert.strictEqual(row.k, "beam");
  strictAssert.strictEqual(row.v, 29);
  const allRows = db.prepare("SELECT k, v FROM kv ORDER BY v DESC").all() as Array<{ k: string; v: number }>;
  strictAssert.strictEqual(allRows.length, 2);
  db.close();
}

async function main() {
  await testFsAndPath();
  testOsProcessBuffer();
  await testEventsAndStreams();
  await testUtilUrlQsAssertTimers();
  testCryptoAndZlib();
  await testHttpNetDgramDns();
  await testChildProcessWorkersHooksAndExtras();
  console.log("PROOF 2 PASSED: node-stdlib-demo");
}

main().catch((e) => {
  console.error("PROOF 2 FAILED:", e);
  process.exit(1);
});
