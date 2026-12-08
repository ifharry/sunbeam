# `tsbeam` — TypeScript to Erlang/BEAM Bytecode Compiler

`tsbeam` compiles full TypeScript and JavaScript projects directly to genuine Erlang/OTP 29 `.beam` bytecode in Rust using `oxc`, with:
- **Pure-Rust BEAM bytecode emission** (`tsbeam-beam`) — no `erlc` required for `.ts`/`.tsx`/`.js` files.
- **Full TypeScript & JavaScript support** (`tsbeam-frontend`) — parsed via `oxc` (`.ts`, `.tsx`, `.mts`, `.cts`, `.js`, `.jsx`, `.mjs`, `.cjs`, `tsconfig.json`, `package.json`, ESM + CJS).
- **Full Node.js standard library** (`runtime/erl/node/`) — backed by Erlang/OTP 29 primitives.
- **Dynamic `"otp:<module>"` bindings** (`runtime/erl/core/tsbeam_otp.erl`) — direct interop with all Erlang/OTP libraries + `tsbeam gen-otp-types` `.d.ts` generation.
- **`.erl` extern support** — import `.erl` files directly from TypeScript (`import * as mod from "./mod.erl"`).

## Workspace Layout

- `crates/tsbeam-ir` — Shared Intermediate Representation & ABI helpers
- `crates/tsbeam-beam` — Pure-Rust OTP 29 BEAM assembler & `.beam` binary writer
- `crates/tsbeam-frontend` — OXC-based TypeScript/JavaScript parser, resolver, and IR lowerer
- `crates/tsbeam-codegen` — `tsbeam-ir` -> BEAM bytecode compiler
- `crates/tsbeam-cli` — `tsbeam` CLI (`build`, `run`, `check`, `disasm`, `gen-otp-types`)
- `runtime/erl/core` — Core Erlang/OTP JS runtime, ETS heap, async/generator coroutines, OTP/extern bridge
- `runtime/erl/node` — Node.js standard library on Erlang/OTP 29
- `docs/ABI.md` — Authoritative ABI & runtime function contract
- `examples/` & `tests/e2e/` — End-to-end proof projects and automated test suite

## CLI Usage

```bash
tsbeam build <entry-or-dir> [-o <outdir>] [--tsconfig <path>] [--extern-dir <dir>]
tsbeam run <entry.ts> [-- <script-args>...]
tsbeam check <entry-or-dir>
tsbeam disasm <file.beam>
tsbeam gen-otp-types [-o <outdir>]
```
