import http from "node:http";
import strictAssert from "node:assert/strict";

/**
 * Proof 11: Real-time Streaming Server-Sent Events (SSE) on Sunbeam / OTP 29.
 *
 * Proves:
 * 1. Server sends HTTP headers immediately (`res.flushHeaders()`) and streams
 *    chunked SSE frames incrementally via `res.write(...)` with zero buffering.
 * 2. Both `http.get(...)` and `fetch()` (`res.body.getReader()`) receive Event #1
 *    strictly BEFORE the server even writes Event #4 (timing-verified!).
 * 3. Client early disconnect triggers `req.on("close")` on the server cleanly
 *    so streaming intervals/resources are torn down with zero leaks.
 */

interface SseEvent {
  event: string;
  id: string;
  data: { seq: number };
}

function parseSseBlock(block: string): SseEvent | null {
  let event = "message";
  let id = "";
  let dataStr = "";
  for (const line of block.split("\n")) {
    if (line.startsWith("event:")) event = line.slice(6).trim();
    else if (line.startsWith("id:")) id = line.slice(3).trim();
    else if (line.startsWith("data:")) dataStr += line.slice(5).trim();
  }
  if (!dataStr) return null;
  return { event, id, data: JSON.parse(dataStr) };
}

async function main() {
  const sentTimestamps: Record<string, number[]> = {};
  let abortCloseFired = false;

  const server = http.createServer((req, res) => {
    const url = req.url ?? "/";

    if (url.startsWith("/events")) {
      const streamKey = url.includes("client=fetch") ? "fetch" : "http";
      sentTimestamps[streamKey] = [];

      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        "Connection": "keep-alive",
      });
      res.flushHeaders();

      let seq = 0;
      const sendNext = () => {
        seq += 1;
        sentTimestamps[streamKey].push(Date.now());
        res.write(`event: tick\nid: ${seq}\ndata: ${JSON.stringify({ seq })}\n\n`);
        if (seq >= 4) {
          res.end();
        } else {
          setTimeout(sendNext, 45);
        }
      };
      sendNext();
      return;
    }

    if (url === "/stream-abort") {
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        "Connection": "keep-alive",
      });
      res.flushHeaders();
      res.write(`event: hello\nid: 1\ndata: ${JSON.stringify({ seq: 1 })}\n\n`);

      const timer = setInterval(() => {
        if (!res.writableEnded) {
          try {
            res.write(`event: ping\ndata: ${JSON.stringify({ seq: 0 })}\n\n`);
          } catch {
            clearInterval(timer);
          }
        }
      }, 40);

      const onClose = () => {
        clearInterval(timer);
        abortCloseFired = true;
      };
      req.on("close", onClose);
      res.on("close", onClose);
      return;
    }

    res.writeHead(404);
    res.end("not found");
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const port = (server.address() as { port: number }).port;
  const base = `http://127.0.0.1:${port}`;

  try {
    // 1. Streaming SSE via node:http `http.get`
    const httpResult = await new Promise<{ events: SseEvent[]; firstArrival: number }>((resolve, reject) => {
      http
        .get(`${base}/events?client=http`, (res) => {
          strictAssert.strictEqual(res.statusCode, 200);
          strictAssert.ok(String(res.headers["content-type"]).includes("text/event-stream"));

          let buf = "";
          let firstArrival = 0;
          const events: SseEvent[] = [];

          res.on("data", (chunk: Buffer | string) => {
            if (firstArrival === 0) {
              firstArrival = Date.now();
            }
            buf += String(chunk);
            const parts = buf.split("\n\n");
            buf = parts.pop() ?? "";
            for (const part of parts) {
              const ev = parseSseBlock(part);
              if (ev) events.push(ev);
            }
          });
          res.on("end", () => resolve({ events, firstArrival }));
          res.on("error", reject);
        })
        .on("error", reject);
    });

    strictAssert.strictEqual(httpResult.events.length, 4, "http.get must receive all 4 SSE events");
    strictAssert.deepStrictEqual(
      httpResult.events.map((e) => [e.event, e.id, e.data.seq]),
      [
        ["tick", "1", 1],
        ["tick", "2", 2],
        ["tick", "3", 3],
        ["tick", "4", 4],
      ],
    );
    const httpEvent4Sent = sentTimestamps["http"][3];
    strictAssert.ok(
      httpResult.firstArrival < httpEvent4Sent,
      `http.get Event #1 (${httpResult.firstArrival}) must arrive strictly BEFORE Event #4 is sent (${httpEvent4Sent})`,
    );

    // 2. Streaming SSE via global `fetch()` + `res.body.getReader()`
    const resp = await fetch(`${base}/events?client=fetch`);
    strictAssert.strictEqual(resp.status, 200);
    strictAssert.ok(resp.headers.get("content-type")?.includes("text/event-stream"));
    strictAssert.ok(resp.body, "fetch Response must expose streaming ReadableStream body");

    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let fetchBuf = "";
    let fetchFirstArrival = 0;
    const fetchEvents: SseEvent[] = [];

    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (fetchFirstArrival === 0) {
        fetchFirstArrival = Date.now();
      }
      fetchBuf += decoder.decode(value, { stream: true });
      const parts = fetchBuf.split("\n\n");
      fetchBuf = parts.pop() ?? "";
      for (const part of parts) {
        const ev = parseSseBlock(part);
        if (ev) fetchEvents.push(ev);
      }
    }

    strictAssert.strictEqual(fetchEvents.length, 4, "fetch() reader must receive all 4 SSE events");
    strictAssert.deepStrictEqual(
      fetchEvents.map((e) => e.data.seq),
      [1, 2, 3, 4],
    );
    const fetchEvent4Sent = sentTimestamps["fetch"][3];
    strictAssert.ok(
      fetchFirstArrival < fetchEvent4Sent,
      `fetch() Event #1 (${fetchFirstArrival}) must arrive strictly BEFORE Event #4 is sent (${fetchEvent4Sent})`,
    );

    // 3. Client early disconnect triggers server-side `req.on("close")`
    await new Promise<void>((resolve, reject) => {
      const clientReq = http.get(`${base}/stream-abort`, (res) => {
        res.once("data", () => {
          // Abort immediately after receiving first SSE frame
          res.destroy();
          clientReq.destroy();
          resolve();
        });
      });
      clientReq.on("error", () => resolve());
      setTimeout(() => reject(new Error("Timed out waiting for first abort-test SSE chunk")), 2000);
    });

    for (let i = 0; i < 40; i++) {
      if (abortCloseFired) break;
      await new Promise((r) => setTimeout(r, 20));
    }
    strictAssert.strictEqual(abortCloseFired, true, "Server req/res 'close' event must fire on client SSE disconnect");

    console.log("PROOF 11 PASSED: sse-streaming-demo (incremental http.get + fetch ReadableStream + disconnect cleanup)");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
}

main().catch((err) => {
  console.error("PROOF 11 FAILED:", err);
  process.exit(1);
});
