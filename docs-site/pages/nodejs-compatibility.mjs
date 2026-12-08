import { codeBlock, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "nodejs-compatibility",
  title: "Node.js Compatibility",
  group: "Interop and Reference",
  description:
    "Supported Node.js standard library modules, upstream test coverage, and benchmark measurements against Bun and Node.js.",
  body: `
<p>
  <code>tsbeam</code> implements the Node.js v24.22.3 standard library on top of Erlang/OTP 29 and
  native C NIFs. This page summarizes supported modules, test coverage, and benchmark results.
</p>

${h2("Supported node:* modules")}
<p>
  The runtime covers 61 built-in specifiers (both <code>node:*</code> and bare names) along with standard
  globals (<code>fetch</code>, <code>URL</code>, <code>TextEncoder</code>, <code>Buffer</code>,
  <code>AbortController</code>, <code>structuredClone</code>, timers, and streams):
</p>
<ul>
  <li><strong>Files and I/O</strong>: <code>fs</code>, <code>fs/promises</code>, <code>path</code>, <code>os</code>, <code>process</code>, <code>buffer</code>, <code>string_decoder</code>, <code>stream</code>, <code>events</code>, <code>zlib</code></li>
  <li><strong>Networking</strong>: <code>http</code>, <code>https</code>, <code>net</code>, <code>dgram</code>, <code>dns</code>, <code>tls</code>, <code>url</code>, <code>querystring</code></li>
  <li><strong>Concurrency and system</strong>: <code>worker_threads</code> (mapped to BEAM processes), <code>child_process</code>, <code>timers</code>, <code>timers/promises</code>, <code>async_hooks</code>, <code>perf_hooks</code></li>
  <li><strong>Crypto, data, and testing</strong>: <code>crypto</code>, <code>sqlite</code>, <code>assert</code>, <code>assert/strict</code>, <code>util</code>, <code>vm</code>, <code>module</code>, <code>v8</code>, <code>diagnostics_channel</code>, <code>test</code></li>
</ul>

${h2("Test coverage")}
${table(
  ["Suite", "Status", "Details"],
  [
    ["Official <code>nodejs/node</code> v24.22.3 upstream tests", "122 / 122 pass", "Unmodified tests from <code>nodejs/node</code> running on both <code>node</code> and <code>tsbeam</code>."],
    ["Differential compatibility suite", "20 / 20 pass", "Output compared byte-for-byte against Node.js v24.22.3."],
    ["Express 4.21.2 end-to-end test", "Pass", "147 compiled <code>.beam</code> modules covering routing, middleware, static files, and error handlers."],
    ["OTP 29 <code>beam_validator</code>", "Pass", "Emitted <code>.beam</code> files validated with <code>erlc</code> absent from <code>PATH</code>."],
  ]
)}

${h2("Benchmarks")}
<p>
  The 15 scripts in <code>benchmarks/01-*.mjs</code> through <code>15-*.mjs</code> use standard
  <code>node:*</code> APIs with no <code>otp:*</code> or <code>tsbeam</code> imports. Each benchmark
  verifies identical output checksums across Bun 1.4.4, Node.js v24.22.3, and <code>tsbeam</code>
  (Erlang/OTP 29 JIT, 16 cores, <code>+P 1048576 +SDio 32</code>, NIF enabled).
</p>
<p>
  Median of 3 runs (<code>BENCH_RUNS=3 bash benchmarks/run_bench.sh</code>):
</p>

${table(
  ["Benchmark", "Bun 1.4.4 (ms)", "Node 24.22 (ms)", "tsbeam (ms)", "vs Bun", "vs Node"],
  [
    ["<code>01-worker-spawn</code> (64 workers)", "119.89", "204.77", "4.66", "25.73x faster", "43.9x faster"],
    ["<code>14-worker-fanout-512</code> (512 workers)", "1012.81", "1355.81", "33.57", "30.17x faster", "40.4x faster"],
    ["<code>15-worker-fanout-1024</code> (1024 workers)", "1986.81", "3080.70", "73.33", "27.09x faster", "42.0x faster"],
    ["<code>04-zlib-parallel</code> (64x64KB + 32 sync)", "19.51", "22.34", "15.98", "1.22x faster", "1.40x faster"],
    ["<code>06-http-concurrent</code> (640 JSON req)", "54.43", "93.55", "49.36", "1.10x faster", "1.90x faster"],
    ["<code>07-net-tcp-concurrent</code> (32x64KB echo)", "13.83", "13.81", "23.90", "0.58x", "0.58x"],
    ["<code>13-sqlite</code> (4,400 SQL ops)", "13.87", "15.06", "26.77", "0.52x", "0.56x"],
    ["<code>02-worker-messaging</code> (50k msgs)", "44.01", "88.49", "95.37", "0.46x", "0.93x"],
    ["<code>10-path-url-qs</code> (20k ops)", "9.19", "13.62", "68.79", "0.13x", "0.20x"],
    ["<code>12-json-util</code> (30k ops)", "13.45", "15.99", "133.12", "0.10x", "0.12x"],
    ["<code>09-buffer-ops</code> (50k ops)", "5.66", "9.59", "60.71", "0.09x", "0.16x"],
    ["<code>03-crypto-parallel</code> (64 PBKDF2 + 6k)", "12.68", "43.54", "146.75", "0.09x", "0.30x"],
    ["<code>05-fs-concurrent</code> (2,304 ops)", "3.49", "38.06", "53.85", "0.06x", "0.71x"],
    ["<code>11-events-streams</code> (100k + 16MB)", "8.31", "9.39", "190.58", "0.04x", "0.05x"],
    ["<code>08-timers-async-fanout</code> (4k ALS)", "3.57", "10.97", "79.39", "0.04x", "0.14x"],
  ],
  [1, 2, 3]
)}

${h3("Trade-offs")}
<p>
  <code>tsbeam</code> is much faster than Bun and Node.js when spawning and coordinating many concurrent
  workers (because <code>worker_threads</code> maps to BEAM processes instead of OS threads + V8 isolates),
  and slightly faster on parallel zlib and concurrent Keep-Alive HTTP.
</p>
<p>
  Tight single-threaded JavaScript loops (such as 100k EventEmitter dispatches or 20k small URL parses)
  remain faster on V8 and JavaScriptCore, because <code>tsbeam</code> stores mutable JS objects in
  concurrent ETS tables rather than single-threaded inline-cached object layouts. Overall geometric mean
  across all 15 benchmarks is <code>0.52x</code> relative to Bun 1.4.4.
</p>

${h2("Running the suites yourself")}
${codeBlock(
`cargo test --workspace
bash tests/e2e/run_all.sh
bash tests/node-compat/run_compat.sh
bash tests/node-upstream/run_upstream.sh --jobs 8 --timeout 20
BENCH_RUNS=3 bash benchmarks/run_bench.sh`,
  "bash"
)}
`,
};
