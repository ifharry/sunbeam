# `tsbeam` — TypeScript & Node.js to Erlang/BEAM Bytecode Compiler

`tsbeam` is a Rust compiler that parses full TypeScript, JavaScript, and `npm` (`node_modules`) projects with [`oxc`](https://oxc.rs) and emits genuine **Erlang/OTP 29 `.beam` bytecode** directly from Rust (without invoking `erlc` for `.ts`/`.tsx`/`.js`/`.mjs`/`.cjs` files), complete with:

- **Pure-Rust OTP 29 BEAM Bytecode Emitter (`tsbeam-beam`)**: Writes valid `FOR1`/`BEAM` binary files (`AtU8`, `Code`, `StrT`, `ImpT`, `ExpT`, `FunT`, `LitT`, `LocT`, `Line`) that pass OTP 29's `beam_validator` and `beam_disasm:file/1`.
- **Full TypeScript, JavaScript & `npm` (`node_modules`) Frontend (`tsbeam-frontend`)**: Powered by `oxc` (`oxc_parser`, `oxc_ast`, `oxc_resolver`, `oxc_semantic`, `oxc_transformer`) with `tsconfig.json` (JSONC, path aliases, `extends`), `package.json` (`main`/`exports`/`imports`/`type`), full `node_modules` CJS & ESM package resolution (including scoped packages, circular requires, `require.resolve`, `require.cache`, `__filename`/`__dirname`, optional `try { require(...) }` with `MODULE_NOT_FOUND`, and large `.json` modules such as `mime-db/db.json`), `.ts`/`.tsx`/`.mts`/`.cts`/`.js`/`.jsx`/`.mjs`/`.cjs`, `enum`/`const enum`, merged `namespace`, classes (`extends`/`super`/`#private`/getters/setters/parameter properties), closures with immutable capture unboxing & shared mutable cells, ES-spec `fn.length` formal arity, destructuring/spread, optional chaining, `try`/`catch`/`finally`, `async`/`await`, generators (`function*`/`yield`/`yield*`), and TSX/JSX.
- **Full Node.js v24.22.3 Standard Library (`runtime/erl/node/`)**: 21 Erlang/OTP 29 runtime modules covering 61 built-in specifiers (`node:*` and bare) plus Web/Node globals (`fs`, `fs/promises`, `path`, `os`, `process`, `buffer`, `events`, `stream`, `util`, `url`, `querystring`, `assert`, `timers`, `crypto`, `zlib`, `http`/`https`/`fetch`, `net`, `dgram`, `dns`, `tls`, `child_process`, `worker_threads`, `perf_hooks`, `async_hooks`, `vm`, `module`, `v8`, `diagnostics_channel`, `string_decoder`, `test`, `sqlite`, and more) — achieving **100% pass rate on both our 20-suite differential Node.js compat suite (`tests/node-compat/`) and 122 unmodified official `nodejs/node` v24.22.3 upstream tests (`tests/node-upstream/`)**, and running a real `npm install express@4.21.2` REST API (147 compiled `.beam` modules) live on BEAM.
- **High-Performance Multi-Core & Native NIF Engine (`runtime/nif/` + BEAM JIT)**: Combines native C/AVX2/OpenSSL/`libdeflate`/`libsqlite3`/`mutbuf` NIFs with BEAM JIT inline fast paths and a lock-free 16-core ETS/`persistent_term`/`atomics` runtime — outperforming both **Bun 1.4.4** and **Node.js v24.22.3** on 5 unmodified Node.js stdlib benchmarks (up to **30.2x faster than Bun** and **43.9x faster than Node** on concurrent `node:worker_threads`, **1.22x faster than Bun** on parallel `node:zlib`, and **1.10x faster than Bun** on live concurrent `node:http`).
- **Dynamic `"otp:<module>"` Bindings, TypeScript OTP `gen_server` & Distributed Erlang (`disterl`)**: Import any installed Erlang/OTP library (`"otp:lists"`, `"otp:ets"`, `"otp:gen_server"`, `"otp:net_adm"`, `"otp:rpc"`, `"otp:interop"`, etc.) with automatic JS ↔ Erlang term marshaling and JS closures passed directly as Erlang funs; implement genuine `-behaviour(gen_server)` processes in TypeScript via `"otp:tsbeam_gen_server"`; connect multi-node BEAM clusters with `--sname`/`--name`/`--cookie`/`--erl-arg`; and generate `.d.ts` ambient declarations for every installed OTP 29 module via `tsbeam gen-otp-types`.
- **`.erl` Extern Interop**: Import custom Erlang source files directly from TypeScript (`import * as kv from "./kv_server.erl"`). `tsbeam` compiles referenced `.erl` modules with `erlc` alongside emitted TypeScript `.beam` modules.

---

## Architecture

```text
TypeScript / JavaScript / npm (node_modules) Project (+ .erl externs)
        │
        ▼  crates/tsbeam-frontend  (OXC parser, tsconfig/package/node_modules resolver, immutable capture unboxing)
   tsbeam-ir                       (crates/tsbeam-ir — structured IR, require_map, JSON literals, module atoms)
        │
        ▼  crates/tsbeam-codegen   (register/Y-slot allocation, BEAM JIT inline fast paths, try/catch, make_fun3)
   tsbeam-beam                     (crates/tsbeam-beam — pure-Rust OTP 29 BEAM assembler & writer)
        │
        ▼
  *.beam bytecode  ──►  Erlang/OTP 29 JIT VM (16-core schedulers, standalone or disterl cluster)
                         ├── runtime/erl/core/  (lock-free ETS/atomics runtime, JS semantics, OTP/gen_server bridge)
                         ├── runtime/erl/node/  (tsbeam_node_registry + 20 Node.js v24.22.3 stdlib modules)
                         └── runtime/nif/       (tsbeam_nif.so: C/AVX2/OpenSSL/libdeflate/libsqlite3/mutbuf NIFs)
```

See [docs/ABI.md](docs/ABI.md) for the complete OTP 29 ABI, value representation, calling convention (`fn.length`), CJS `require`/cache protocol, exception protocol, async/generator coroutine protocol, `otp:tsbeam_gen_server`, `disterl` CLI flags, and runtime function contract.

---

## Performance Architecture

`tsbeam` is engineered end-to-end across compiler, runtime, and native NIF layers to exploit Erlang/OTP 29's JIT and multi-core preemptive schedulers:

- **Native C/SIMD NIF Layer (`runtime/nif/tsbeam_nif.c`)**: Compiled automatically by `tsbeam` via `runtime/nif/build_nif.sh` (`-O3 -march=native`) with dirty-CPU and dirty-IO scheduler support and clean Erlang fallbacks (`tsbeam_nif:is_loaded/0`):
  - **POSIX `fs` NIFs**: Direct `open`/`fstat`/`read`/`write`/`stat`/`lstat`/`access` syscalls bypassing Erlang's single-process `file_server_2`.
  - **AVX2/SIMD `Buffer` & `mutbuf` NIFs**: Mutable native byte buffers (`mutbuf`), vectorized hex/base64/swap/fill/compare/concat/`memmem` `indexOf`.
  - **OpenSSL `libcrypto` & `libdeflate`/`zlib` NIFs**: Dirty-CPU parallel `pbkdf2`, `sha256`, `hmac`, `aes-256-gcm`, `gzip`/`gunzip`, `deflate`/`inflate`.
  - **Native `libsqlite3` NIFs**: Prepared statement caching and zero-copy primitive parameter binding for `node:sqlite`.
  - **Fast C `path`, `url`, `querystring`, and `util` helpers**: Exact Node.js v24.22.3 semantics without per-character Erlang list overhead.
- **Compiler & BEAM JIT Fast Paths**:
  - **Immutable capture unboxing (`tsbeam-frontend`)**: Read-only captured closure variables are passed directly in the `EnvTuple` rather than allocating mutable ETS heap cells.
  - **Inline BEAM JIT guards (`tsbeam-codegen`)**: Emits inline `is_integer` arithmetic/comparison fast paths, direct boolean branch instructions, and zero-overhead BIF calls directly to OTP 29's x86-64/ARM64 JIT.
- **Lock-Free 16-Core Runtime (`runtime/erl/core/` & `runtime/erl/node/`)**:
  - Public ETS tables configured with `{read_concurrency, true}`, `{write_concurrency, auto}`, and `{decentralized_counters, true}`, paired with `persistent_term` hot-constant caches and `atomics`-backed event loop & promise state (eliminating single-`gen_server` serialization bottlenecks).
  - Shared prototype method tables for `IncomingMessage`, `ServerResponse`, `Socket`, `Hash`/`Hmac`/`Cipher`, `URL`/`URLSearchParams`, `Stats`/`Dirent`, and streams; parallel 16-core HTTP/1.1 Keep-Alive request/response handling; ultra-lightweight BEAM-process `node:worker_threads`.

---

## Benchmarks (`tsbeam` vs Bun 1.4.4 & Node.js v24.22.3)

All 15 scripts in `benchmarks/01-*.mjs`..`15-*.mjs` use **100% unmodified standard Node.js (`node:*`) APIs** (zero `otp:*` shortcuts), run identically across **Bun 1.4.4**, **Node.js v24.22.3**, and **`tsbeam`** (Erlang/OTP 29 JIT, 16 cores, `+P 1048576 +SDio 32`, `tsbeam_nif:is_loaded()=true`), and verify **byte-for-byte identical checksums**.

Official median-of-3 results (`BENCH_RUNS=3 bash benchmarks/run_bench.sh`):

| Benchmark | Bun 1.4.4 (ms) | Node 24.22 (ms) | tsbeam Baseline (ms) | tsbeam Final (ms) | Gain vs Base | vs Bun 1.4.4 | vs Node 24.22 | Checksum |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `01-worker-spawn` (64 Workers) | 119.89 | 204.77 | 84.68 | **4.66** | **18.2x** | **25.73x FASTER** | **43.9x FASTER** | MATCH (`69a8b9af`) |
| `14-worker-fanout-512` (512 Workers) | 1012.81 | 1355.81 | — | **33.57** | — | **30.17x FASTER** | **40.4x FASTER** | MATCH (`5b0511fb`) |
| `15-worker-fanout-1024` (1024 Workers) | 1986.81 | 3080.70 | — | **73.33** | — | **27.09x FASTER** | **42.0x FASTER** | MATCH (`47dfbb47`) |
| `04-zlib-parallel` (64×64KB + 32 sync) | 19.51 | 22.34 | 21.84 | **15.98** | 1.37x | **1.22x FASTER** | **1.40x FASTER** | MATCH (`8a793d7c`) |
| `06-http-concurrent` (640 live JSON req) | 54.43 | 93.55 | 335.91 | **49.36** | **6.81x** | **1.10x FASTER** | **1.90x FASTER** | MATCH (`472fc040`) |
| `07-net-tcp-concurrent` (32×64KB echo) | 13.83 | 13.81 | 24.73 | **23.90** | — | 0.58x | 0.58x | MATCH (`526902d0`) |
| `13-sqlite` (4,400 SQL ops) | 13.87 | 15.06 | 7347.00 | **26.77** | **274.4x** | 0.52x | 0.56x | MATCH (`92d64f47`) |
| `02-worker-messaging` (50k msgs) | 44.01 | 88.49 | 138.25 | **95.37** | 1.45x | 0.46x | 0.93x | MATCH (`ff33a020`) |
| `10-path-url-qs` (20k ops) | 9.19 | 13.62 | 174.83 | **68.79** | **2.54x** | 0.13x | 0.20x | MATCH (`5d4851c4`) |
| `12-json-util` (30k ops) | 13.45 | 15.99 | 525.08 | **133.12** | **3.94x** | 0.10x | 0.12x | MATCH (`48c8f64b`) |
| `09-buffer-ops` (50k ops) | 5.66 | 9.59 | 279.68 | **60.71** | **4.61x** | 0.09x | 0.16x | MATCH (`234e833c`) |
| `03-crypto-parallel` (64 PBKDF2 + 6k) | 12.68 | 43.54 | 434.61 | **146.75** | **2.96x** | 0.09x | 0.30x | MATCH (`c015cd15cb85efa1`) |
| `05-fs-concurrent` (2,304 ops) | 3.49 | 38.06 | 172.34 | **53.85** | **3.20x** | 0.06x | 0.71x | MATCH (`c78ebbbc`) |
| `11-events-streams` (100k + 16MB) | 8.31 | 9.39 | 289.54 | **190.58** | 1.52x | 0.04x | 0.05x | MATCH (`28cd82e0`) |
| `08-timers-async-fanout` (4k ALS) | 3.57 | 10.97 | 1136.41 | **79.39** | **14.3x** | 0.04x | 0.14x | MATCH (`071067c0`) |

- **Geometric mean vs Bun 1.4.4**: **`0.52x`** across all 15 benchmarks (up **17.3x** from `0.03x` baseline).
- **Wall-to-wall wins (including full BEAM VM boot!)**: `14-worker-fanout-512` runs in **189ms vs Bun's 1,084ms (5.7x wall speedup)** and `15-worker-fanout-1024` runs in **232ms vs Bun's 2,068ms (8.9x wall speedup)**.
- **Stress verified**: 10/10 pass on `14-worker-fanout-512` and 10/10 pass on `15-worker-fanout-1024`.

Run the benchmark suite yourself:

```bash
BENCH_RUNS=3 bash benchmarks/run_bench.sh
```

---

## Workspace Layout

| Path | Description |
|---|---|
| `crates/tsbeam-ir` | Shared Intermediate Representation, validation, and deterministic module atom naming |
| `crates/tsbeam-beam` | Pure-Rust Erlang/OTP 29 BEAM bytecode assembler, ETF literal encoder, and `.beam` writer |
| `crates/tsbeam-frontend` | OXC-based TypeScript/JavaScript/`node_modules` project loader, resolver, and IR lowerer |
| `crates/tsbeam-codegen` | `tsbeam-ir` → `tsbeam-beam` bytecode compiler with BEAM JIT inline fast paths |
| `crates/tsbeam-cli` | `tsbeam` CLI binary (`build`, `run`, `check`, `test`, `disasm`, `gen-otp-types`) |
| `runtime/erl/core` | Core Erlang/OTP JS runtime, lock-free ETS/atomics heap, async/generator coroutines, OTP/`gen_server`/`.erl` bridge |
| `runtime/erl/node` | Full Node.js v24.22.3 standard library implemented on Erlang/OTP 29 |
| `runtime/nif` | Native C/AVX2/OpenSSL/`libdeflate`/`libsqlite3`/`mutbuf` Erlang NIF (`tsbeam_nif.c`, `tsbeam_nif.erl`, `build_nif.sh`, EUnit tests) |
| `docs/ABI.md` | Authoritative ABI & runtime signature contract |
| `examples/` | 6 end-to-end proof projects (TypeScript language, Node.js stdlib, `otp:*`, `.erl` externs, real npm Express API, two-node TS `gen_server` + `disterl`) |
| `benchmarks/` | 15 unmodified Node.js stdlib benchmarks + `run_bench.sh` harness vs Bun 1.4.4 & Node.js v24.22.3 |
| `tests/e2e/` | Automated E2E proof suite (`run_all.sh`) and `.beam` validator (`verify_beam.escript`) |
| `tests/node-compat/` | 20-suite differential Node.js v24.22.3 compatibility suite (`run_compat.sh`) |
| `tests/node-upstream/` | 122 unmodified official `nodejs/node` v24.22.3 upstream test files (`run_upstream.sh`) |

---

## Building `tsbeam`

Prerequisites: Rust toolchain (`cargo`, `rustc`), Erlang/OTP 29 (`erl`, `erlc` in `PATH`), and a C compiler (`cc`/`gcc`) for building the optional native NIF accelerator (`tsbeam_nif.so`). Node.js (`node`, `npm`) is only needed for installing npm dependencies (e.g. `examples/express-api`) or running differential Node.js parity tests / benchmarks.

```bash
cargo build --release --workspace
bash runtime/nif/build_nif.sh
```

---

## CLI Usage

```bash
# Build a TypeScript/JavaScript/npm project into genuine .beam bytecode files
tsbeam build <entry-or-dir> [-o <out-dir>] [--tsconfig <path>] [--extern-dir <dir>] [--no-runtime]

# Compile and run a TypeScript/JavaScript entrypoint directly on Erlang/OTP 29
# Supports Distributed Erlang (disterl) node flags!
tsbeam run <entry-or-dir> [--tsconfig <path>] [--extern-dir <dir>] [-o <out-dir>] \
  [--sname <short-name> | --name <long-name>] [--cookie <cookie>] [--erl-arg <arg>]... \
  [-- <script-args>...]

# Parse and validate a TypeScript/JavaScript project with OXC (no codegen)
tsbeam check <entry-or-dir> [--tsconfig <path>]

# Discover and run TypeScript/JavaScript tests on OTP 29 BEAM (node --test compatible)
tsbeam test [paths...] [--tsconfig <path>] [--extern-dir <dir>] [-f|--filter <substr>] [--bail]

# Disassemble an emitted .beam file via OTP beam_disasm:file/1
tsbeam disasm <file.beam>

# Generate TypeScript ambient declarations (declare module "otp:*") for all installed OTP libraries
tsbeam gen-otp-types [-o <out-dir>]
```

---

## Examples

Run any of the 6 included real-world proof projects with `tsbeam`:

1. **Full TypeScript Language & Multi-File Project** (`examples/ts-full-project/`):
   ```bash
   cargo run --release --bin tsbeam -- run examples/ts-full-project/src/index.ts
   ```
2. **Node.js Standard Library on BEAM** (`examples/node-stdlib-demo/`):
   ```bash
   cargo run --release --bin tsbeam -- run examples/node-stdlib-demo/src/index.ts
   ```
3. **Erlang/OTP `"otp:<module>"` Bindings** (`examples/otp-bindings-demo/`):
   ```bash
   cargo run --release --bin tsbeam -- run examples/otp-bindings-demo/src/index.ts
   ```
4. **Custom `.erl` Externs & OTP `gen_server` from TypeScript** (`examples/erl-extern-demo/`):
   ```bash
   cargo run --release --bin tsbeam -- run examples/erl-extern-demo/src/index.ts
   ```
5. **Real `npm` Express REST API (`express@4.21.2`, 147 compiled `.beam` modules)** (`examples/express-api/`):
   ```bash
   (cd examples/express-api && npm ci)   # if node_modules/ not already installed
   cargo run --release --bin tsbeam -- run examples/express-api/src/index.ts
   ```
6. **Two-Node TypeScript OTP `gen_server` + Distributed Erlang (`disterl`)** (`examples/gen-server-disterl/`):
   ```bash
   epmd -daemon
   # Terminal 1 — Node A (starts TypeScript OTP gen_server registered as 'counter_srv'):
   cargo run --release --bin tsbeam -- run --sname ts_server --cookie tsbeam_cluster examples/gen-server-disterl/src/server.ts
   # Terminal 2 — Node B (connects over disterl, sends gen_server:call/cast & rpc:call):
   cargo run --release --bin tsbeam -- run --sname ts_client --cookie tsbeam_cluster examples/gen-server-disterl/src/client.ts -- ts_server@$(hostname -s)
   ```

---

## Testing & Verification

1. **Rust workspace unit & integration tests**:
   ```bash
   cargo test --workspace
   ```
2. **Native NIF build & EUnit tests**:
   ```bash
   bash runtime/nif/build_nif.sh
   erl -noshell -pa runtime/nif -eval 'case eunit:test(tsbeam_nif_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
   ```
3. **Complete E2E proof suite** (Rust tests, Erlang EUnit tests with `erlc -Wall`, pure-Rust `.beam` emission verified with `erlc` absent from `PATH`, OTP 29 `beam_validator`/`beam_disasm`, all 6 proof projects including Express 147 `.beam` modules and two-node `gen_server` + `disterl`, `gen-otp-types`, and negative error tests):
   ```bash
   bash tests/e2e/run_all.sh
   ```
4. **Differential Node.js v24.22.3 compatibility suite** (20/20 suites verified identically against both real `node` and `tsbeam`):
   ```bash
   bash tests/node-compat/run_compat.sh
   ```
5. **Official unmodified `nodejs/node` v24.22.3 upstream test suite** (122/122 unmodified upstream tests passing on `tsbeam`):
   ```bash
   bash tests/node-upstream/run_upstream.sh --jobs 8 --timeout 20
   ```
6. **`tsbeam test` (`node --test` compatible test runner)**:
   ```bash
   target/release/tsbeam test tests/node-compat/17-node-test-runner.mjs
   ```
7. **Node.js stdlib benchmarks vs Bun 1.4.4 & Node.js v24.22.3** (15/15 benchmarks, byte-for-byte checksum verified):
   ```bash
   BENCH_RUNS=3 bash benchmarks/run_bench.sh
   ```
