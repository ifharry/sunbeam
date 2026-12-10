import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-migrate-from-node-bun",
  title: "Migrate from Node.js or Bun",
  group: "How-To Guides",
  description:
    "Practical checklist for moving an existing Node.js or Bun TypeScript project to sunbeam: CLI mapping, tsconfig, module resolution, automatic BEAM gains, trade-offs, and incremental OTP adoption.",
  body: `
<p>
  You do not need to rewrite a Node.js or Bun application into OTP actors on day one.
  <code>sunbeam</code> compiles standard TypeScript and JavaScript (including <code>node_modules</code>)
  to BEAM bytecode and implements 61 <code>node:*</code> standard library modules. Most services can
  run with minimal changes first, and then adopt <code>defineServer</code>, <code>Supervisor</code>,
  <code>Cache</code>, and <code>PubSub</code> where they help most.
</p>

${h2("1. CLI command mapping")}
<p>
  <code>sb</code> (and its identical alias <code>sunbeam</code>) covers project execution, package
  management, testing, and release bundling:
</p>

${table(
  ["Task", "Node.js / npm", "Bun", "sunbeam (sb)"],
  [
    ["Run a file", "<code>node src/index.ts</code>", "<code>bun src/index.ts</code>", "<code>sb src/index.ts</code>"],
    ["Watch &amp; restart", "<code>node --watch src/index.ts</code>", "<code>bun --watch src/index.ts</code>", "<code>sb dev src/index.ts</code>"],
    ["Run package script", "<code>npm run start</code>", "<code>bun run start</code>", "<code>sb run start</code>"],
    ["Install dependencies", "<code>npm install</code>", "<code>bun install</code>", "<code>sb install</code> (or <code>sb i</code>)"],
    ["Add a package", "<code>npm install express</code>", "<code>bun add express</code>", "<code>sb add express</code>"],
    ["Add dev dependency", "<code>npm install -D pkg</code>", "<code>bun add -d pkg</code>", "<code>sb add -D pkg</code>"],
    ["Remove a package", "<code>npm uninstall pkg</code>", "<code>bun remove pkg</code>", "<code>sb remove pkg</code>"],
    ["Run tests", "<code>node --test</code>", "<code>bun test</code>", "<code>sb test</code>"],
    ["Type / syntax check", "<code>tsc --noEmit</code>", "<code>tsc --noEmit</code>", "<code>sb check src/index.ts</code>"],
    ["Build release", "<code>npm run build</code>", "<code>bun build</code>", "<code>sb bundle src/index.ts -o dist</code>"],
  ]
)}

${h2("2. Update package.json and tsconfig.json")}
<p>
  Run <code>sb init</code> inside an existing repository (without <code>--force</code>) to drop
  <code>sunbeam.d.ts</code> into the root without overwriting your existing
  <code>package.json</code> or <code>tsconfig.json</code>:
</p>

${codeBlock(
`sb init`,
  "bash"
)}

<p>
  Then include <code>sunbeam.d.ts</code> in <code>tsconfig.json</code> so your editor gets full
  types for <code>"sunbeam"</code>, and point your scripts at <code>sb</code>:
</p>

${codeBlock(
`{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "bundler",
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true,
    "esModuleInterop": true
  },
  "include": ["src/**/*", "sunbeam.d.ts"]
}`,
  "json"
)}

<p>
  Update the <code>"scripts"</code> section of <code>package.json</code>:
</p>

${codeBlock(
`{
  "scripts": {
    "start": "sb src/index.ts",
    "dev": "sb dev src/index.ts",
    "test": "sb test",
    "check": "sb check src/index.ts",
    "bundle": "sb bundle src/index.ts -o dist"
  }
}`,
  "json"
)}

${h2("3. Check ESM, CommonJS, and node_modules")}
<p>
  <code>sunbeam</code> resolves dependencies via <code>oxc_resolver</code>, supporting ESM,
  CommonJS, <code>package.json</code> <code>exports</code> maps, <code>imports</code> subpath
  maps, JSON imports, and circular <code>require()</code> graphs. Run <code>sb check</code> first
  to catch unresolved specifiers or unsupported packages quickly:
</p>

${codeBlock(
`sb check src/index.ts`,
  "bash"
)}

<p>Common migration snags to look out for:</p>
<ul>
  <li><strong>Bun-specific globals (<code>Bun.serve</code>, <code>Bun.file</code>, <code>bun:sqlite</code>)</strong> — replace these with standard Node.js equivalents (<code>node:http</code>, <code>node:fs/promises</code>, <code>node:sqlite</code>), which work on both Node.js and <code>sunbeam</code>.</li>
  <li><strong>Native N-API / node-gyp C++ addons (<code>.node</code> binaries)</strong> — V8 native addons cannot load inside the BEAM VM. Replace them with built-in modules (<code>node:crypto</code>, <code>node:zlib</code>, <code>node:sqlite</code> are already backed by native OTP 29 NIFs), pure JS packages, or a BEAM NIF (see <a href="howto-native-nifs.html">Write and Load Native C/Rust NIFs</a>).</li>
  <li><strong>Process-global mutable singletons</strong> — avoid assuming only one HTTP request runs at a time. On the BEAM, request handlers execute in parallel across cores.</li>
</ul>

${h2("4. What changes automatically on the BEAM")}
<p>
  Even before importing a single symbol from <code>"sunbeam"</code>, moving an HTTP or TCP service
  to <code>sb</code> changes its runtime behavior in three concrete ways:
</p>
<ol>
  <li><strong>Parallel per-connection processes</strong> — every incoming <code>node:http</code>, Express, or <code>node:net</code> connection runs in its own preemptively scheduled BEAM process across all CPU cores. Synchronous CPU work (such as <code>crypto.pbkdf2Sync</code> or <code>zlib.gzipSync</code>) in one request no longer blocks <code>/health</code> or other clients.</li>
  <li><strong>Automatic crash isolation</strong> — servers run under OTP's <code>sunbeam_node_sup</code> supervisor. An uncaught throw in one request returns HTTP 500 for that request while the listener and all other active requests continue unaffected.</li>
  <li><strong>Atomic counters and arrays</strong> — closure counters (<code>++count</code>) and array mutations (<code>items.push(x)</code>) stay consistent across concurrent request processes.</li>
</ol>

${h2("5. Node.js API parity and performance trade-offs")}
<p>
  <code>sunbeam</code> implements the Node.js v24.22.3 standard library across 61 built-in
  specifiers (including <code>fs</code>, <code>http</code>, <code>https</code>, <code>net</code>,
  <code>crypto</code>, <code>zlib</code>, <code>sqlite</code>, <code>worker_threads</code>,
  <code>child_process</code>, <code>stream</code>, <code>events</code>, <code>test</code>, and
  <code>assert</code>) plus Web globals (<code>fetch</code>, <code>URL</code>, <code>Buffer</code>,
  <code>AbortController</code>, <code>structuredClone</code>).
</p>

${table(
  ["Workload", "Expected behavior on sunbeam"],
  [
    ["Concurrent HTTP / TCP / WebSockets", "Strong advantage: per-connection BEAM processes avoid event-loop stalls and keep tail latency flat under CPU load."],
    ["<code>worker_threads</code> fan-out", "Strong advantage: each worker maps to a lightweight BEAM process rather than an OS thread + V8 isolate."],
    ["Mixed I/O + crypto / compression pipelines", "Strong advantage: OpenSSL crypto and zlib run on OTP dirty-CPU schedulers in parallel."],
    ["Tight single-threaded JS loops (parsers, 100k+ tiny object ops)", "Slower than V8 / JavaScriptCore because mutable JS objects are stored in concurrent ETS tables. Offload hot loops to Erlang modules or C/Rust NIFs when needed."],
  ]
)}

<p>
  For detailed measurements across 18 benchmarks, see
  <a href="nodejs-compatibility.html">Node.js Compatibility</a>.
</p>

${h2("6. Incrementally adopt BEAM primitives")}
<p>
  Once your existing tests pass under <code>sb test</code> and your server runs under
  <code>sb</code>, you can replace brittle Node.js patterns one piece at a time:
</p>

${h3("Replace ad-hoc in-memory Maps with Cache")}
<p>
  Instead of managing manual <code>setTimeout</code> eviction timers around a <code>Map</code>:
</p>

${codeBlock(
`// Before (Node.js): manual Map + TTL cleanup
const cache = new Map<string, { val: User; exp: number }>();

