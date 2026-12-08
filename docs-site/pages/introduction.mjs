import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "introduction",
  title: "Introduction",
  group: "Getting Started",
  description:
    "Welcome to tsbeam! Learn what tsbeam is, how to install it, scaffold a project with tsbeam init, run your first script, and how TypeScript compiles to OTP 29 .beam bytecode.",
  lead:
    "Welcome to the <strong>tsbeam</strong> Getting Started guide. In this chapter, you will install <code>tsbeam</code>, create your first project, run TypeScript natively on the Erlang/OTP 29 BEAM virtual machine, and see how the compiler turns <code>.ts</code> files into genuine <code>.beam</code> bytecode.",
  body: `
${h2("What is tsbeam?")}
<p>
  <strong>tsbeam</strong> is a Rust-based compiler and runtime that compiles TypeScript, JavaScript, and
  <code>npm</code> packages directly to <strong>Erlang/OTP 29 <code>.beam</code> bytecode</strong>.
</p>
<p>
  Just as Elixir brings ergonomic syntax to the Erlang VM, <code>tsbeam</code> brings the entire TypeScript
  and Node.js ecosystem onto the BEAM — combining:
</p>
<ul>
  <li><strong>Preemptive multi-core concurrency</strong> — spawn hundreds of thousands of isolated, lightweight BEAM processes scheduled evenly across every CPU core.</li>
  <li><strong>OTP fault tolerance</strong> — build self-healing supervision trees with first-class <code>GenServer</code>, <code>Supervisor</code>, and <code>DynamicSupervisor</code> APIs in pure TypeScript.</li>
  <li><strong>Built-in distribution &amp; hot upgrades</strong> — connect nodes into clusters with <code>Cluster</code> and push live code changes to running processes with <code>tsbeam reload</code>.</li>
  <li><strong>Node.js &amp; npm compatibility</strong> — use standard <code>node:*</code> APIs and real <code>npm</code> packages like <code>express</code> compiled straight to <code>.beam</code> modules.</li>
</ul>

${h2("Installation")}
<p>
  Before building <code>tsbeam</code>, make sure you have the following prerequisites installed on your machine:
</p>
<ul>
  <li><strong>Rust toolchain</strong> (<code>cargo</code> and <code>rustc</code>)</li>
  <li><strong>Erlang/OTP 29</strong> (<code>erl</code> and <code>erlc</code> available in <code>PATH</code>)</li>
  <li><strong>C compiler</strong> (<code>cc</code> or <code>gcc</code>) for building the native C/AVX2/OpenSSL/SQLite NIF accelerator</li>
  <li><strong>Node.js &amp; npm</strong> (optional — only needed if you install <code>npm</code> dependencies with <code>tsbeam add</code>)</li>
</ul>

<p>Clone the repository, compile the Rust compiler workspace, and build the native NIF shared library:</p>

${codeBlock(
`git clone https://github.com/ifharry/tsbeam.git
cd tsbeam

# Build the tsbeam compiler and CLI binary
cargo build --release --workspace

# Build the optional C/AVX2/OpenSSL/libdeflate/libsqlite3 native NIF accelerator
bash runtime/nif/build_nif.sh

# Add tsbeam to your PATH (or copy target/release/tsbeam to /usr/local/bin)
export PATH="$PWD/target/release:$PATH"
tsbeam --help`,
  "bash",
  "Install from source"
)}

${callout(
  "note",
  "About the native NIF",
  `<p><code>tsbeam_nif.so</code> accelerates <code>node:fs</code>, <code>Buffer</code>, <code>node:crypto</code>, <code>node:zlib</code>, and <code>node:sqlite</code> using dirty-CPU/dirty-IO C NIFs. Every module also includes a pure-Erlang fallback if the NIF is absent.</p>`
)}

${h2("Your First Script")}
<p>
  Just like Bun or Node, you can run any standalone TypeScript file directly — no manual build step or
  <code>tsconfig.json</code> required. Create a file named <code>hello.ts</code>:
</p>

${codeBlock(
`function greet(name: string): string {
  return \`Hello, \${name}, from Erlang/OTP 29 BEAM!\`;
}

console.log(greet("world"));
console.log("1 + 2 =", 1 + 2);
console.log("Process PID:", process.pid);`,
  "ts",
  "hello.ts"
)}

<p>Run it directly with <code>tsbeam</code>:</p>

${codeBlock(
`tsbeam hello.ts`,
  "bash"
)}

<p>You will see immediate output executed by the OTP 29 JIT VM:</p>

