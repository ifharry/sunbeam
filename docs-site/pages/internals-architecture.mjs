import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-architecture",
  title: "Architecture Overview",
  group: "Internals",
  description:
    "End-to-end sunbeam compilation pipeline, Rust workspace crate map, Erlang/C runtime layers, deterministic module ABI, and portable runtime discovery.",
  body: `
<p>
  This chapter describes how <code>sunbeam</code> (<code>sb</code>) compiles TypeScript, JavaScript,
  and <code>npm</code> packages directly to Erlang/OTP 29 <code>.beam</code> bytecode and executes
  them on the BEAM virtual machine. Unlike source-to-source transpilers that emit Erlang text and
  shell out to <code>erlc</code> for user code, <code>sunbeam</code> generates binary BEAM modules
  directly in Rust while compiling only the runtime library and explicit <code>.erl</code> externs
  with <code>erlc</code>.
</p>

${h2("End-to-end compilation pipeline")}
<p>
  Every <code>sb run</code>, <code>sb build</code>, <code>sb bundle</code>, and <code>sb reload</code>
  invocation drives the same five-stage pipeline:
</p>

${codeBlock(
`TypeScript / JavaScript / JSON / .erl sources
  │
  ▼  Stage 1: Frontend (crates/sunbeam-frontend)
  │  oxc_parser -> oxc_semantic -> oxc_transformer (strip TS / lower JSX)
  │  oxc_resolver (tsconfig.json + package.json + otp:/erl:/node:/sunbeam)
  │  Scope analysis, capture unboxing, mutable cell promotion fixpoint
  ▼
IrProject { entry_module, modules: [IrModule], erl_externs: [ErlExternFile] }
  │  (validated by sunbeam_ir::validate_module)
  │
  ▼  Stage 2: Codegen (crates/sunbeam-codegen)
  │  Linear Y-slot & X-register allocation, uniform 3-arity JS function ABI,
  │  inline BEAM JIT fast paths (integer arithmetic, bitwise, comparisons,
  │  Math, atomic cell increment, call0..3 / call_method0..3)
  ▼
BeamModuleBuilder (crates/sunbeam-beam)
  │
  ▼  Stage 3: Pure-Rust BEAM Emitter (crates/sunbeam-beam)
  │  IFF FOR1/BEAM container: AtU8, Code, StrT, ImpT, ExpT, FunT, LitT, LocT, Line
  │  Compact term encoding, ETF + zlib literals, OTP 29 beam_validator invariants
  ▼
sunbeam$mod$<sanitized>_<fnv1a32_hex8>.beam
  │
  ▼  Stage 4: Runtime & Extern Compilation (crates/sunbeam-cli/src/erl.rs)
  │  Incremental erlc (core/, node/, beam/, *.erl externs) under advisory lock
  │  Optional native NIF copy or build (sunbeam_nif.so)
  ▼
