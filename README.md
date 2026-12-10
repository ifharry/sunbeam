# tsbeam

**TypeScript on the BEAM.** Compile TypeScript, JavaScript, and `npm` packages directly to genuine **Erlang/OTP 29 `.beam` bytecode** with full Node.js compatibility and first-class OTP concurrency, fault tolerance, clustering, and zero-downtime hot code reloading.

**[Read the Documentation →](https://ifharry.github.io/tsbeam/)**

---

## Quickstart

```bash
# Install via Homebrew (macOS & Linux — installs Erlang/OTP automatically)
brew install ifharry/tap/tsbeam

# Scaffold a new project (package.json, tsconfig.json, tsbeam.d.ts, src/index.ts)
tsbeam init my-app && cd my-app

# Run TypeScript directly — no build step required
tsbeam src/index.ts

# Install npm packages & run tests
tsbeam add express
tsbeam test

# Build a self-contained OTP release bundle & hot-reload a live node with zero downtime
tsbeam bundle src/index.ts -o dist --name my-app
./dist/my-app --sname app --cookie secret
tsbeam reload --node app@$(hostname -s) --cookie secret src/index.ts
```

Or build from source (requires Rust + Erlang/OTP 29):

```bash
cargo build --release --workspace
bash runtime/nif/build_nif.sh
```

---

## First-Class OTP in TypeScript

No `atom()` or `tuple()` boilerplate — just clean TypeScript backed by genuine Erlang/OTP 29 behaviors:

```ts
import { GenServer, Supervisor, Cluster } from "tsbeam";

type Call = { type: "inc"; by: number } | { type: "get" };

class Counter implements GenServer<number, Call> {
  init(start: number) { return { ok: start }; }
  handleCall(msg: Call, _from: unknown, count: number) {
    if (msg.type === "inc") return { reply: count + msg.by, state: count + msg.by };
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

console.log(GenServer.call("counter", { type: "inc", by: 5 })); // 5
```

---

## Highlights

- **Pure-Rust BEAM Bytecode (`oxc` → `.beam`)** — Compiles `.ts`, `.tsx`, `.js`, `.mjs`, `.cjs`, and `node_modules` directly to OTP 29 `.beam` bytecode without calling `erlc` for TypeScript.
- **Automatic BEAM Concurrency & Supervision** — Standard `node:http`, `express()`, and `node:net` apps automatically get 16-core parallel per-connection BEAM processes, OTP supervision (`tsbeam_node_sup`) with "Let It Crash" fault isolation (no `tsbeam` imports required), and atomic concurrent closure counters (`count++`) and arrays.
- **First-Class OTP Stdlib (`"tsbeam"`)** — `GenServer`, `Supervisor`, `DynamicSupervisor`, `Agent`, `Task`, `ETS`, `Registry`, `Process`, `Cluster` (`LocalEpmd`, `Epmd`, `Gossip`, `Dns`, `pg`), and `HotReload`.
- **Node.js v24.22.3 Compatibility** — 122/122 unmodified official `nodejs/node` tests passing, 20/20 differential compat suites passing, and real `npm install express` REST APIs running live on BEAM.
- **Multi-Core & Native NIF Performance** — Beats both Bun 1.4.4 and Node.js v24.22.3 on 9/18 standard Node.js benchmarks: `node:http` **3.1x–4.3x faster** (`/ping` p95 **5.7x lower** under heavy CPU load), `node:net` **1.33x faster**, `node:zlib` **1.56x faster**, and `node:worker_threads` **29x–57x faster**.
- **Seamless Erlang FFI** — Import any of the 1,321+ installed OTP libraries via `"otp:<module>"` or custom `.erl` files directly (`import * as math from "./math.erl"`).

---

## Commands

| Command | Description |
|---|---|
| `tsbeam <file.ts> [args...]` | Compile and run a TypeScript/JavaScript file directly |
| `tsbeam init [dir]` | Scaffold a new `tsbeam` project with `tsbeam.d.ts` |
| `tsbeam add / remove / install` | Manage `npm` dependencies |
| `tsbeam run <file-or-script>` | Run a file (with `--sname`, `--name`, `--cookie`) or `package.json` script |
| `tsbeam dev <file.ts>` | Watch files and restart on save |
| `tsbeam test [paths...]` | Discover and run tests (`node --test` compatible) |
| `tsbeam build <entry>` | Emit `.beam` bytecode files |
| `tsbeam bundle <entry>` | Build a self-contained BEAM release bundle with launcher |
| `tsbeam reload --node <n> <entry>` | Zero-downtime hot code upgrade on a live BEAM node |
| `tsbeam check <entry>` | Parse and validate a project with `oxc` |
| `tsbeam disasm <file.beam>` | Disassemble a `.beam` file via `beam_disasm` |
| `tsbeam gen-otp-types` | Generate `.d.ts` declarations for all installed OTP 29 modules |

---

## Learn More

- **Docs**: [ifharry.github.io/tsbeam](https://ifharry.github.io/tsbeam/)
- **ABI Specification**: [docs/ABI.md](docs/ABI.md)
- **Examples**: [`examples/`](examples/) (`ts-full-project`, `node-stdlib-demo`, `express-api`, `auto-beam-supervision`, `otp-bindings-demo`, `erl-extern-demo`, `gen-server-disterl`, `supervision-cluster-demo`, `hot-reload-demo`)
- **Tests & Benchmarks**: `cargo test --workspace`, `bash tests/e2e/run_all.sh`, `bash tests/node-compat/run_compat.sh`, `bash tests/node-upstream/run_upstream.sh`, `bash benchmarks/run_bench.sh`
