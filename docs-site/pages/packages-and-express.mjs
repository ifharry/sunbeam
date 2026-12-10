import { codeBlock, admonition, h2 } from "../lib/render.mjs";

export default {
  slug: "packages-and-express",
  title: "Packages and HTTP",
  group: "Getting Started",
  description:
    "Install npm packages with sb add and run an Express or node:http server with automatic BEAM parallelism and crash isolation.",
  body: `
<p>
  <code>sunbeam</code> resolves packages from <code>node_modules</code> using <code>oxc_resolver</code>,
  handling both ES modules and CommonJS, <code>package.json</code> <code>exports</code> maps, JSON imports,
  and circular <code>require()</code> calls. Every imported file in <code>node_modules</code> is compiled
  to <code>.beam</code> bytecode alongside your source files.
</p>

${h2("Installing npm packages")}
<p>
  Create a project and install <code>express</code>:
</p>

${codeBlock(
`sb init web_demo
cd web_demo
sb add express
sb add -D @types/express`,
  "bash"
)}

<p>
  Other package commands follow the same pattern: <code>sb install</code> (or <code>sb i</code>)
  installs dependencies listed in <code>package.json</code>, and <code>sb remove &lt;pkg&gt;</code>
  removes them.
</p>

${h2("Writing an Express server")}
<p>
  Replace <code>src/index.ts</code> with a small JSON API:
</p>

${codeBlock(
`import express from "express";

interface Todo {
  id: number;
  title: string;
}

const todos: Todo[] = [{ id: 1, title: "Read the getting started guide" }];

const app = express();
app.use(express.json());

app.get("/health", (_req, res) => {
  res.json({ status: "ok" });
});

app.get("/todos", (_req, res) => {
  res.json(todos);
});

app.post("/todos", (req, res) => {
  const title = String(req.body?.title ?? "").trim();
  if (!title) {
    res.status(400).json({ error: "title is required" });
    return;
  }
  const item = { id: todos.length + 1, title };
  todos.push(item);
  res.status(201).json(item);
});

// 4-argument error handler
app.use((err: Error, _req: any, res: any, _next: any) => {
  res.status(500).json({ error: err.message });
});

app.listen(3000, () => {
  console.log("Listening on http://127.0.0.1:3000");
});`,
  "ts"
)}

<p>Start the server:</p>

${codeBlock(
`sb src/index.ts`,
  "bash"
)}

<p>In another terminal, test the endpoints with <code>curl</code>:</p>

${codeBlock(
`curl -s http://127.0.0.1:3000/health
# {"status":"ok"}

curl -s -X POST http://127.0.0.1:3000/todos \\
  -H "content-type: application/json" \\
  -d '{"title":"Try BEAM processes"}'
# {"id":2,"title":"Try BEAM processes"}`,
  "bash"
)}

<p>
  While developing, you can run <code>sb dev src/index.ts</code> to watch your source files and
  restart the server automatically when you save.
</p>

${h2("Automatic parallelism and crash isolation")}
<p>
  You do not have to import anything from <code>"sunbeam"</code> or <code>"otp:*"</code> to benefit from
  the BEAM runtime. Standard <code>node:http</code>, <code>express()</code>, and <code>node:net</code>
  servers automatically get three properties when compiled with <code>sunbeam</code>:
</p>
<ul>
  <li><strong>Parallel per-connection processes across all CPU cores</strong> — each incoming connection runs in its own BEAM process, so CPU-heavy work in one route does not block health checks or other requests.</li>
  <li><strong>Automatic OTP supervision and crash isolation</strong> — servers run under OTP's <code>sunbeam_node_sup</code> supervisor. An uncaught synchronous or asynchronous throw inside an HTTP handler returns HTTP 500 for that request while the server and all other clients keep running. Likewise, a crashing TCP connection handler does not take down the TCP listener.</li>
  <li><strong>Atomic concurrent counters and arrays</strong> — shared closure counters (<code>++count</code>) and array mutations (<code>arr.push(...)</code>) stay consistent across parallel request handlers.</li>
</ul>

<p>
  Here is a plain <code>node:http</code> server with zero <code>sunbeam</code> imports that demonstrates
  all three behaviors:
</p>

${codeBlock(
`import http from "node:http";
import crypto from "node:crypto";

let requests = 0;

const server = http.createServer((req, res) => {
  if (req.url === "/crash") {
    throw new Error("boom");
  }
  if (req.url === "/heavy") {
    const hash = crypto.pbkdf2Sync("input", "salt", 20000, 32, "sha256").toString("hex");
    res.end(hash.slice(0, 16));
    return;
  }
  const seq = ++requests;
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ ok: true, seq }));
});

server.listen(3000, "127.0.0.1");`,
  "ts"
)}

<p>
  Hitting <code>/crash</code> returns <code>500 Internal Server Error</code> for that request alone,
  requests to <code>/heavy</code> run in parallel across CPU cores without stalling <code>/</code>, and
  <code>requests</code> increments atomically without lost updates.
</p>

${h2("Streaming Server-Sent Events (SSE)")}
<p>
  Both <code>node:http</code> (including Express) and <code>node:https</code> support incremental chunked
  streaming. Calling <code>res.flushHeaders()</code> and <code>res.write(...)</code> flushes each SSE
  frame immediately over the socket instead of buffering until <code>res.end()</code>, and
  <code>req.on("close", ...)</code> fires as soon as the client disconnects:
</p>

${codeBlock(
`import http from "node:http";

const server = http.createServer((req, res) => {
  if (req.url === "/events") {
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });
    res.flushHeaders();

    let id = 0;
    const timer = setInterval(() => {
      id += 1;
      res.write(\`event: tick\\nid: \${id}\\ndata: \${JSON.stringify({ id, at: Date.now() })}\\n\\n\`);
      if (id >= 4) {
        clearInterval(timer);
        res.end();
      }
    }, 50);

    req.on("close", () => clearInterval(timer));
    return;
  }

  res.writeHead(404);
  res.end();
});

server.listen(3000, "127.0.0.1");`,
  "ts"
)}

<p>
  On the client side, both <code>http.get</code> and global <code>fetch()</code> deliver chunks
  incrementally as they arrive:
</p>

${codeBlock(
`const response = await fetch("http://127.0.0.1:3000/events");
const reader = response.body!.getReader();
const decoder = new TextDecoder();

while (true) {
  const { value, done } = await reader.read();
  if (done) break;
  process.stdout.write(decoder.decode(value, { stream: true }));
}`,
  "ts"
)}

${h2("Mixing ESM and CommonJS")}
<p>
  Many npm packages still ship CommonJS. Inside a <code>sunbeam</code> project you can import CommonJS
  packages using standard <code>import</code> syntax or call <code>require()</code> directly. Standard
  CommonJS globals (<code>__filename</code>, <code>__dirname</code>, <code>require.resolve</code>, and
  <code>require.cache</code>) are supported, and compiled functions preserve their formal
  <code>fn.length</code> arity so Express recognizes 4-argument error middleware.
</p>

${admonition(
  "tip",
  "Tip",
  `<p>You can combine Express routes with the BEAM primitives from the next chapters — for example, storing cached responses in a <code>Cache</code> or forwarding writes to a supervised <code>defineServer</code> actor.</p>`
)}

<p>
  So far we have only used standard TypeScript and Node.js APIs. In the next chapter, we start working
  directly with BEAM processes.
</p>
`,
};
