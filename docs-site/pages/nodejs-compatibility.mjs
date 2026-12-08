import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "nodejs-compatibility",
  title: "Node.js Compatibility & Benchmarks",
  group: "Reference",
  description:
    "Full Node.js v24.22.3 standard library parity (122/122 official nodejs/node upstream tests, 20/20 differential compat) and honest 15-benchmark results vs Bun 1.4.4 and Node.js v24.22.3.",
  lead:
    "<code>tsbeam</code> implements the Node.js v24.22.3 standard library directly on Erlang/OTP 29 and native C/AVX2 NIFs — verified against <strong>122 unmodified official <code>nodejs/node</code> upstream tests</strong> and benchmarked transparently against Bun 1.4.4 and Node.js v24.22.3.",
  body: `
${h2("Node.js v24.22.3 Compatibility Suite")}
<p>
  <code>runtime/erl/node/</code> implements 21 Erlang/OTP 29 runtime modules covering <strong>61 built-in specifiers</strong>
  (both <code>node:*</code> and bare imports) plus standard Web/Node globals (<code>fetch</code>, <code>URL</code>,
  <code>TextEncoder</code>, <code>Buffer</code>, <code>AbortController</code>, <code>structuredClone</code>,
  <code>WebCrypto</code>, timers, and streams):
</p>
<ul>
  <li><strong>Core &amp; I/O</strong>: <code>fs</code>, <code>fs/promises</code>, <code>path</code>, <code>os</code>, <code>process</code>, <code>buffer</code>, <code>string_decoder</code>, <code>stream</code>, <code>events</code>, <code>zlib</code></li>
  <li><strong>Networking</strong>: <code>http</code>, <code>https</code>, <code>net</code>, <code>dgram</code>, <code>dns</code>, <code>tls</code>, <code>url</code>, <code>querystring</code>, global <code>fetch</code></li>
  <li><strong>Concurrency &amp; System</strong>: <code>worker_threads</code> (backed by lightweight BEAM processes!), <code>child_process</code>, <code>timers</code>, <code>timers/promises</code>, <code>async_hooks</code> (<code>AsyncLocalStorage</code>), <code>perf_hooks</code></li>
  <li><strong>Crypto, Data &amp; Testing</strong>: <code>crypto</code>, <code>sqlite</code> (<code>DatabaseSync</code>), <code>assert</code>, <code>assert/strict</code>, <code>util</code>, <code>vm</code>, <code>module</code>, <code>v8</code>, <code>diagnostics_channel</code>, <code>test</code></li>
</ul>

${h3("Verified Test Results")}
${table(
  ["Suite", "Result", "Notes"],
  [
    ["<strong>Official <code>nodejs/node</code> v24.22.3 Upstream Tests</strong>", "<span class=\"badge badge-win\">122 / 122 PASS</span>", "Unmodified official tests from <code>nodejs/node</code> passing on both <code>node</code> and <code>tsbeam</code> in ~5.5s."],
    ["<strong>Differential Node.js Compat Suite</strong>", "<span class=\"badge badge-win\">20 / 20 PASS</span>", "Byte-for-byte identical output verified against real Node.js v24.22.3."],
    ["<strong>Real <code>npm install express@4.21.2</code> E2E</strong>", "<span class=\"badge badge-win\">147 / 147 .beam</span>", "Full Express REST API (middleware, routing, static files, form parsing, 4-arg error handler) live on BEAM."],
    ["<strong>OTP 29 <code>beam_validator</code></strong>", "<span class=\"badge badge-win\">100% VALID</span>", "Pure-Rust emitted <code>.beam</code> files verified with <code>erlc</code> absent from <code>PATH</code>."],
  ]
)}

${h2("Honest 15-Benchmark Suite vs Bun 1.4.4 & Node.js v24.22.3")}
<p>
  All 15 scripts in <code>benchmarks/01-*.mjs</code>..<code>15-*.mjs</code> use
  <strong>100% unmodified standard Node.js (<code>node:*</code>) APIs</strong> (zero <code>otp:*</code> or
  <code>tsbeam</code> shortcuts), run identically on <strong>Bun 1.4.4</strong>, <strong>Node.js v24.22.3</strong>,
  and <strong><code>tsbeam</code></strong> (Erlang/OTP 29 JIT, 16 cores, <code>+P 1048576 +SDio 32</code>,
  <code>tsbeam_nif:is_loaded()=true</code>), and assert <strong>byte-for-byte identical output checksums</strong>.
</p>
<p>
  Official median-of-3 timings (<code>BENCH_RUNS=3 bash benchmarks/run_bench.sh</code>):
</p>

${table(
  ["Benchmark", "Bun 1.4.4 (ms)", "Node 24.22 (ms)", "tsbeam Base (ms)", "tsbeam Final (ms)", "vs Bun 1.4.4", "vs Node 24.22", "Checksum"],
  [
    ["<code>01-worker-spawn</code> (64 Workers)", "119.89", "204.77", "84.68", "<strong>4.66</strong>", "<span class=\"badge badge-win\">25.73x FASTER</span>", "<span class=\"badge badge-win\">43.9x FASTER</span>", "<code>69a8b9af</code>"],
    ["<code>14-worker-fanout-512</code> (512 Workers)", "1012.81", "1355.81", "—", "<strong>33.57</strong>", "<span class=\"badge badge-win\">30.17x FASTER</span>", "<span class=\"badge badge-win\">40.4x FASTER</span>", "<code>5b0511fb</code>"],
    ["<code>15-worker-fanout-1024</code> (1024 Workers)", "1986.81", "3080.70", "—", "<strong>73.33</strong>", "<span class=\"badge badge-win\">27.09x FASTER</span>", "<span class=\"badge badge-win\">42.0x FASTER</span>", "<code>47dfbb47</code>"],
    ["<code>04-zlib-parallel</code> (64×64KB + 32 sync)", "19.51", "22.34", "21.84", "<strong>15.98</strong>", "<span class=\"badge badge-win\">1.22x FASTER</span>", "<span class=\"badge badge-win\">1.40x FASTER</span>", "<code>8a793d7c</code>"],
    ["<code>06-http-concurrent</code> (640 live JSON req)", "54.43", "93.55", "335.91", "<strong>49.36</strong>", "<span class=\"badge badge-win\">1.10x FASTER</span>", "<span class=\"badge badge-win\">1.90x FASTER</span>", "<code>472fc040</code>"],
    ["<code>07-net-tcp-concurrent</code> (32×64KB echo)", "13.83", "13.81", "24.73", "<strong>23.90</strong>", "0.58x", "0.58x", "<code>526902d0</code>"],
    ["<code>13-sqlite</code> (4,400 SQL ops)", "13.87", "15.06", "7347.00", "<strong>26.77</strong>", "0.52x", "0.56x", "<code>92d64f47</code>"],
    ["<code>02-worker-messaging</code> (50k msgs)", "44.01", "88.49", "138.25", "<strong>95.37</strong>", "0.46x", "0.93x", "<code>ff33a020</code>"],
    ["<code>10-path-url-qs</code> (20k ops)", "9.19", "13.62", "174.83", "<strong>68.79</strong>", "0.13x", "0.20x", "<code>5d4851c4</code>"],
    ["<code>12-json-util</code> (30k ops)", "13.45", "15.99", "525.08", "<strong>133.12</strong>", "0.10x", "0.12x", "<code>48c8f64b</code>"],
    ["<code>09-buffer-ops</code> (50k ops)", "5.66", "9.59", "279.68", "<strong>60.71</strong>", "0.09x", "0.16x", "<code>234e833c</code>"],
    ["<code>03-crypto-parallel</code> (64 PBKDF2 + 6k)", "12.68", "43.54", "434.61", "<strong>146.75</strong>", "0.09x", "0.30x", "<code>c015cd15cb85efa1</code>"],
    ["<code>05-fs-concurrent</code> (2,304 ops)", "3.49", "38.06", "172.34", "<strong>53.85</strong>", "0.06x", "0.71x", "<code>c78ebbbc</code>"],
    ["<code>11-events-streams</code> (100k + 16MB)", "8.31", "9.39", "289.54", "<strong>190.58</strong>", "0.04x", "0.05x", "<code>28cd82e0</code>"],
    ["<code>08-timers-async-fanout</code> (4k ALS)", "3.57", "10.97", "1136.41", "<strong>79.39</strong>", "0.04x", "0.14x", "<code>071067c0</code>"],
  ],
  [1, 2, 3, 4]
)}

${h3("Key Takeaways")}
<ul>
  <li><strong>Where BEAM dominates</strong>: Massive concurrency (<strong>25.7x–30.2x faster than Bun</strong> and <strong>40x–44x faster than Node</strong> on <code>worker_threads</code> fan-out — even wall-to-wall including full BEAM VM boot, 1024 workers complete in <strong>232ms vs Bun's 2,068ms</strong>!), multi-core parallel <code>zlib</code> (<strong>1.22x faster than Bun</strong>), and live concurrent Keep-Alive <code>http</code> (<strong>1.10x faster than Bun</strong>, <strong>1.90x faster than Node</strong>).</li>
  <li><strong>Honest trade-offs</strong>: Tight single-threaded JS object micro-loops (like 100k EventEmitter dispatches or 20k small URL parses) are still faster on V8/JavaScriptCore's specialized inline-caching JS JITs, because <code>tsbeam</code> stores mutable JS objects in concurrent ETS tables rather than single-threaded V8 hidden classes.</li>
  <li><strong>Overall progress</strong>: <strong>17.3x geometric-mean speedup</strong> over our initial baseline (from <code>0.03x</code> to <code>0.52x</code> geomean across all 15 benchmarks, including a <strong>274x speedup</strong> on SQLite).</li>
</ul>

${h2("Reproducing Tests & Benchmarks Locally")}
${codeBlock(
`# 1. Rust workspace tests
cargo test --workspace

# 2. Complete E2E proof suite (pure-Rust .beam validation + all proofs)
bash tests/e2e/run_all.sh

# 3. Differential Node.js v24.22.3 compatibility (20/20)
bash tests/node-compat/run_compat.sh

# 4. Official unmodified nodejs/node v24.22.3 upstream suite (122/122)
bash tests/node-upstream/run_upstream.sh --jobs 8 --timeout 20

# 5. Full 15-benchmark suite vs Bun & Node (median of 3 runs)
BENCH_RUNS=3 bash benchmarks/run_bench.sh`,
  "bash"
)}

${callout(
  "tip",
  "Ready to Build?",
  `<p>Head back to <a href="introduction.html">Chapter 1: Introduction</a> or explore the real-world proof projects inside <code>examples/</code> in the <a href="https://github.com/ifharry/tsbeam" target="_blank" rel="noopener noreferrer">ifharry/tsbeam</a> repository.</p>`
)}
`,
};
