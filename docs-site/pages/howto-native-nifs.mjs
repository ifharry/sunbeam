import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-native-nifs",
  title: "Write and Load Native C/Rust NIFs",
  group: "How-To Guides",
  description:
    "Practical OTP 29 NIF guide: erl_nif.h, Erlang -on_load stub modules, dirty-CPU and dirty-IO scheduler flags, GC-managed resource objects, building shared libraries, calling from TypeScript, and Rustler safety notes.",
  body: `
<p>
  A NIF (Native Implemented Function) is a C or Rust function compiled into a shared library and
  loaded directly into the BEAM VM address space. <code>sunbeam</code> itself uses an OTP 29 C NIF
  (<code>runtime/nif/sunbeam_nif.c</code>) for OpenSSL crypto, zlib compression, POSIX filesystem
  calls, and SQLite.
</p>
<p>
  This guide shows how to write, compile, and call your own OTP 29 NIF from TypeScript using an
  Erlang stub module.
</p>

${h2("1. Locate erl_nif.h on OTP 29")}
<p>
  Every Erlang/OTP installation ships <code>erl_nif.h</code> under
  <code>&lt;code:root_dir()&gt;/usr/include</code>. Ask <code>erl</code> for the exact path rather
  than hardcoding it in build scripts:
</p>

${codeBlock(
`ERL_INCLUDE_DIR=$(erl -noshell -eval 'io:format("~s", [filename:join([code:root_dir(), "usr", "include"])]), halt().')
ls "$ERL_INCLUDE_DIR/erl_nif.h"`,
  "bash"
)}

<p>Project layout for this guide:</p>

${codeBlock(
`nif-demo/
├── native/
│   ├── fast_hash.c          # C NIF implementation
│   └── build_nif.sh         # Compiles native/fast_hash_nif.so
└── src/
    ├── fast_hash_nif.erl    # Erlang -on_load stub
    └── index.ts             # TypeScript caller`,
  "text"
)}

${h2("2. Write the C NIF with dirty schedulers and resource objects")}
<p>
  Create <code>native/fast_hash.c</code>. This example demonstrates three essential OTP 29 NIF
  patterns:
</p>
<ol>
  <li>A fast normal NIF (<code>fnv1a/1</code>) that completes in microseconds on a regular BEAM scheduler.</li>
  <li>A CPU-intensive NIF (<code>heavy_mix/2</code>) flagged with <code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code> so it never starves normal BEAM schedulers.</li>
  <li>A stateful native <strong>resource object</strong> (<code>new_acc/0</code>, <code>acc_update/2</code>, <code>acc_digest/1</code>) allocated with <code>enif_open_resource_type</code> so the BEAM garbage collector frees the C struct automatically when no Erlang or TypeScript reference remains.</li>
</ol>

