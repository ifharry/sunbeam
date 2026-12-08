import { codeBlock, callout, h2, REPO_URL } from "../lib/render.mjs";

export default {
  slug: "index",
  title: "tsbeam — TypeScript on the BEAM",
  group: "Overview",
  isLanding: true,
  description:
    "Compile TypeScript, JavaScript, and npm packages directly to Erlang/OTP 29 .beam bytecode with Node.js compatibility and first-class OTP concurrency.",
  body: `
<section class="hero">
  <div class="hero-pill">Rust + OXC → Genuine Erlang/OTP 29 .beam Bytecode</div>
  <h1>TypeScript &amp; Node.js on the <span class="hero-gradient">BEAM Virtual Machine</span></h1>
  <p class="page-lead">
    <strong>tsbeam</strong> compiles TypeScript, JavaScript, and <code>npm</code> packages directly to native
    Erlang/OTP 29 <code>.beam</code> bytecode — giving you familiar TypeScript ergonomics, full Node.js v24
    compatibility, and first-class OTP supervision trees, distributed clustering, and zero-downtime hot code reloading.
  </p>
  <div class="hero-actions">
    <a class="btn btn-primary" href="introduction.html">Get Started →</a>
    <a class="btn btn-secondary" href="gen-server.html">Explore OTP GenServer</a>
    <a class="btn btn-secondary" href="${REPO_URL}" target="_blank" rel="noopener noreferrer">View on GitHub ↗</a>
  </div>
</section>

<div class="feature-grid">
  <div class="feature-card">
    <h3>Pure-Rust .beam Compiler</h3>
    <p>Parses full TypeScript, TSX, ESM, and CommonJS with <code>oxc</code> and emits OTP 29 <code>.beam</code> bytecode directly from Rust — no <code>erlc</code> needed for TS/JS.</p>
  </div>
  <div class="feature-card">
    <h3>First-Class OTP Stdlib</h3>
    <p>Import <code>GenServer</code>, <code>Supervisor</code>, <code>DynamicSupervisor</code>, <code>Agent</code>, <code>Task</code>, <code>ETS</code>, <code>Registry</code>, and <code>Cluster</code> straight from <code>"tsbeam"</code> with zero Erlang boilerplate.</p>
  </div>
  <div class="feature-card">
    <h3>Node.js v24 + Express</h3>
    <p><strong>122/122</strong> unmodified official <code>nodejs/node</code> v24.22.3 upstream tests passing, plus real <code>npm install express</code> REST APIs compiled to 147 <code>.beam</code> modules.</p>
  </div>
  <div class="feature-card">
    <h3>Zero-Downtime Hot Reload</h3>
    <p>Package self-contained releases with <code>tsbeam bundle</code> and live-upgrade running stateful <code>GenServer</code> processes over Distributed Erlang with <code>tsbeam reload</code>.</p>
  </div>
  <div class="feature-card">
    <h3>Native C/AVX2 NIF Speed</h3>
    <p>Up to <strong>30.2x faster than Bun</strong> on concurrent <code>worker_threads</code>, <strong>1.22x faster</strong> on parallel <code>zlib</code>, and <strong>1.10x faster</strong> on live <code>node:http</code>.</p>
  </div>
  <div class="feature-card">
    <h3>Seamless Erlang FFI</h3>
    <p>Call all <strong>1,321+</strong> installed OTP 29 modules via <code>"otp:&lt;module&gt;"</code> or import custom <code>.erl</code> source files directly from TypeScript.</p>
  </div>
</div>

${h2("30-Second Quickstart")}
<p>Scaffold a new project, run TypeScript directly on the BEAM, and supervise fault-tolerant stateful services in seconds:</p>

${codeBlock(
`# Scaffold package.json, tsconfig.json, tsbeam.d.ts, and src/index.ts
tsbeam init my-app && cd my-app

# Run TypeScript directly — zero build step required
tsbeam src/index.ts

# Add npm packages & run tests
tsbeam add express
tsbeam test`,
  "bash",
  "Terminal"
)}

${h2("First-Class OTP in Idiomatic TypeScript")}
<p>Write genuine Erlang/OTP <code>gen_server</code> processes, supervision trees, and multi-node clusters using standard TypeScript classes and objects — zero <code>atom()</code> or <code>tuple()</code> wrappers required:</p>

${codeBlock(
`import { GenServer, Supervisor, Cluster } from "tsbeam";

type Call = { type: "inc"; by: number } | { type: "get" };

class Counter implements GenServer<number, Call> {
  init(start: number) {
    return { ok: start };
  }

  handleCall(msg: Call, _from: unknown, count: number) {
    if (msg.type === "inc") {
      return { reply: count + msg.by, state: count + msg.by };
    }
    return { reply: count, state: count };
  }
}

Supervisor.startLink({
  strategy: "one_for_one",
  children: [
    GenServer.childSpec(Counter, 0, { name: "counter" }),
    Cluster.childSpec({ topologies: { local: Cluster.Strategy.LocalEpmd() } }),
  ],
});

console.log(GenServer.call("counter", { type: "inc", by: 5 })); // 5`,
  "ts",
  "src/index.ts"
)}

${callout(
  "tip",
  "New to the BEAM or OTP?",
  `<p>Start with <a href="introduction.html">Chapter 1: Introduction</a> and read sequentially. Every concept — from lightweight BEAM processes to supervisors, distributed clusters, and live hot code upgrades — is explained from first principles with runnable TypeScript examples.</p>`
)}
`,
};
