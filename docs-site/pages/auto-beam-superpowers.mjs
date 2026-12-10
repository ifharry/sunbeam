import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "auto-beam-superpowers",
  title: "Automatic BEAM Behavior",
  group: "Getting Started",
  description:
    "How standard node:http, express, and node:net code runs with multi-core parallelism, OTP supervision, crash isolation, and atomic counters without importing sunbeam.",
  body: `
<p>
  You do not have to rewrite an existing Node.js application to benefit from the BEAM VM. Even when a
  file imports only standard <code>node:*</code> modules or <code>express</code>, <code>sunbeam</code>
  applies Erlang's concurrency and fault-isolation model automatically.
</p>

${h2("1. Multi-core HTTP and TCP connections")}
<p>
  In Node.js and Bun, incoming HTTP and TCP handlers execute on one JavaScript event loop thread. If a
  route runs synchronous CPU work — such as password hashing, JSON serialization, or compression — every
  other request on that server waits behind it.
</p>
<p>
  In <code>sunbeam</code>, <code>http.createServer</code>, <code>https.createServer</code>,
  <code>express()</code>, and <code>net.createServer</code> use a Ranch-style pool of acceptor processes
  supervised by <code>sunbeam_node_sup</code>. Each accepted connection runs in its own BEAM process
  scheduled preemptively across all available CPU cores.
</p>

${codeBlock(
`import http from "node:http";
import crypto from "node:crypto";

const server = http.createServer((req, res) => {
  if (req.url === "/heavy") {
    const dk = crypto.pbkdf2Sync("input", "salt", 50000, 32, "sha256").toString("hex");
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ digest: dk.slice(0, 16) }));
    return;
  }

  res.writeHead(200, { "content-type": "text/plain" });
  res.end("pong");
});

server.listen(3000, "127.0.0.1");`,
  "ts"
)}

<p>
  In our <code>17-http-no-blocking</code> benchmark (64 concurrent <code>/ping</code> requests running
  alongside 16 synchronous <code>pbkdf2Sync(50000)</code> requests), <code>/ping</code> tail latency
  stays low because the heavy requests execute on separate BEAM schedulers:
</p>

${table(
  ["Runtime", "/ping p95", "/ping max"],
  [
    ["<code>sunbeam</code>", "14.83 ms", "16.05 ms"],
    ["Bun 1.4.4", "84.77 ms", "84.81 ms"],
    ["Node.js v24.22.3", "105.32 ms", "105.59 ms"],
  ],
  [1, 2]
)}

${h2("2. Per-request crash isolation and supervision")}
<p>
  Every HTTP and TCP listener started through <code>node:http</code>, <code>node:https</code>,
  <code>express</code>, or <code>node:net</code> runs under the OTP supervisor
  <code>sunbeam_node_sup</code>. Because each connection runs inside its own BEAM process, an uncaught
  exception stays contained to that single request or socket:
</p>
<ul>
  <li>An uncaught synchronous <code>throw</code> inside an HTTP handler closes that request with <code>500 Internal Server Error</code> while the listener and all other clients keep serving <code>200 OK</code>.</li>
  <li>An unhandled rejection inside an <code>async</code> HTTP handler is isolated in the same way and returns <code>500</code> without terminating the VM.</li>
  <li>An uncaught error inside a <code>net.Socket</code> <code>"data"</code> callback tears down only that client socket; the TCP listener and other connected sockets stay alive.</li>
</ul>

${codeBlock(
`import http from "node:http";

const server = http.createServer((req, res) => {
  if (req.url === "/crash-sync") {
    throw new Error("sync failure");
  }

  if (req.url === "/crash-async") {
    return (async () => {
      await Promise.resolve();
      throw new Error("async failure");
    })();
  }

  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ ok: true }));
});

server.listen(3000, "127.0.0.1");`,
  "ts"
)}

<p>Try sending all three requests in a row:</p>

${codeBlock(
`curl -s -o /dev/null -w "%{http_code}\\n" http://127.0.0.1:3000/crash-sync
# 500

curl -s -o /dev/null -w "%{http_code}\\n" http://127.0.0.1:3000/crash-async
# 500

curl -s http://127.0.0.1:3000/
# {"ok":true}`,
  "bash"
)}

${h2("3. Atomic concurrent counters and arrays")}
<p>
  Because request handlers run in parallel across CPU cores, naive read-modify-write updates on a shared
  JavaScript counter would normally lose increments under contention. In <code>sunbeam</code>, captured
  numeric counters (<code>count++</code>, <code>++count</code>, <code>count--</code>) compile to atomic
  ETS counter operations (<code>cell_post_incr</code> / <code>cell_pre_incr</code>), and
  <code>Array.prototype.push</code> uses atomic ETS length allocation:
</p>

${codeBlock(
`import http from "node:http";

let served = 0;
const log: number[] = [];

const server = http.createServer((_req, res) => {
  const seq = ++served;
  log.push(seq);
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ seq, totalLogged: log.length }));
});

server.listen(3000, "127.0.0.1");`,
  "ts"
)}

<p>
  If 32 clients hit this endpoint simultaneously across 16 cores, every client receives a unique
  <code>seq</code> from <code>1</code> through <code>32</code> and <code>served</code> equals exactly
  <code>32</code>.
</p>

${h2("4. Lightweight worker_threads")}
<p>
  The standard <code>node:worker_threads</code> module maps each <code>new Worker(...)</code> onto a
  BEAM process instead of an OS thread with a separate V8 isolate. Spawning 512 or 1,024 workers takes
  tens of milliseconds instead of seconds while keeping the exact Node.js <code>Worker</code> and
  <code>MessageChannel</code> API.
</p>

${h2("When to reach for the sunbeam standard library")}
<p>
  Automatic BEAM behavior covers standard HTTP, TCP, and worker code with zero changes. Reach for
  explicit <code>"sunbeam"</code> imports when you need:
</p>
<ul>
  <li><strong>Multi-step serialized state</strong> — use <code>defineServer</code> or <code>GenServer</code> when updates touch multiple fields that must change atomically together.</li>
  <li><strong>Custom restart policies</strong> — use <code>Supervisor</code>, <code>DynamicSupervisor</code>, or <code>Application.start</code> to supervise your own background workers and state processes.</li>
  <li><strong>Shared caches and multi-node communication</strong> — use <code>ETS</code>, <code>Cache</code>, <code>PubSub</code>, and <code>Cluster</code>.</li>
  <li><strong>Live state migration</strong> — implement <code>codeChange</code> and run <code>sb reload</code>.</li>
</ul>

${admonition(
  "note",
  "More detail",
  `<p>To inspect how the multi-acceptor supervisor, atomic cells, and lock-free ETS arrays are implemented, see <a href="internals-concurrency-supervision.html">Event Loop, Async, and Supervision</a> and <a href="internals-runtime-heap.html">Value Representation and ETS Heap</a>.</p>`
)}
`,
};