${codeBlock(
`#include <erl_nif.h>
#include <stdint.h>
#include <string.h>

/* GC-managed native resource for incremental hashing */
typedef struct {
    uint64_t state;
    uint64_t bytes_seen;
} HashAcc;

static ErlNifResourceType *ACC_RES_TYPE = NULL;

static void acc_destructor(ErlNifEnv *env, void *obj) {
    (void)env;
    HashAcc *acc = (HashAcc *)obj;
    /* Release any nested heap allocations here; BEAM frees \`acc\` itself */
    acc->state = 0;
}

static int on_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    ACC_RES_TYPE = enif_open_resource_type(
        env,
        NULL,
        "fast_hash_acc",
        acc_destructor,
        ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER,
        NULL
    );
    return ACC_RES_TYPE == NULL ? -1 : 0;
}

static uint64_t fnv1a_step(uint64_t h, const unsigned char *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)data[i];
        h *= 1099511628211ULL;
    }
    return h;
}

/* Regular fast NIF: must finish well under 1 millisecond */
static ERL_NIF_TERM nif_fnv1a(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    if (argc != 1 || !enif_inspect_binary(env, argv[0], &bin)) {
        return enif_make_badarg(env);
    }
    uint64_t h = fnv1a_step(14695981039346656037ULL, bin.data, bin.size);
    return enif_make_uint64(env, h);
}

/* Dirty-CPU NIF: safe to run for tens of milliseconds without blocking schedulers */
static ERL_NIF_TERM nif_heavy_mix(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    unsigned int rounds = 0;
    if (argc != 2 ||
        !enif_inspect_binary(env, argv[0], &bin) ||
        !enif_get_uint(env, argv[1], &rounds)) {
        return enif_make_badarg(env);
    }
    uint64_t h = 14695981039346656037ULL;
    for (unsigned int r = 0; r < rounds; r++) {
        h = fnv1a_step(h, bin.data, bin.size);
    }
    return enif_make_uint64(env, h);
}

static ERL_NIF_TERM nif_new_acc(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    HashAcc *acc = enif_alloc_resource(ACC_RES_TYPE, sizeof(HashAcc));
    if (!acc) return enif_make_badarg(env);
    acc->state = 14695981039346656037ULL;
    acc->bytes_seen = 0;
    ERL_NIF_TERM term = enif_make_resource(env, acc);
    /* Transfer ownership exclusively to the BEAM GC term */
    enif_release_resource(acc);
    return term;
}

static ERL_NIF_TERM nif_acc_update(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    HashAcc *acc = NULL;
    ErlNifBinary bin;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ACC_RES_TYPE, (void **)&acc) ||
        !enif_inspect_binary(env, argv[1], &bin)) {
        return enif_make_badarg(env);
    }
    acc->state = fnv1a_step(acc->state, bin.data, bin.size);
    acc->bytes_seen += bin.size;
    return enif_make_uint64(env, acc->bytes_seen);
}

static ERL_NIF_TERM nif_acc_digest(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    HashAcc *acc = NULL;
    if (argc != 1 || !enif_get_resource(env, argv[0], ACC_RES_TYPE, (void **)&acc)) {
        return enif_make_badarg(env);
    }
    return enif_make_uint64(env, acc->state);
}

static ErlNifFunc nif_funcs[] = {
    {"fnv1a",      1, nif_fnv1a,      0},
    {"heavy_mix",  2, nif_heavy_mix,  ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"new_acc",    0, nif_new_acc,    0},
    {"acc_update", 2, nif_acc_update, 0},
    {"acc_digest", 1, nif_acc_digest, 0}
};

/* First argument MUST match the Erlang -module(...) name */
ERL_NIF_INIT(fast_hash_nif, nif_funcs, on_load, NULL, NULL, NULL)`,
  "c"
)}

${h3("Choosing the right scheduler flag")}
${table(
  ["Flag", "When to use it"],
  [
    ["<code>0</code> (normal scheduler)", "Work guaranteed to finish well under 1 ms (small buffers, hash steps, quick parsers)."],
    ["<code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code>", "CPU-heavy computation lasting > 1 ms (large compression, cryptography, image processing, SIMD loops)."],
    ["<code>ERL_NIF_DIRTY_JOB_IO_BOUND</code>", "Blocking OS calls (POSIX file I/O, SQLite queries, blocking C client libraries)."],
  ]
)}

${h2("3. Write the Erlang -on_load stub module")}
<p>
  Create <code>src/fast_hash_nif.erl</code>. The <code>-on_load(init/0)</code> directive runs
  <code>erlang:load_nif/2</code> automatically when the module is first loaded. Each exported
  function defines a stub body calling <code>erlang:nif_error(nif_not_loaded)</code> which is
  replaced by the C implementation once the library loads:
</p>

${codeBlock(
`-module(fast_hash_nif).
-on_load(init/0).

-export([
    fnv1a/1,
    heavy_mix/2,
    new_acc/0,
    acc_update/2,
    acc_digest/1
]).

init() ->
    %% Look for native/fast_hash_nif.so relative to the project root,
    %% or next to this compiled .beam file in a release bundle.
    SoBase = case os:getenv("FAST_HASH_NIF_PATH") of
        false ->
            BeamDir = filename:dirname(code:which(?MODULE)),
            Candidate = filename:join(BeamDir, "fast_hash_nif"),
            case filelib:is_file(Candidate ++ ".so") of
                true -> Candidate;
                false -> filename:join(["native", "fast_hash_nif"])
            end;
        EnvPath ->
            EnvPath
    end,
    erlang:load_nif(SoBase, 0).

fnv1a(_Bin) -> erlang:nif_error(nif_not_loaded).
heavy_mix(_Bin, _Rounds) -> erlang:nif_error(nif_not_loaded).
new_acc() -> erlang:nif_error(nif_not_loaded).
acc_update(_Acc, _Bin) -> erlang:nif_error(nif_not_loaded).
acc_digest(_Acc) -> erlang:nif_error(nif_not_loaded).`,
  "erl"
)}

<p>
  Note that <code>erlang:load_nif/2</code> takes the shared library path <em>without</em> the
  <code>.so</code> extension—OTP appends <code>.so</code> automatically on both Linux and macOS (and
  <code>.dll</code> on Windows).
