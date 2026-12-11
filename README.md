# sunbeam

**TypeScript on the BEAM.** Compile TypeScript, JavaScript, and `npm` packages directly to genuine **Erlang/OTP 29 `.beam` bytecode** with full Node.js compatibility and first-class OTP concurrency, fault tolerance, clustering, and zero-downtime hot code reloading.

**[Read the Documentation →](https://ifharry.github.io/sunbeam/)**

---

## Quickstart

```bash
# Install via Homebrew (macOS & Linux — installs Erlang/OTP automatically)
brew install ifharry/tap/sunbeam

# Scaffold a new project (package.json, tsconfig.json, sunbeam.d.ts, src/index.ts)
sb init my-app && cd my-app

# Run TypeScript directly — no build step required
sb src/index.ts

# Install npm packages & run tests
sb add express
sb test

# Build a self-contained OTP release bundle & hot-reload a live node with zero downtime
sb bundle src/index.ts -o dist --name my-app
./dist/my-app --sname app --cookie secret
sb reload --node app@$(hostname -s) --cookie secret src/index.ts
```

Or build from source (requires Rust + Erlang/OTP 29):

```bash
cargo build --release --workspace
bash runtime/nif/build_nif.sh
```

---

## First-Class OTP in TypeScript

No `atom()` or `tuple()` boilerplate — define typed OTP actors, supervision trees, PubSub, TTL caches, and distributed clusters in plain TypeScript:

```ts
import { defineServer, Application, Cluster } from "sunbeam";

const Counter = defineServer({
  init: (start: number) => start,
  calls: {
    get: (n) => [n, n],
    inc: (n, by: number) => [n + by, n + by],
  },
  casts: {
    reset: () => 0,
  },
});

Application.start({
  cluster: { local: Cluster.Strategy.LocalEpmd() },
  children: [Counter.childSpec(0, { name: "counter" })],
});

const counter = Counter.connect("counter");
console.log(counter.inc(5)); // 5
```

---

## Highlights

- **Pure-Rust BEAM Bytecode (`oxc` → `.beam`)** — Compiles `.ts`, `.tsx`, `.js`, `.mjs`, `.cjs`, and `node_modules` directly to OTP 29 `.beam` bytecode without calling `erlc` for TypeScript.
- **Automatic BEAM Concurrency & Supervision** — Standard `node:http`, `express()`, and `node:net` apps automatically get 16-core parallel per-connection BEAM processes, OTP supervision (`sunbeam_node_sup`) with "Let It Crash" fault isolation (no `sunbeam` imports required), and atomic concurrent closure counters (`count++`) and arrays.
- **First-Class OTP Stdlib (`"sunbeam"`)** — `defineServer`, `GenServer` (`handleContinue`, `timeout`, `hibernate`), `Supervisor`, `DynamicSupervisor`, `Application`, `PubSub`, `Cache`, `Agent`, `Task` (`asyncStream`, `parallel`, `race`), `ETS`, `Registry`, `Process`, `Cluster` (`LocalEpmd`, `Epmd`, `Gossip`, `Dns`, `pg`, `broadcastCall`), and `HotReload`.
- **Node.js v24.22.3 Compatibility** — 122/122 unmodified official `nodejs/node` tests passing, 20/20 differential compat suites passing, and real `npm install express` REST APIs running live on BEAM.
- **Multi-Core & Native NIF Performance** — On a 96-vCPU AMD EPYC 9V45 Zen 5 VM (`Standard_D96as_v7`, Erlang/OTP 29.2), sweeps all **5/5** official Bun HTTP/HTTPS/Express/WebSocket benchmarks against both Bun 1.4.4 and Node.js v24.22.3: `ws@8.21.3` 32-client broadcast **680,177 msgs/s (4.14x Bun, 4.58x Node)**, `raw-https` TLS 1.3 **201,156 req/s (2.09x Bun)**, `raw-http` **202,752 req/s (1.91x Bun)**, `express@5.2.1` TLS 1.3 **145,227 req/s (1.94x Bun, `p99 0.56ms`)**, and `express@5.2.1` HTTP **154,787 req/s (1.90x Bun, `p99 0.54ms`)**, plus **5.40x geomean faster** on the BEAM concurrency suite (up to **50.07x faster** on 1,024 `node:worker_threads`). See [Compatibility and Benchmarks](https://ifharry.github.io/sunbeam/nodejs-compatibility.html) for full numbers and trade-offs.
- **Seamless Erlang FFI** — Import any of the 1,321+ installed OTP libraries via `"otp:<module>"` or custom `.erl` files directly (`import * as math from "./math.erl"`).

---

## Benchmarks (96-vCPU AMD EPYC 9V45 Zen 5)

Measured on Azure `Standard_D96as_v7` (Ubuntu 24.04, Erlang/OTP 29.2, Bun `1.4.4`, Node.js `v24.22.3`, median of 3 runs, 0% errors, unmodified official scripts):

### Official Bun `bench/` Suite (`bombardier -c 50 -d 5s`, 4×8 closed-loop WS clients)

| Benchmark | Bun 1.4.4 | Node.js 24.22 | `sunbeam` (`sb`) | vs Bun 1.4.4 | vs Node 24.22 | `p99` (sb / Bun / Node) |
|---|---:|---:|---:|---:|---:|---|
| `ws@8.21.3` (32c broadcast) | 164,477 msgs/s | 148,667 msgs/s | **680,177 msgs/s** | **4.14x faster** | **4.58x faster** | — |
| `raw-https` (TLS 1.3 NIF) | 96,349 req/s | 81,708 req/s | **201,156 req/s** | **2.09x faster** | **2.46x faster** | **1.03** / 1.11 / 0.98 ms |
| `express@5.2.1` TLS 1.3 | 74,702 req/s | 47,597 req/s | **145,227 req/s** | **1.94x faster** | **3.05x faster** | **0.56** / 1.49 / 2.45 ms |
| `raw-http` | 106,392 req/s | 104,834 req/s | **202,752 req/s** | **1.91x faster** | **1.93x faster** | 1.08 / 1.05 / 0.70 ms |
| `express@5.2.1` HTTP | 81,401 req/s | 56,625 req/s | **154,787 req/s** | **1.90x faster** | **2.73x faster** | **0.54** / 1.49 / 1.68 ms |

### BEAM Concurrency Suite (100% Checksum Match — 5.40x Geomean Faster than Bun)

| Benchmark | Bun 1.4.4 (ms) | Node 24.22 (ms) | `sunbeam` (ms) | vs Bun 1.4.4 |
|---|---:|---:|---:|---:|
| `15-worker-fanout-1024` (1,024 workers) | 3,654.48 | 1,564.30 | **72.99** | **50.07x faster** |
| `14-worker-fanout-512` (512 workers) | 1,194.10 | 989.37 | **37.72** | **31.66x faster** |
| `01-worker-spawn` (64 workers) | 47.64 | 128.54 | **5.85** | **8.14x faster** |
| `16-http-parallel-cpu` (128x pbkdf2+gzip) | 124.58 | 153.00 | **40.16** | **3.10x faster** |
| `17-http-no-blocking` (16 heavy + 64 ping) | 98.01 | 126.13 | **54.17** | **1.81x faster** |
| `06-http-concurrent` (640 JSON req) | 44.21 | 82.58 | **31.67** | **1.40x faster** |
| `18-parallel-pipeline` (64x fs+pbkdf2+gz) | 15.23 | 30.72 | **11.54** | **1.32x faster** |

*(Single-threaded JS micro-loops remain faster on V8/JavaScriptCore; see the [full benchmark page](https://ifharry.github.io/sunbeam/nodejs-compatibility.html) for all 18 stdlib benchmarks and NUMA scaling notes.)*

---

## Commands

Both `sb` and `sunbeam` invoke the same CLI:

| Command | Description |
|---|---|
| `sb <file.ts> [args...]` | Compile and run a TypeScript/JavaScript file directly |
| `sb init [dir]` | Scaffold a new `sunbeam` project with `sunbeam.d.ts` |
| `sb add / remove / install` | Manage `npm` dependencies |
| `sb run <file-or-script>` | Run a file (with `--sname`, `--name`, `--cookie`) or `package.json` script |
| `sb watch <file.ts>` | Watch files and automatically hot-reload changed modules live on save |
| `sb dev <file.ts>` | Watch files and restart on save |
| `sb test [paths...]` | Discover and run tests (`node --test` compatible) |
| `sb build <entry>` | Emit `.beam` bytecode files |
| `sb bundle <entry>` | Build a self-contained BEAM release bundle with launcher |
| `sb reload --node <n> <entry>` | Zero-downtime hot code upgrade on a live BEAM node |
| `sb check <entry>` | Parse and validate a project with `oxc` |
| `sb disasm <file.beam>` | Disassemble a `.beam` file via `beam_disasm` |
| `sb gen-otp-types` | Generate `.d.ts` declarations for all installed OTP 29 modules |

---

## Learn More

- **Docs**: [ifharry.github.io/sunbeam](https://ifharry.github.io/sunbeam/)
- **ABI Specification**: [docs/ABI.md](docs/ABI.md)
- **Examples**: [`examples/`](examples/) (`ts-full-project`, `node-stdlib-demo`, `express-api`, `auto-beam-supervision`, `otp-bindings-demo`, `erl-extern-demo`, `gen-server-disterl`, `supervision-cluster-demo`, `hot-reload-demo`)
- **Tests & Benchmarks**: `cargo test --workspace`, `bash tests/e2e/run_all.sh`, `bash tests/node-compat/run_compat.sh`, `bash tests/node-upstream/run_upstream.sh`, `bash benchmarks/run_bench.sh`