// After (sunbeam): supervised TTL cache with built-in hit/miss stats
import { Application, Cache } from "sunbeam";

Application.start({
  children: [Cache.childSpec({ name: "users", ttlMs: 60_000 })],
});

const user = Cache.fetch("users", id, () => loadUserFromDb(id));`,
  "ts"
)}

${h3("Replace background intervals and queues with defineServer + Supervisor")}
<p>
  Wrap stateful background workers in a <code>defineServer</code> under <code>Application.start</code>
  so crashes trigger clean restarts instead of silent zombie timers:
</p>

${codeBlock(
`import { Application, defineServer } from "sunbeam";

const RateLimiter = defineServer({
  init: (limit: number) => ({ limit, counts: {} as Record<string, number> }),
  calls: {
    allow: (state, ip: string) => {
      const n = (state.counts[ip] ?? 0) + 1;
      const next = { ...state, counts: { ...state.counts, [ip]: n } };
      return [n <= state.limit, next];
    },
  },
  casts: {
    reset: (state) => ({ ...state, counts: {} }),
  },
});

Application.start({
  strategy: "one_for_one",
  children: [RateLimiter.childSpec(100, { name: "rate_limiter" })],
});`,
  "ts"
)}

${h3("Replace Redis pub/sub with PubSub + Cluster")}
<p>
  When scaling horizontally, replace Redis pub/sub client boilerplate with
  <code>Cluster.Strategy.Dns</code> and <code>PubSub.subscribe</code> /
  <code>PubSub.broadcast</code>. See <a href="howto-websocket-chat.html">Multi-Node WebSocket Chat</a>
  for a complete walkthrough.
</p>

${admonition(
  "note",
  "Incremental migration strategy",
  `<p>Start by getting <code>sb test</code> green with zero <code>"sunbeam"</code> imports. Deploy a bundled single node with <code>sb bundle</code>, measure latency and memory, and only introduce <code>defineServer</code>, <code>Cache</code>, <code>PubSub</code>, or clustering where they remove operational complexity.</p>`
)}
`,
};
