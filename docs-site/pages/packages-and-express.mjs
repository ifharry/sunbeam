import { codeBlock, callout, h2, h3 } from "../lib/render.mjs";

export default {
  slug: "packages-and-express",
  title: "npm Packages & Express API",
  group: "Getting Started",
  description:
    "Install npm packages with tsbeam add, mix ESM and CommonJS seamlessly, and run a complete Express REST API compiled to genuine .beam bytecode.",
  lead:
    "<code>tsbeam</code> resolves <code>node_modules</code> packages natively using <code>oxc_resolver</code> — supporting ESM, CommonJS, conditional <code>exports</code>, scoped packages, circular <code>require()</code>, and JSON modules — compiling the entire dependency tree into <code>.beam</code> bytecode.",
  body: `
${h2("Managing npm Packages")}
<p>
  <code>tsbeam</code> includes Bun-style package management commands that wrap <code>npm</code> cleanly so you
  never have to leave your workflow:
</p>

${codeBlock(
`# Create a new project
tsbeam init express-demo && cd express-demo

# Install production dependencies
tsbeam add express

# Install devDependencies
tsbeam add -D @types/express

# Install all dependencies from package.json
tsbeam install   # shorthand: tsbeam i

# Remove a package
tsbeam remove lodash`,
  "bash"
)}

${h2("ESM & CommonJS Interoperability")}
<p>
  Real-world <code>npm</code> packages heavily mix ES Modules and CommonJS. <code>tsbeam</code> supports
  both seamlessly in the same project:
</p>
<ul>
  <li><code>package.json</code> resolution for <code>main</code>, <code>module</code>, <code>exports</code>, <code>imports</code>, and <code>"type": "module"</code>.</li>
  <li><code>tsconfig.json</code> JSONC comments, <code>extends</code>, <code>baseUrl</code>, and <code>paths</code> aliases.</li>
  <li>Full CommonJS runtime semantics: <code>require()</code>, <code>require.resolve()</code>, <code>require.cache</code>, <code>__filename</code>, <code>__dirname</code>, circular <code>require()</code>, and optional <code>try { require("optional-dep") } catch {}</code> throwing <code>MODULE_NOT_FOUND</code>.</li>
  <li>Large <code>.json</code> imports (such as Express's <code>mime-db/db.json</code>) compiled directly as literal binaries in the <code>.beam</code> <code>LitT</code> chunk.</li>
  <li>Exact ECMAScript <code>fn.length</code> formal arity on compiled closures — crucial for Express's 4-argument error middleware detection <code>(err, req, res, next)</code>!</li>
</ul>

${h2("Building a Full Express REST API on BEAM")}
<p>
  Let's build a real Express application using <code>express@4.21.2</code> (which compiles cleanly into
  <strong>147 verified <code>.beam</code> modules</strong>) with JSON body parsing, custom middleware,
  route parameters, and 4-argument error handling.
</p>

${codeBlock(
`import express from "express";
import type { Request, Response, NextFunction } from "express";

interface Item {
  id: number;
  name: string;
  done: boolean;
}

const items: Item[] = [
  { id: 1, name: "Compile TypeScript to BEAM", done: true },
  { id: 2, name: "Deploy supervised OTP cluster", done: false },
];

const app = express();
app.use(express.json());

// Request-ID middleware
let reqCounter = 0;
app.use((req: Request, res: Response, next: NextFunction) => {
  const id = \`req-\${++reqCounter}\`;
  res.setHeader("x-request-id", id);
  next();
});

app.get("/health", (_req, res) => {
  res.json({ status: "ok", runtime: "tsbeam-otp29" });
});

app.get("/api/items", (_req, res) => {
  res.json({ items });
});

app.post("/api/items", (req, res) => {
  const name = String(req.body?.name ?? "").trim();
  if (!name) {
    res.status(400).json({ error: "name is required" });
    return;
  }
  const item: Item = { id: items.length + 1, name, done: false };
  items.push(item);
  res.status(201).json(item);
});

// 4-argument Express error middleware (relies on fn.length === 4)
app.use((err: Error, _req: Request, res: Response, _next: NextFunction) => {
  res.status(500).json({ error: "internal_error", message: err.message });
});

const port = Number(process.env.PORT ?? 3000);
app.listen(port, () => {
  console.log(\`Express API listening on http://127.0.0.1:\${port} (OTP 29 BEAM)\`);
});`,
  "ts",
  "src/server.ts"
)}

<p>Run the server directly with <code>tsbeam</code> (or watch for changes with <code>tsbeam dev</code>):</p>

${codeBlock(
`tsbeam src/server.ts

# In another terminal:
curl http://127.0.0.1:3000/health
curl -X POST http://127.0.0.1:3000/api/items \\
  -H "content-type: application/json" \\
  -d '{"name":"Try zero-downtime hot reload"}'`,
  "bash"
)}

${h3("Combining Express with OTP GenServers & ETS")}
<p>
  Because your Express routes run directly on the BEAM, you can combine Express HTTP routing with OTP
  primitives in the exact same file! For example, back your endpoints with a supervised <code>GenServer</code>
  or a lock-free <code>ETS</code> cache instead of mutable global arrays:
</p>

${codeBlock(
`import express from "express";
import { ETS, GenServer } from "tsbeam";

const rateLimits = ETS.new<string, number>({
  name: "http_rate_limits",
  readConcurrency: true,
  writeConcurrency: "auto",
});

const app = express();
app.use((req, res, next) => {
  const ip = req.ip ?? "local";
  const hits = rateLimits.updateCounter(ip, 1, 0);
  res.setHeader("x-rate-hits", String(hits));
  next();
});

app.post("/api/counter/inc", (_req, res) => {
  const value = GenServer.call("counter", { type: "inc", by: 1 });
  res.json({ value });
});`,
  "ts",
  "src/express_otp.ts"
)}

${callout(
  "tip",
  "Multi-Core HTTP Performance",
  `<p><code>tsbeam</code>'s <code>node:http</code> implementation handles Keep-Alive connections in parallel across all BEAM schedulers — outperforming both Bun 1.4.4 (<strong>1.10x faster</strong>) and Node.js v24.22.3 (<strong>1.90x faster</strong>) on our 640-request live concurrent HTTP benchmark. See <a href="nodejs-compatibility.html">Node.js Compatibility &amp; Benchmarks</a> for full numbers.</p>`
)}
`,
};
