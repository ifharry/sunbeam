import { codeBlock, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "nodejs-compatibility",
  title: "Compatibility and Benchmarks",
  group: "API Reference",
  description:
    "Supported Node.js standard library modules, upstream test coverage, and benchmark measurements against Bun and Node.js.",
  body: `
<p>
  <code>sunbeam</code> implements the Node.js v24.22.3 standard library on top of Erlang/OTP 29 and
  native C NIFs. For a module-by-module API list, see <a href="api-nodejs-stdlib.html">Node.js Standard Library</a>.
  This page summarizes test coverage and benchmark results.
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
    ["Official <code>nodejs/node</code> v24.22.3 upstream tests", "122 / 122 pass", "Unmodified tests from <code>nodejs/node</code> running on both <code>node</code> and <code>sb</code>."],
    ["Differential compatibility suite", "20 / 20 pass", "Output compared byte-for-byte against Node.js v24.22.3."],
    ["Express 4.21.2 end-to-end test", "Pass", "147 compiled <code>.beam</code> modules covering routing, middleware, static files, and error handlers."],
    ["OTP 29 <code>beam_validator</code>", "Pass", "Emitted <code>.beam</code> files validated with <code>erlc</code> absent from <code>PATH</code>."],
  ]
)}

${h2("Benchmarks: Azure 96-vCPU AMD EPYC 9V45 Zen 5")}
<p>
  Measured on an Azure <code>Standard_D96as_v7</code> VM (<code>eastus</code>, AMD EPYC 9V45 48-core /
  96-thread Zen 5, 2 NUMA nodes, Ubuntu 24.04, Linux 7.0) comparing Bun <code>1.4.4</code>, Node.js
  <code>v24.22.3</code>, and <code>sunbeam 0.2.0</code> on Erlang/OTP <code>29.2</code>
  (<code>schedulers=96</code>, BEAM JIT, native <code>sunbeam_nif</code> loaded). All scripts are
  unmodified standard Node.js / Express / <code>ws</code> code.
</p>

${h3("Official Bun bench/ suite (median of 3, bombardier -c 50 -d 5s, 4x8 WS clients, 0% errors)")}
${table(
  ["Benchmark", "Bun 1.4.4", "Node 24.22", "sunbeam (sb)", "vs Bun", "vs Node", "p99 (sb / Bun / Node)"],
  [
    ["<code>ws@8.21.3</code> (32c broadcast)", "164,477 msgs/s", "148,667 msgs/s", "680,177 msgs/s", "4.14x faster", "4.58x faster", "—"],
    ["<code>raw-https</code> (TLS 1.3 NIF)", "96,349 req/s", "81,708 req/s", "201,156 req/s", "2.09x faster", "2.46x faster", "1.03 / 1.11 / 0.98 ms"],
    ["<code>express@5.2.1</code> TLS 1.3", "74,702 req/s", "47,597 req/s", "145,227 req/s", "1.94x faster", "3.05x faster", "0.56 / 1.49 / 2.45 ms"],
    ["<code>raw-http</code>", "106,392 req/s", "104,834 req/s", "202,752 req/s", "1.91x faster", "1.93x faster", "1.08 / 1.05 / 0.70 ms"],
    ["<code>express@5.2.1</code> HTTP", "81,401 req/s", "56,625 req/s", "154,787 req/s", "1.90x faster", "2.73x faster", "0.54 / 1.49 / 1.68 ms"],
  ],
  [1, 2, 3]
)}

<p>
  On all five official Bun server and WebSocket workloads (default unpinned <code>sb</code> across 96
  vCPUs), <code>sunbeam</code> beats Bun 1.4.4 by 1.90x to 4.14x and Node.js v24.22.3 by 1.93x to 4.58x,
  with 2.7x to 4.4x lower <code>p99</code> latency on Express 5.2.1 (<code>0.54–0.56 ms</code>).
</p>
<p>
  Splitting object properties into a dedicated ETS table (<code>sunbeam_props</code>) and skipping
  global-heap scanning on local arena writes eliminated the earlier cross-NUMA cache-line contention on
  the 2-NUMA-node host: <code>ws@8.21.3</code> broadcast increased 8.44x from <code>80,616</code> to
  <code>680,177 msgs/s</code> unpinned (matching single-NUMA pinned <code>687,307 msgs/s</code>), and
  unpinned 96-vCPU <code>express@5.2.1</code> HTTP scaled 32.4% higher than single-NUMA 48-vCPU
  (<code>154,787</code> vs <code>116,928 req/s</code>).
</p>

${h3("96-vCPU BEAM concurrency suite (100% checksum match, 5.40x geomean vs Bun)")}
${table(
  ["Benchmark", "Bun 1.4.4 (ms)", "Node 24.22 (ms)", "sunbeam (ms)", "vs Bun", "Wall sb / Bun (ms)", "Checksum"],
  [
    ["<code>15-worker-fanout-1024</code> (1,024 workers)", "3654.48", "1564.30", "72.99", "50.07x faster", "334 / 3713", "<code>47dfbb47</code>"],
    ["<code>14-worker-fanout-512</code> (512 workers)", "1194.10", "989.37", "37.72", "31.66x faster", "292 / 1274", "<code>5b0511fb</code>"],
    ["<code>01-worker-spawn</code> (64 workers)", "47.64", "128.54", "5.85", "8.14x faster", "248 / 79", "<code>69a8b9af</code>"],
    ["<code>16-http-parallel-cpu</code> (128x pbkdf2+gzip)", "124.58", "153.00", "40.16", "3.10x faster", "294 / 147", "<code>a2bcc555</code>"],
    ["<code>17-http-no-blocking</code> (16 heavy + 64 ping)", "98.01", "126.13", "54.17", "1.81x faster", "319 / 122", "<code>30d528c2</code>"],
    ["<code>06-http-concurrent</code> (640 JSON req)", "44.21", "82.58", "31.67", "1.40x faster", "282 / 66", "<code>472fc040</code>"],
    ["<code>18-parallel-pipeline</code> (64x fs+pbkdf2+gz)", "15.23", "30.72", "11.54", "1.32x faster", "276 / 35", "<code>6771aa69</code>"],
  ],
  [1, 2, 3]
)}

<p>
  In <code>17-http-no-blocking</code> on the 96-vCPU VM, <code>/ping</code> tail latency was
  <code>p95 = 40.44 ms</code> / <code>max = 41.71 ms</code> on <code>sunbeam</code>, versus
  <code>93.36 ms</code> / <code>93.51 ms</code> on Bun 1.4.4 and <code>121.24 ms</code> /
  <code>121.44 ms</code> on Node.js v24.22.3.
</p>

${h2("Benchmarks: Full 18-Suite Standard Library (16-Core Workstation)")}
<p>
  The 18 scripts in <code>benchmarks/01-*.mjs</code> through <code>18-*.mjs</code> use standard
  <code>node:*</code> APIs with no <code>otp:*</code> or <code>sunbeam</code> imports. Each benchmark
  verifies identical output checksums across Bun 1.4.4, Node.js v24.22.3, and <code>sunbeam</code>
  (Erlang/OTP 29 JIT, 16 cores, <code>+P 1048576 +SDio 32</code>, NIF enabled).
</p>
<p>
  Median of 3 runs (<code>BENCH_RUNS=3 bash benchmarks/run_bench.sh</code>):
</p>

${table(
  ["Benchmark", "Bun 1.4.4 (ms)", "Node 24.22 (ms)", "sunbeam (ms)", "vs Bun", "vs Node"],
  [
    ["<code>01-worker-spawn</code> (64 workers)", "297.83", "413.22", "5.21", "57.17x faster", "79.3x faster"],
    ["<code>15-worker-fanout-1024</code> (1024 workers)", "3009.76", "3063.05", "81.21", "37.06x faster", "37.7x faster"],
    ["<code>14-worker-fanout-512</code> (512 workers)", "1056.91", "1328.77", "36.23", "29.17x faster", "36.7x faster"],
    ["<code>16-http-parallel-cpu</code> (128x pbkdf2 + gzip)", "119.64", "145.48", "27.64", "4.33x faster", "5.26x faster"],
    ["<code>17-http-no-blocking</code> (16 heavy + 64 ping)", "88.98", "110.40", "21.21", "4.20x faster", "5.21x faster"],
    ["<code>06-http-concurrent</code> (640 JSON req)", "56.32", "95.50", "18.43", "3.06x faster", "5.18x faster"],
    ["<code>18-parallel-pipeline</code> (64x fs + pbkdf2 + gz)", "16.25", "25.50", "8.67", "1.87x faster", "2.94x faster"],
    ["<code>04-zlib-parallel</code> (64x64KB + 32 sync)", "20.41", "25.60", "13.05", "1.56x faster", "1.96x faster"],
    ["<code>07-net-tcp-concurrent</code> (32x64KB echo)", "14.12", "14.28", "10.58", "1.33x faster", "1.35x faster"],
    ["<code>13-sqlite</code> (4,400 SQL ops)", "14.89", "15.91", "27.42", "0.54x", "0.58x"],
    ["<code>02-worker-messaging</code> (50k msgs)", "47.97", "88.89", "92.68", "0.52x", "0.96x"],
    ["<code>10-path-url-qs</code> (20k ops)", "15.17", "21.95", "104.98", "0.14x", "0.21x"],
    ["<code>12-json-util</code> (30k ops)", "27.73", "37.84", "211.96", "0.13x", "0.18x"],
    ["<code>09-buffer-ops</code> (50k ops)", "5.83", "9.75", "64.29", "0.09x", "0.15x"],
    ["<code>03-crypto-parallel</code> (64 PBKDF2 + 6k)", "13.25", "45.96", "152.36", "0.09x", "0.30x"],
    ["<code>11-events-streams</code> (100k + 16MB)", "16.86", "18.65", "285.31", "0.06x", "0.07x"],
    ["<code>05-fs-concurrent</code> (2,304 ops)", "3.73", "35.43", "69.38", "0.05x", "0.51x"],
    ["<code>08-timers-async-fanout</code> (4k ALS)", "3.67", "12.06", "135.49", "0.03x", "0.09x"],
  ],
  [1, 2, 3]
)}

${h3("Tail latency under CPU load")}
<p>
  In <code>17-http-no-blocking</code>, 64 lightweight <code>/ping</code> requests run alongside 16
  synchronous <code>pbkdf2Sync(50000)</code> HTTP requests. Because single-threaded event loops stall
  while synchronous crypto runs, their <code>/ping</code> latency spikes, whereas <code>sunbeam</code>
  schedules each HTTP connection in its own BEAM process:
</p>
<ul>
  <li><strong>sunbeam</strong>: <code>p95 = 14.83ms</code>, <code>max = 16.05ms</code></li>
  <li><strong>Bun 1.4.4</strong>: <code>p95 = 84.77ms</code>, <code>max = 84.81ms</code> (5.7x higher p95)</li>
  <li><strong>Node.js v24.22.3</strong>: <code>p95 = 105.32ms</code>, <code>max = 105.59ms</code> (7.1x higher p95)</li>
</ul>

${h3("Trade-offs")}
<p>
  <code>sunbeam</code> beats both Bun 1.4.4 and Node.js v24.22.3 on 9 of the 18 benchmarks: concurrent
  <code>worker_threads</code> (29x to 57x faster), parallel HTTP servers (3.06x to 4.33x faster),
  parallel I/O + CPU pipelines (1.87x faster), parallel <code>zlib</code> (1.56x faster), and concurrent
  <code>node:net</code> TCP echo (1.33x faster).
</p>
<p>
  Tight single-threaded JavaScript loops (such as 100k EventEmitter dispatches or 20k small URL parses)
  remain faster on V8 and JavaScriptCore, because <code>sunbeam</code> stores mutable JS objects in
  concurrent ETS tables rather than single-threaded inline-cached object layouts. Overall geometric mean
  across all 18 benchmarks is <code>0.85x</code> relative to Bun 1.4.4.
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