</p>

${h2("4. Build the shared library")}
<p>
  Create <code>native/build_nif.sh</code> to compile <code>fast_hash.c</code> on Linux or macOS:
</p>

${codeBlock(
`#!/usr/bin/env bash
set -euo pipefail

ERL_INCLUDE_DIR="$(erl -noshell -eval 'io:format("~s", [filename:join([code:root_dir(), "usr", "include"])]), halt().')"
mkdir -p native

if [[ "$(uname -s)" == "Darwin" ]]; then
  cc -O3 -fPIC -dynamiclib -undefined dynamic_lookup \\
    -I"$ERL_INCLUDE_DIR" \\
    native/fast_hash.c -o native/fast_hash_nif.so
else
  cc -O3 -fPIC -shared \\
    -I"$ERL_INCLUDE_DIR" \\
    native/fast_hash.c -o native/fast_hash_nif.so
fi

echo "Built native/fast_hash_nif.so"`,
  "bash"
)}

<p>Make it executable and build the NIF:</p>

${codeBlock(
`chmod +x native/build_nif.sh
./native/build_nif.sh`,
  "bash"
)}

${h2("5. Call the NIF from TypeScript")}
<p>
  Import <code>./fast_hash_nif.erl</code> directly in <code>src/index.ts</code>. Because
  <code>fnv1a/1</code> returns a 64-bit unsigned integer, you can call it with a string or
  <code>Buffer</code> and inspect the result immediately:
</p>

${codeBlock(
`import * as fastHash from "./fast_hash_nif.erl";

// Fast normal NIF call
console.log("fnv1a:", fastHash.fnv1a("sunbeam"));

// Dirty-CPU NIF call (safe under concurrent HTTP traffic)
console.log("heavy_mix:", fastHash.heavy_mix(Buffer.from("payload"), 50_000));

// Stateful GC-managed resource object
const acc = fastHash.new_acc();
fastHash.acc_update(acc, "hello ");
const seen = fastHash.acc_update(acc, "beam");
console.log("bytes:", seen, "digest:", fastHash.acc_digest(acc));`,
  "ts"
)}

<p>Run it:</p>

${codeBlock(
`sb src/index.ts`,
  "bash"
)}

<p>
  When packaging with <code>sb bundle</code>, copy <code>native/fast_hash_nif.so</code> into
  <code>dist/ebin/</code> so the <code>init/0</code> fallback finds it next to
  <code>fast_hash_nif.beam</code> inside the self-contained release directory:
</p>

${codeBlock(
`sb bundle src/index.ts -o dist --name nif-demo
cp native/fast_hash_nif.so dist/ebin/
./dist/nif-demo`,
  "bash"
)}

${h2("6. Writing NIFs in Rust with Rustler")}
<p>
  If you prefer Rust over C for memory safety and Cargo dependencies,
  <strong>Rustler</strong> generates the <code>ERL_NIF_INIT</code> glue, validates argument types,
  and wraps Rust structs as BEAM resource objects automatically:
</p>

${codeBlock(
`use rustler::{Binary, NifResult};

#[rustler::nif(schedule = "DirtyCpu")]
fn heavy_mix(data: Binary, rounds: u32) -> NifResult<u64> {
    let mut h: u64 = 14695981039346656037;
    for _ in 0..rounds {
        for &b in data.as_slice() {
            h ^= b as u64;
            h = h.wrapping_mul(1099511628211);
        }
    }
    Ok(h)
}

rustler::init!("fast_hash_nif");`,
  "rust"
)}

<p>
  Compile with <code>cargo build --release</code> (crate type <code>["cdylib"]</code>) and copy
  <code>target/release/libfast_hash_nif.so</code> (or <code>.dylib</code> renamed to
  <code>.so</code> on macOS) to <code>native/fast_hash_nif.so</code>. Your Erlang stub and
  TypeScript import remain identical.
</p>

${admonition(
  "warning",
  "NIF safety and crash isolation trade-off",
  `<p>A NIF runs inside the BEAM OS process. A C segmentation fault, double free, or uncaught native abort crashes the <strong>entire BEAM VM</strong>, bypassing OTP supervisors completely. Keep NIFs small and pure, always mark long-running work with <code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code> or <code>ERL_NIF_DIRTY_JOB_IO_BOUND</code>, protect mutable resource fields with a mutex if shared across processes, and prefer pure Erlang or an OS subprocess (<code>node:child_process</code> / Erlang Port) when wrapping untrusted or crash-prone C libraries.</p>`
)}
`,
};