Stage 5: Erlang/OTP 29 Execution
  erl -noshell +P 1048576 +SDio 32 -pa <ebin> -pa <rt_cache> \\
      -eval "sunbeam_rt:run_entry('<entry_module>')"`,
  "text"
)}

<p>
  For single-file scripts and project builds alike, <code>sunbeam-cli</code> passes
  <code>DEFAULT_ERL_VM_FLAGS</code> (<code>+P 1048576</code> to raise the process limit to one million
  and <code>+SDio 32</code> to size the dirty I/O scheduler pool) when launching <code>erl</code>.
  When distribution flags (<code>--sname</code> or <code>--name</code>) are supplied, the driver
  starts <code>epmd -daemon</code> before invoking <code>erl</code>.
</p>

${h2("Workspace crate map")}
<p>
  The Rust workspace (<code>Cargo.toml</code>, edition 2024) is split into five crates with a strict
  acyclic dependency graph so each layer can be tested independently:
</p>

${table(
  ["Crate", "Responsibility", "Key Dependencies / Outputs"],
  [
    [
      "<code>crates/sunbeam-ir</code>",
      "Shared intermediate representation (<code>IrProject</code>, <code>IrModule</code>, <code>IrFunction</code>, <code>IrStmt</code>, <code>IrExpr</code>), deterministic module naming, built-in specifier tables, and <code>validate_module/1</code>.",
      "<code>serde</code>, <code>thiserror</code>. Zero OXC or BEAM binary dependencies.",
    ],
    [
      "<code>crates/sunbeam-frontend</code>",
      "Transitive module graph discovery, <code>tsconfig.json</code> (JSONC + <code>extends</code>) and <code>package.json</code> loading, OXC parsing and TS/JSX stripping, lexical scope analysis, and IR lowering.",
      "<code>oxc_parser</code>, <code>oxc_semantic</code>, <code>oxc_transformer</code>, <code>oxc_resolver</code>, <code>sunbeam-ir</code>.",
    ],
    [
      "<code>crates/sunbeam-beam</code>",
      "Pure-Rust OTP 29 BEAM binary assembler: opcode definitions, compact term encoder, External Term Format (ETF) + zlib literal table, MD5 module checksum, and IFF chunk writer.",
      "<code>flate2</code>, <code>thiserror</code>. Produces loadable <code>.beam</code> byte vectors.",
    ],
    [
      "<code>crates/sunbeam-codegen</code>",
      "Translates validated <code>IrModule</code> graphs into <code>BeamModuleBuilder</code> instruction streams, allocating registers/Y-slots and emitting JIT-friendly fast paths.",
      "<code>sunbeam-ir</code>, <code>sunbeam-beam</code>.",
    ],
    [
      "<code>crates/sunbeam-cli</code>",
      "User-facing binaries (<code>sb</code>, <code>sunbeam</code>, <code>sunbeam</code>): subcommands <code>run</code>, <code>build</code>, <code>check</code>, <code>bundle</code>, <code>reload</code>, <code>dev</code>, <code>test</code>, <code>disasm</code>, <code>init</code>, <code>pkg</code>, and <code>otp-types</code>.",
      "<code>clap</code>, <code>sunbeam-frontend</code>, <code>sunbeam-codegen</code>, <code>erl</code>/<code>erlc</code> orchestration.",
    ],
  ]
)}

${h2("Runtime layer architecture")}
<p>
  Compiled TypeScript modules execute against four layered runtime directories under
  <code>runtime/</code>. Each layer compiles cleanly into standard OTP 29 <code>.beam</code> modules
  (plus one optional shared library):
</p>

${table(
  ["Layer", "Key Modules", "Role"],
  [
    [
      "<code>runtime/erl/core/</code>",
      "<code>sunbeam_rt</code>, <code>sunbeam_js</code>, <code>sunbeam_builtins</code>, <code>sunbeam_builtins_proto</code>, <code>sunbeam_otp</code>, <code>sunbeam_event_loop</code>",
      "VM bootstrap, CommonJS/ESM module cache, JS value representation, ETS object/array heap, ECMAScript prototypes, OTP/extern marshaling, lock-free event loop, promises, and generators.",
    ],
    [
      "<code>runtime/erl/beam/</code>",
      "<code>sunbeam_std_registry</code>, <code>sunbeam_std_gen_server</code>, <code>sunbeam_std_supervisor</code>, <code>sunbeam_std_agent_task</code>, <code>sunbeam_std_ets_reg</code>, <code>sunbeam_std_cluster</code>, <code>sunbeam_std_hot_reload</code>, <code>sunbeam_std_pubsub</code>, <code>sunbeam_std_cache</code>, <code>sunbeam_std_app</code>",
      "Typed BEAM/OTP standard library backing <code>\"sunbeam\"</code> and <code>\"sunbeam/*\"</code> (as well as legacy <code>\"sunbeam\"</code> aliases): GenServer, Supervisor, DynamicSupervisor, Agent, Task, ETS, Registry, Process, Cluster, PubSub, Cache, Application, and HotReload.",
    ],
    [
      "<code>runtime/erl/node/</code>",
      "<code>sunbeam_node_registry</code>, <code>sunbeam_node_sup</code>, <code>sunbeam_node_http</code>, <code>sunbeam_node_net</code>, <code>sunbeam_node_fs</code>, <code>sunbeam_node_buffer</code>, <code>sunbeam_node_crypto</code>, <code>sunbeam_node_stream</code>, <code>sunbeam_node_zlib</code>, <code>sunbeam_node_timers</code>, <code>sunbeam_node_concurrency</code>, and 11 additional Node stdlib modules",
      "Node.js built-in module implementations (58 recognized built-in specifiers), global installation (<code>Buffer</code>, <code>process</code>, <code>console</code>, timers, Web Streams/URL), and multi-acceptor TCP/HTTP supervision.",
    ],
    [
      "<code>runtime/nif/</code>",
      "<code>sunbeam_nif.erl</code>, <code>sunbeam_nif.c</code>, <code>build_nif.sh</code>",
      "Optional C/SIMD NIF library (<code>sunbeam_nif.so</code>) accelerating buffers, cryptography, TLS, compression, SQLite, POSIX filesystem I/O, and HTTP response framing, with pure-Erlang fallbacks when absent.",
    ],
  ]
)}

${h2("Deterministic module atom naming")}
<p>
  Every compiled TypeScript, JavaScript, or JSON file emits one <code>.beam</code> file whose Erlang
  module atom is computed deterministically from its project-relative path by
  <code>sunbeam_ir::module_atom_name(rel_path)</code>:
</p>

${codeBlock(
`sunbeam$mod$<sanitized_rel_path>_<fnv1a32_hex8>`,
  "text"
)}

<p>The naming algorithm guarantees collision resistance and stays well within Erlang's 255-byte atom limit:</p>
<ol>
  <li>Normalize path separators (<code>\\</code> to <code>/</code>) and strip leading <code>./</code> and <code>/</code>.</li>
  <li>Compute a 32-bit FNV-1a hash over the normalized UTF-8 bytes (<code>offset = 0x811c9dc5</code>, <code>prime = 0x01000193</code>), formatted as 8 lowercase hex digits.</li>
  <li>Replace any byte outside <code>[A-Za-z0-9_]</code> with <code>_</code>, truncate to at most 80 characters, and trim leading/trailing <code>_</code> (falling back to <code>"mod"</code> if empty).</li>
  <li>Concatenate as <code>sunbeam$mod$&lt;stem&gt;_&lt;hash8&gt;</code>.</li>
</ol>

<p>
  Because the hash is computed over the raw normalized path before sanitization, paths that sanitize
  identically (such as <code>src/a-b.ts</code> and <code>src/a_b.ts</code>) still produce distinct
  module atoms. Keeping a file's project-relative path unchanged between builds ensures that
  <code>sb reload</code> replaces the exact module atom loaded on a live node.
</p>

${h2("Compiled module ABI exports")}
<p>
  Every compiled <code>.beam</code> module conforms to the contract in <code>docs/ABI.md</code> and
  exports exactly five entry points, regardless of how many JavaScript functions live inside the file:
</p>

${table(
  ["Exported MFA", "Implementation", "Purpose"],
  [
    [
      "<code>'__sunbeam_init'/0</code>",
      "Calls <code>sunbeam_rt:cjs_init(?MODULE, SourcePathBin, RequireMap)</code>, executes the lowered top-level body (<code>__fn_0_init</code>), and tail-calls <code>sunbeam_rt:cjs_finish(?MODULE)</code>.",
      "One-time module evaluation invoked by <code>sunbeam_rt:import_mod/1</code> (or re-invoked by <code>sunbeam_rt:reload_module/1</code>).",
    ],
    [
      "<code>'__sunbeam_exports'/0</code>",
      "Tail-calls <code>sunbeam_rt:import_mod(?MODULE)</code>.",
      "Returns the memoized module exports object, initializing the module if not yet loaded.",
    ],
    [
      "<code>'__sunbeam_main'/0</code>",
      "Tail-calls <code>sunbeam_rt:run_entry(?MODULE)</code>.",
      "CLI entrypoint hook that initializes the runtime, runs the module, drains the event loop, and halts.",
    ],
    [
      "<code>module_info/0</code>",
      "Tail-calls <code>erlang:get_module_info(?MODULE)</code>.",
      "Standard OTP module introspection.",
    ],
    [
      "<code>module_info/1</code>",
      "Tail-calls <code>erlang:get_module_info(?MODULE, Key)</code>.",
      "Standard OTP keyed module introspection (<code>exports</code>, <code>attributes</code>, <code>md5</code>, etc.).",
    ],
  ]
)}

<p>
  All user-defined functions, arrow functions, methods, class constructors, and the module initializer
  itself are emitted as local 3-arity functions <code>'__fn_&lt;id&gt;'/3</code> referenced via BEAM
  <code>make_fun3</code> closures. They are never added to <code>ExpT</code>.
</p>

${h2("Portable runtime discovery and caching")}
<p>
  Installed binaries (such as Homebrew Cellar prefixes or GitHub release tarballs) often place
  <code>runtime/</code> in a read-only prefix such as <code>/opt/homebrew/Cellar/sunbeam/0.2.0/share/sunbeam/runtime</code>.
  <code>crates/sunbeam-cli/src/erl.rs</code> separates runtime source discovery from compiled artifact storage so
  read-only installation directories are never modified.
</p>

${h3("Runtime source search order")}
<p><code>find_runtime_dir()</code> locates the directory containing <code>core/</code> (accepting either <code>.../runtime</code> or <code>.../runtime/erl</code>) in strict priority order:</p>
<ol>
  <li>Environment variable <code>SUNBEAM_RUNTIME_DIR</code> (or legacy <code>SUNBEAM_RUNTIME_DIR</code>).</li>
  <li>Relative to <code>std::env::current_exe()</code> (checking the canonicalized symlink target first so Homebrew <code>bin/sb</code> symlinks resolve into the Cellar): <code>../share/sunbeam/runtime</code>, <code>../share/sunbeam/runtime</code>, <code>../libexec/runtime</code>, <code>runtime</code>, and then walking ancestor directories for <code>runtime/erl</code> in Cargo dev checkouts.</li>
  <li>Compile-time workspace fallback <code>CARGO_MANIFEST_DIR/../../runtime</code>.</li>
  <li>Current working directory fallback <code>./runtime</code>.</li>
</ol>

${h3("Version- and path-scoped cache directory")}
<p>
  Compiled runtime <code>.beam</code> files and <code>sunbeam_nif.so</code> are written into
  <code>default_runtime_cache_dir()</code>, rooted at <code>SUNBEAM_CACHE_DIR</code> (or
  <code>SUNBEAM_CACHE_DIR</code>, defaulting to <code>&lt;temp_dir&gt;/sunbeam-run-cache</code>):
</p>

${codeBlock(
`<cache_base>/rt_v<CARGO_PKG_VERSION>_<fnv1a32(runtime_dir)>.lock   % advisory file lock
<cache_base>/rt_v<CARGO_PKG_VERSION>_<fnv1a32(runtime_dir)>/
  ├── sunbeam_rt.beam
  ├── sunbeam_js.beam
  ├── ...                                                          % core/, node/, beam/, nif/
  └── sunbeam_nif.so                                                % copied if prebuilt, else compiled`,
  "text"
)}

${admonition(
  "note",
  "Concurrent node startup safety",
  `<p><code>compile_runtime/1</code> acquires an exclusive advisory file lock on <code>&lt;out_rt_dir&gt;.lock</code> before invoking <code>erlc</code> or copying/building <code>sunbeam_nif.so</code>, and prunes stale <code>.beam</code> files left behind by renamed runtime modules. Multiple distributed nodes booting simultaneously against the same cache directory serialize cleanly without racing on partial <code>.beam</code> writes.</p>`
)}
`,
};
