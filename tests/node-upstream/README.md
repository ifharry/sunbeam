# Upstream Node.js Official Test Suite (`nodejs/node` `v24.22.3`)

This directory contains **122 unmodified official Node.js tests** (`test/parallel/test-*.js` and `test/es-module/test-*.mjs`) plus the official `test/common/` test harness and `LICENSE`, sourced verbatim from [`nodejs/node`](https://github.com/nodejs/node) at tag `v24.22.3` (matching local `/home/harry/.local/bin/node --version`).

## Scope & Rules

- Every test file under `test/` is **100% unmodified** from upstream `nodejs/node` `v24.22.3`.
- Excluded from selection are ONLY tests requiring V8/C++ internal bindings (`--expose-internals`, `internal/*`, `internalBinding`, `process.binding`), native C++ `.node` addons, Node CLI respawn flags (`// Flags:`), or external internet access.
- Subsystems covered (30):
  `assert`, `buffer`, `events`, `path`, `fs`, `url`/`whatwg-url`, `querystring`, `util`, `stream`, `crypto`, `zlib`, `http`, `net`, `dgram`, `dns`, `timers`, `os`, `process`, `child_process`, `string_decoder`, `console`, `async_hooks`/`async_local_storage`, `perf_hooks`, `diagnostics_channel`, `module`/`cjs`/`esm`, `vm`, `v8`, `worker_threads`/`MessageChannel`, `node:test`, and web globals (`fetch`, `webstreams`, `EventTarget`, `AbortController`, `TextEncoder`/`TextDecoder`, `atob`/`btoa`).

## Running

```bash
bash tests/node-upstream/run_upstream.sh
```

Options:
- `--node-only` — run baseline verification under Node.js only
- `--sunbeam-only` — run under `sunbeam run` on OTP 29 BEAM only
- `--filter <substr>` — run only tests whose relative path contains `<substr>`
- `--jobs <N>` — parallel workers (default: `8`)
- `--timeout <sec>` — per-test timeout in seconds (default: `20`)
- `--verbose` — print full failure output for every failing test