${codeBlock(
`Hello, world, from Erlang/OTP 29 BEAM!
1 + 2 = 3
Process PID: 48219`,
  "text",
  "Output"
)}

${h2("Scaffolding a Project with tsbeam init")}
<p>
  For multi-file applications, use <code>tsbeam init</code> to create a ready-to-run project complete with
  <code>package.json</code>, <code>tsconfig.json</code>, ambient TypeScript declarations in <code>tsbeam.d.ts</code>,
  and a working supervised <code>GenServer</code> starter in <code>src/index.ts</code>:
</p>

${codeBlock(
`tsbeam init my-app
cd my-app
tsbeam src/index.ts`,
  "bash"
)}

<p>The generated project layout is intentionally clean and minimal:</p>

${codeBlock(
`my-app/
├── package.json     # scripts & dependencies
├── tsconfig.json    # strict TypeScript settings including tsbeam.d.ts
├── tsbeam.d.ts      # full IDE IntelliSense for "tsbeam" and "tsbeam/*"
└── src/
    └── index.ts     # supervised GenServer starter`,
  "text",
  "Project layout"
)}

${h2("Trying Concurrency Immediately")}
<p>
  Let's run a small interactive example that spawns four concurrent BEAM tasks in parallel across CPU cores
  and gathers their results:
</p>

${codeBlock(
`import { Task } from "tsbeam";

function fib(n: number): number {
  return n <= 1 ? n : fib(n - 1) + fib(n - 2);
}

const inputs = [26, 27, 28, 29];
const results = Task.asyncStream(inputs, (n) => ({ n, fib: fib(n) }), {
  maxConcurrency: 4,
});

for (const r of results) {
  console.log(\`fib(\${r.n}) = \${r.fib}\`);
}`,
  "ts",
  "parallel_fib.ts"
)}

${codeBlock(
`tsbeam parallel_fib.ts
# fib(26) = 121393
# fib(27) = 196418
# fib(28) = 317811
# fib(29) = 514229`,
  "bash"
)}

<p>
  Unlike JavaScript's single-threaded event loop, each <code>Task</code> runs in its own preemptively scheduled
  BEAM process — CPU-heavy work executes in true parallelism without blocking I/O or other requests.
</p>

${h2("How tsbeam Compiles to OTP 29 .beam Bytecode")}
<p>
  <code>tsbeam</code> does <em>not</em> transpile TypeScript to Erlang source text and shell out to <code>erlc</code>.
  Instead, its Rust pipeline emits genuine binary <code>.beam</code> bytecode directly:
</p>

${codeBlock(
`TypeScript / JavaScript / npm (node_modules) + optional .erl externs
        │
        ▼  crates/tsbeam-frontend   (oxc parser, resolver, type stripping, capture unboxing)
   tsbeam-ir                        (structured IR, deterministic module atoms, CJS require_map)
        │
        ▼  crates/tsbeam-codegen    (register allocation, BEAM JIT inline fast paths, try/catch)
   tsbeam-beam                      (pure-Rust OTP 29 BEAM assembler & binary chunk writer)
        │
        ▼
  *.beam bytecode  ──►  Erlang/OTP 29 JIT VM (x86-64 / ARM64)
                         ├── runtime/erl/core/   (JS semantics, ETS/atomics heap, OTP bridge)
                         ├── runtime/erl/beam/   ("tsbeam" GenServer, Supervisor, Cluster, HotReload)
                         ├── runtime/erl/node/   (Node.js v24.22.3 standard library)
                         └── runtime/nif/        (C/AVX2/OpenSSL/libdeflate/libsqlite3 NIFs)`,
  "text",
  "Compilation pipeline"
)}

<p>You can inspect the emitted bytecode of any compiled TypeScript file at any time:</p>

${codeBlock(
`# Emit .beam files into ./build
tsbeam build hello.ts -o ./build

# Disassemble a generated .beam module via OTP's beam_disasm:file/1
tsbeam disasm './build/tsbeam\$mod\$hello_ts_'*.beam`,
  "bash"
)}

${h3("What's Next?")}
<p>
  Every emitted <code>.beam</code> file contains standard OTP 29 chunks (<code>AtU8</code>, <code>Code</code>,
  <code>StrT</code>, <code>ImpT</code>, <code>ExpT</code>, <code>FunT</code>, <code>LitT</code>,
  <code>LocT</code>, <code>Line</code>) and passes OTP's <code>beam_validator</code>.
  In the next chapter, we'll explore how TypeScript syntax, types, closures, classes, and async code map
  onto BEAM terms and ETS memory.
</p>
`,
};
