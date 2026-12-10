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
- **Multi-Core & Native NIF Performance** — Beats both Bun 1.4.4 and Node.js v24.22.3 on 9/18 standard Node.js benchmarks: `node:http` **3.1x–4.3x faster** (`/ping` p95 **5.7x lower** under heavy CPU load), `node:net` **1.33x faster**, `node:zlib` **1.56x faster**, and `node:worker_threads` **29x–57x faster**.
- **Seamless Erlang FFI** — Import any of the 1,321+ installed OTP libraries via `"otp:<module>"` or custom `.erl` files directly (`import * as math from "./math.erl"`).

---

## Commands

Both `sb` and `sunbeam` invoke the same CLI:

| Command | Description |
|---|---|
| `sb <file.ts> [args...]` | Compile and run a TypeScript/JavaScript file directly |
| `sb init [dir]` | Scaffold a new `sunbeam` project with `sunbeam.d.ts` |
| `sb add / remove / install` | Manage `npm` dependencies |
| `sb run <file-or-script>` | Run a file (with `--sname`, `--name`, `--cookie`) or `package.json` script |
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
