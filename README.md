# `tsbeam` — TypeScript & Node.js to Erlang/BEAM Bytecode Compiler

`tsbeam` is a Rust compiler that parses full TypeScript, JavaScript, and `npm` (`node_modules`) projects with [`oxc`](https://oxc.rs) and emits genuine **Erlang/OTP 29 `.beam` bytecode** directly from Rust (without invoking `erlc` for `.ts`/`.tsx`/`.js`/`.mjs`/`.cjs` files), complete with:

- **Pure-Rust OTP 29 BEAM Bytecode Emitter (`tsbeam-beam`)**: Writes valid `FOR1`/`BEAM` binary files (`AtU8`, `Code`, `StrT`, `ImpT`, `ExpT`, `FunT`, `LitT`, `LocT`, `Line`) that pass OTP 29's `beam_validator` and `beam_disasm:file/1`.
- **Full TypeScript, JavaScript & `npm` (`node_modules`) Frontend (`tsbeam-frontend`)**: Powered by `oxc` (`oxc_parser`, `oxc_ast`, `oxc_resolver`, `oxc_semantic`, `oxc_transformer`) with `tsconfig.json` (JSONC, path aliases, `extends`), `package.json` (`main`/`exports`/`imports`/`type`), full `node_modules` CJS & ESM package resolution (including scoped packages, circular requires, `require.resolve`, `require.cache`, `__filename`/`__dirname`, optional `try { require(...) }` with `MODULE_NOT_FOUND`, and large `.json` modules such as `mime-db/db.json`), `.ts`/`.tsx`/`.mts`/`.cts`/`.js`/`.jsx`/`.mjs`/`.cjs`, `enum`/`const enum`, merged `namespace`, classes (`extends`/`super`/`#private`/getters/setters/parameter properties), closures with shared mutable cells, ES-spec `fn.length` formal arity, destructuring/spread, optional chaining, `try`/`catch`/`finally`, `async`/`await`, generators (`function*`/`yield`/`yield*`), and TSX/JSX.
- **Full Node.js v24.22.3 Standard Library (`runtime/erl/node/`)**: 21 Erlang/OTP 29 runtime modules covering 61 built-in specifiers (`node:*` and bare) plus Web/Node globals (`fs`, `fs/promises`, `path`, `os`, `process`, `buffer`, `events`, `stream`, `util`, `url`, `querystring`, `assert`, `timers`, `crypto`, `zlib`, `http`/`https`/`fetch`, `net`, `dgram`, `dns`, `tls`, `child_process`, `worker_threads`, `perf_hooks`, `async_hooks`, `vm`, `module`, `v8`, `diagnostics_channel`, `string_decoder`, `test`, `sqlite`, and more) — achieving **100% pass rate on both our 20-suite differential Node.js compat suite (`tests/node-compat/`) and 122 unmodified official `nodejs/node` v24.22.3 upstream tests (`tests/node-upstream/`)**, and running a real `npm install express@4.21.2` REST API (147 compiled `.beam` modules) live on BEAM.
- **Dynamic `"otp:<module>"` Bindings, TypeScript OTP `gen_server` & Distributed Erlang (`disterl`)**: Import any installed Erlang/OTP library (`"otp:lists"`, `"otp:ets"`, `"otp:gen_server"`, `"otp:net_adm"`, `"otp:rpc"`, `"otp:interop"`, etc.) with automatic JS ↔ Erlang term marshaling and JS closures passed directly as Erlang funs; implement genuine `-behaviour(gen_server)` processes in TypeScript via `"otp:tsbeam_gen_server"`; connect multi-node BEAM clusters with `--sname`/`--name`/`--cookie`/`--erl-arg`; and generate `.d.ts` ambient declarations for every installed OTP 29 module via `tsbeam gen-otp-types`.
- **`.erl` Extern Interop**: Import custom Erlang source files directly from TypeScript (`import * as kv from "./kv_server.erl"`). `tsbeam` compiles referenced `.erl` modules with `erlc` alongside emitted TypeScript `.beam` modules.

---

## Architecture

```text
TypeScript / JavaScript / npm (node_modules) Project (+ .erl externs)
        │
        ▼  crates/tsbeam-frontend  (OXC parser, tsconfig/package/node_modules resolver, CJS/ESM & closure lowering)
   tsbeam-ir                       (crates/tsbeam-ir — structured IR, require_map, JSON literals, module atoms)
        │
        ▼  crates/tsbeam-codegen   (register/Y-slot allocation, try/catch, make_fun3 closures, fn.length)
   tsbeam-beam                     (crates/tsbeam-beam — pure-Rust OTP 29 BEAM assembler & writer)
        │
        ▼
  *.beam bytecode  ──►  Erlang/OTP 29 VM (standalone or distributed Erlang cluster)
                         ├── runtime/erl/core/  (tsbeam_rt, tsbeam_js, tsbeam_builtins, tsbeam_otp, tsbeam_gen_server, tsbeam_event_loop)
                         └── runtime/erl/node/  (tsbeam_node_registry + 20 Node.js stdlib modules)
```

See [docs/ABI.md](docs/ABI.md) for the complete OTP 29 ABI, value representation, calling convention (`fn.length`), CJS `require`/cache protocol, exception protocol, async/generator coroutine protocol, `otp:tsbeam_gen_server`, `disterl` CLI flags, and runtime function contract.

---

## Workspace Layout

| Path | Description |
|---|---|
| `crates/tsbeam-ir` | Shared Intermediate Representation, validation, and deterministic module atom naming |
| `crates/tsbeam-beam` | Pure-Rust Erlang/OTP 29 BEAM bytecode assembler, ETF literal encoder, and `.beam` writer |
| `crates/tsbeam-frontend` | OXC-based TypeScript/JavaScript/`node_modules` project loader, resolver, and IR lowerer |
| `crates/tsbeam-codegen` | `tsbeam-ir` → `tsbeam-beam` bytecode compiler |
| `crates/tsbeam-cli` | `tsbeam` CLI binary (`build`, `run`, `check`, `test`, `disasm`, `gen-otp-types`) |
| `runtime/erl/core` | Core Erlang/OTP JS runtime, public-ETS heap, async/generator coroutines, OTP/`gen_server`/`.erl` bridge |
| `runtime/erl/node` | Full Node.js standard library implemented on Erlang/OTP 29 |
| `docs/ABI.md` | Authoritative ABI & runtime signature contract |
| `examples/` | 6 end-to-end proof projects (TypeScript language, Node.js stdlib, `otp:*`, `.erl` externs, real npm Express API, two-node TS `gen_server` + `disterl`) |
| `tests/e2e/` | Automated E2E proof suite (`run_all.sh`) and `.beam` validator (`verify_beam.escript`) |
| `tests/node-compat/` | 20-suite differential Node.js v24.22.3 compatibility suite (`run_compat.sh`) |
| `tests/node-upstream/` | 122 unmodified official `nodejs/node` v24.22.3 upstream test files (`run_upstream.sh`) |

---

## Building `tsbeam`

Prerequisites: Rust toolchain (`cargo`, `rustc`) and Erlang/OTP 29 (`erl`, `erlc` in `PATH`). Node.js (`node`, `npm`) is only needed for installing npm dependencies (e.g. `examples/express-api`) or running differential Node.js parity tests.

```bash
cargo build --workspace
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
   cargo run --bin tsbeam -- run examples/ts-full-project/src/index.ts
   ```
2. **Node.js Standard Library on BEAM** (`examples/node-stdlib-demo/`):
   ```bash
   cargo run --bin tsbeam -- run examples/node-stdlib-demo/src/index.ts
   ```
3. **Erlang/OTP `"otp:<module>"` Bindings** (`examples/otp-bindings-demo/`):
   ```bash
   cargo run --bin tsbeam -- run examples/otp-bindings-demo/src/index.ts
   ```
4. **Custom `.erl` Externs & OTP `gen_server` from TypeScript** (`examples/erl-extern-demo/`):
   ```bash
   cargo run --bin tsbeam -- run examples/erl-extern-demo/src/index.ts
   ```
5. **Real `npm` Express REST API (`express@4.21.2`, 147 compiled `.beam` modules)** (`examples/express-api/`):
   ```bash
   (cd examples/express-api && npm ci)   # if node_modules/ not already installed
   cargo run --bin tsbeam -- run examples/express-api/src/index.ts
   ```
6. **Two-Node TypeScript OTP `gen_server` + Distributed Erlang (`disterl`)** (`examples/gen-server-disterl/`):
   ```bash
   epmd -daemon
   # Terminal 1 — Node A (starts TypeScript OTP gen_server registered as 'counter_srv'):
   cargo run --bin tsbeam -- run --sname ts_server --cookie tsbeam_cluster examples/gen-server-disterl/src/server.ts
   # Terminal 2 — Node B (connects over disterl, sends gen_server:call/cast & rpc:call):
   cargo run --bin tsbeam -- run --sname ts_client --cookie tsbeam_cluster examples/gen-server-disterl/src/client.ts -- ts_server@$(hostname -s)
   ```

---

## Testing & Verification

1. **Rust workspace unit & integration tests**:
   ```bash
   cargo test --workspace
   ```
2. **Complete E2E proof suite** (Rust tests, Erlang EUnit tests with `erlc -Wall`, pure-Rust `.beam` emission verified with `erlc` absent from `PATH`, OTP 29 `beam_validator`/`beam_disasm`, all 6 proof projects including Express 147 `.beam` modules and two-node `gen_server` + `disterl`, `gen-otp-types`, and negative error tests):
   ```bash
   bash tests/e2e/run_all.sh
   ```
3. **Differential Node.js v24.22.3 compatibility suite** (20/20 suites verified identically against both real `node` and `tsbeam`):
   ```bash
   bash tests/node-compat/run_compat.sh
   ```
4. **Official unmodified `nodejs/node` v24.22.3 upstream test suite** (122/122 unmodified upstream tests passing on `tsbeam`):
   ```bash
   bash tests/node-upstream/run_upstream.sh --jobs 8 --timeout 20
   ```
5. **`tsbeam test` (`node --test` compatible test runner)**:
   ```bash
   cargo run --bin tsbeam -- test tests/node-compat/17-node-test-runner.mjs
   ```
