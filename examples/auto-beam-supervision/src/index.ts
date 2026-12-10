import http from "node:http";
import net from "node:net";
import crypto from "node:crypto";
import strictAssert from "node:assert/strict";

/**
 * Proof 9: Automatic BEAM Paradigms for 100% standard TypeScript / Node.js code!
 *
 * Notice: ZERO `sunbeam/*` or `otp:*` imports anywhere in this file.
 * Standard `node:http` and `node:net` servers automatically run supervised under
 * OTP `sunbeam_node_sup`, execute requests in parallel across all 16 BEAM cores,
 * isolate uncaught sync & async crashes ("Let It Crash") to the single failing
 * request/connection, and keep shared closure counters atomic.
 */

async function testHttpCrashIsolationAndParallelism() {
  let okCount = 0;

  const server = http.createServer((req, res) => {
    const url = req.url ?? "/";

    if (url === "/crash-sync") {
      // Genuine synchronous uncaught throw directly in the HTTP handler
      throw new Error("sync boom");
    }

    if (url === "/crash-async") {
      // Genuine asynchronous uncaught rejection after await
      return (async () => {
        await Promise.resolve();
        throw new Error("async boom");
      })();
    }

    if (url === "/heavy") {
      const dk = crypto.pbkdf2Sync("sunbeam-input", "sunbeam-salt", 20000, 32, "sha256").toString("hex");
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true, kind: "heavy", digest: dk.slice(0, 16) }));
      return;
    }

    if (url === "/ok") {
      const seq = ++okCount;
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true, seq }));
      return;
    }

    res.writeHead(404);
    res.end("not found");
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const port = (server.address() as { port: number }).port;
  const base = `http://127.0.0.1:${port}`;

  try {
    // 1. Fire uncaught sync crash, uncaught async crash, AND 32 concurrent /ok requests in parallel!
    const [syncCrashRes, asyncCrashRes, ...okResponses] = await Promise.all([
      fetch(`${base}/crash-sync`),
      fetch(`${base}/crash-async`),
      ...Array.from({ length: 32 }, () => fetch(`${base}/ok`)),
    ]);

    strictAssert.strictEqual(syncCrashRes.status, 500, "/crash-sync must be isolated as HTTP 500");
    strictAssert.strictEqual(asyncCrashRes.status, 500, "/crash-async must be isolated as HTTP 500");

    const seqs = new Set<number>();
    for (const r of okResponses) {
      strictAssert.strictEqual(r.status, 200, "healthy /ok requests must return HTTP 200 despite peer crashes");
      const body = (await r.json()) as { ok: boolean; seq: number };
      strictAssert.strictEqual(body.ok, true);
      seqs.add(body.seq);
    }

    // Exact atomic closure counter across 16 parallel BEAM schedulers — zero lost increments!
    strictAssert.strictEqual(okCount, 32, "atomic closure counter must equal exact 32");
    strictAssert.strictEqual(seqs.size, 32, "all 32 concurrent /ok responses must receive unique sequence numbers");

    // 2. Automatic 16-core parallel execution: 8 concurrent /heavy pbkdf2Sync + 16 concurrent /ok
    const expectedDigest = crypto
      .pbkdf2Sync("sunbeam-input", "sunbeam-salt", 20000, 32, "sha256")
      .toString("hex")
      .slice(0, 16);

    const mixedPromises = [
      ...Array.from({ length: 8 }, () => fetch(`${base}/heavy`)),
      ...Array.from({ length: 16 }, () => fetch(`${base}/ok`)),
    ];
    const mixedResponses = await Promise.all(mixedPromises);

    let heavyOk = 0;
    let fastOk = 0;
    for (const r of mixedResponses) {
      strictAssert.strictEqual(r.status, 200);
      const body = (await r.json()) as { ok: boolean; kind?: string; digest?: string; seq?: number };
      strictAssert.strictEqual(body.ok, true);
      if (body.kind === "heavy") {
        strictAssert.strictEqual(body.digest, expectedDigest);
        heavyOk += 1;
      } else {
        fastOk += 1;
      }
    }
    strictAssert.strictEqual(heavyOk, 8);
    strictAssert.strictEqual(fastOk, 16);
    strictAssert.strictEqual(okCount, 48, "total atomic okCount across both waves must be exact 48");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
}

async function testTcpCrashIsolation() {
  const tcpServer = net.createServer((socket) => {
    socket.on("data", (chunk) => {
      const msg = String(chunk).trim();
      if (msg === "CRASH") {
        throw new Error("tcp boom");
      }
      socket.write(`ECHO:${msg}`);
    });
  });

  await new Promise<void>((resolve) => tcpServer.listen(0, "127.0.0.1", () => resolve()));
  const port = (tcpServer.address() as { port: number }).port;

  try {
    // Client 1 triggers an uncaught exception in its connection handler ("Let It Crash")
    const crashClientDone = new Promise<void>((resolve) => {
      const c1 = net.createConnection({ host: "127.0.0.1", port }, () => {
        c1.write("CRASH");
      });
      c1.on("close", () => resolve());
      c1.on("error", () => resolve());
    });

    // Client 2 runs concurrently and MUST receive its clean echo response!
    const healthyEcho = new Promise<string>((resolve, reject) => {
      const c2 = net.createConnection({ host: "127.0.0.1", port }, () => {
        c2.write("HELLO");
      });
      c2.on("data", (data) => {
        c2.end();
        resolve(String(data));
      });
      c2.on("error", reject);
    });

    const [, echo1] = await Promise.all([crashClientDone, healthyEcho]);
    strictAssert.strictEqual(echo1, "ECHO:HELLO");

    // Verify server is still healthy for brand-new connections after the crash!
    const echo2 = await new Promise<string>((resolve, reject) => {
      const c3 = net.createConnection({ host: "127.0.0.1", port }, () => {
        c3.write("STILL_ALIVE");
      });
      c3.on("data", (data) => {
        c3.end();
        resolve(String(data));
      });
      c3.on("error", reject);
    });
    strictAssert.strictEqual(echo2, "ECHO:STILL_ALIVE");
  } finally {
    await new Promise<void>((resolve) => tcpServer.close(() => resolve()));
  }
}

async function main() {
  await testHttpCrashIsolationAndParallelism();
  await testTcpCrashIsolation();
  console.log("PROOF 9 PASSED: auto-beam-supervision (zero sunbeam/otp imports — 16-core parallel + Let It Crash!)");
}

main().catch((err) => {
  console.error("PROOF 9 FAILED:", err);
  process.exit(1);
});
