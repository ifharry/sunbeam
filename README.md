# `tsbeam` — TypeScript to Erlang/BEAM Bytecode Compiler

`tsbeam` is a Rust compiler that parses full TypeScript and JavaScript projects with [`oxc`](https://oxc.rs) and emits genuine **Erlang/OTP 29 `.beam` bytecode** directly from Rust (without invoking `erlc` for `.ts`/`.tsx`/`.js` files), complete with:

- **Pure-Rust OTP 29 BEAM Bytecode Emitter (`tsbeam-beam`)**: Writes valid `FOR1`/`BEAM` binary files (`AtU8`, `Code`, `StrT`, `ImpT`, `ExpT`, `FunT`, `LitT`, `LocT`, `Line`) that pass OTP 29's `beam_validator` and `beam_disasm:file/1`.
- **Full TypeScript & JavaScript Frontend (`tsbeam-frontend`)**: Powered by `oxc` (`oxc_parser`, `oxc_ast`, `oxc_resolver`, `oxc_semantic`, `oxc_transformer`) with `tsconfig.json` (JSONC, path aliases, `extends`), `package.json`, ESM + CommonJS, circular imports, `.ts`/`.tsx`/`.mts`/`.cts`/`.js`/`.jsx`/`.mjs`/`.cjs`, `enum`/`const enum`, merged `namespace`, classes (`extends`/`super`/`#private`/getters/setters/parameter properties), closures with shared mutable cells, destructuring/spread, optional chaining, `try`/`catch`/`finally`, `async`/`await`, generators (`function*`/`yield`/`yield*`), and TSX/JSX.
- **Full Node.js Standard Library (`runtime/erl/node/`)**: 21 Erlang/OTP 29 runtime modules covering 61 built-in specifiers (`node:*` and bare) plus Web/Node globals (`fs`, `fs/promises`, `path`, `os`, `process`, `buffer`, `events`, `stream`, `util`, `url`, `querystring`, `assert`, `timers`, `crypto`, `zlib`, `http`/`https`/`fetch`, `net`, `dgram`, `dns`, `tls`, `child_process`, `worker_threads`, `perf_hooks`, `async_hooks`, `vm`, `module`, `v8`, `diagnostics_channel`, `string_decoder`, `test`, `sqlite`, and more).
- **Dynamic `"otp:<module>"` Bindings (`runtime/erl/core/tsbeam_otp.erl`)**: Import any installed Erlang/OTP library (`import * as lists from "otp:lists"`, `"otp:ets"`, `"otp:gen_server"`, `"otp:interop"`, etc.) with automatic JS ↔ Erlang term marshaling and JS closures passed directly as Erlang funs — plus `tsbeam gen-otp-types` to generate TypeScript `.d.ts` declarations for every installed OTP module.
- **`.erl` Extern Interop**: Import custom Erlang source files directly from TypeScript (`import * as kv from "./kv_server.erl"`). `tsbeam` compiles referenced `.erl` modules with `erlc` alongside emitted TypeScript `.beam` modules.

---

## Architecture

```text
TypeScript / JavaScript Project (+ .erl externs)
        │
        ▼  crates/tsbeam-frontend  (OXC parser, tsconfig/package resolver, closure/scope lowering)
   tsbeam-ir                       (crates/tsbeam-ir — structured IR + deterministic module atoms)
        │
        ▼  crates/tsbeam-codegen   (register/Y-slot allocation, try/catch, make_fun3 closures)
   tsbeam-beam                     (crates/tsbeam-beam — pure-Rust OTP 29 BEAM assembler & writer)
        │
        ▼
  *.beam bytecode  ──►  Erlang/OTP 29 VM
                         ├── runtime/erl/core/  (tsbeam_rt, tsbeam_js, tsbeam_builtins, tsbeam_otp, tsbeam_event_loop)
                         └── runtime/erl/node/  (tsbeam_node_registry + 20 Node.js stdlib modules)
```

See [docs/ABI.md](docs/ABI.md) for the complete OTP 29 ABI, value representation, calling convention, exception protocol, async/generator coroutine protocol, and runtime function contract.

---

## Workspace Layout

| Path | Description |
|---|---|
| `crates/tsbeam-ir` | Shared Intermediate Representation, validation, and deterministic module atom naming |
| `crates/tsbeam-beam` | Pure-Rust Erlang/OTP 29 BEAM bytecode assembler, ETF literal encoder, and `.beam` writer |
| `crates/tsbeam-frontend` | OXC-based TypeScript/JavaScript project loader, resolver, and IR lowerer |
| `crates/tsbeam-codegen` | `tsbeam-ir` → `tsbeam-beam` bytecode compiler |
| `crates/tsbeam-cli` | `tsbeam` CLI binary (`build`, `run`, `check`, `disasm`, `gen-otp-types`) |
| `runtime/erl/core` | Core Erlang/OTP JS runtime, public-ETS heap, async/generator coroutines, OTP & `.erl` bridge |
| `runtime/erl/node` | Full Node.js standard library implemented on Erlang/OTP 29 |
| `docs/ABI.md` | Authoritative ABI & runtime signature contract |
| `examples/` | End-to-end proof projects (TypeScript language, Node.js stdlib, `otp:*`, `.erl` externs) |
| `tests/e2e/` | Automated end-to-end test suite (`run_all.sh`) and `.beam` validator (`verify_beam.escript`) |

---

## Building `tsbeam`

Prerequisites: Rust toolchain (`cargo`, `rustc`) and Erlang/OTP 29 (`erl`, `erlc` in `PATH`).

```bash
cargo build --workspace
```

---

## CLI Usage

```bash
# Build a TypeScript/JavaScript project into genuine .beam bytecode files
tsbeam build <entry-or-dir> [-o <out-dir>] [--tsconfig <path>] [--extern-dir <dir>] [--no-runtime]

# Compile and run a TypeScript/JavaScript entrypoint directly on Erlang/OTP 29
tsbeam run <entry-or-dir> [--tsconfig <path>] [--extern-dir <dir>] [-o <out-dir>] [-- <script-args>...]

# Parse and validate a TypeScript/JavaScript project with OXC (no codegen)
tsbeam check <entry-or-dir> [--tsconfig <path>]

# Disassemble an emitted .beam file via OTP beam_disasm:file/1
tsbeam disasm <file.beam>

# Generate TypeScript ambient declarations (declare module "otp:*") for all installed OTP libraries
tsbeam gen-otp-types [-o <out-dir>]
```

---

## Examples

Run any of the 4 included proof projects directly with `tsbeam run`:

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

---

## Testing & Verification

Run all Rust unit tests across the workspace:

```bash
cargo test --workspace
```

Run the complete end-to-end verification suite (Rust tests, Erlang EUnit tests with `erlc -Wall`, pure-Rust `.beam` emission verified with `erlc` removed from `PATH`, OTP 29 `beam_validator`/`beam_disasm` verification, all 4 example proof projects, `tsbeam gen-otp-types`, and negative error tests):

```bash
bash tests/e2e/run_all.sh
```
