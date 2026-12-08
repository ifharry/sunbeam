import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "cli-reference",
  title: "CLI Reference",
  group: "Reference",
  description:
    "Complete Bun-style CLI reference for tsbeam: direct execution, init, add, remove, install, run, dev, test, build, bundle, reload, check, disasm, and gen-otp-types.",
  lead:
    "The <code>tsbeam</code> CLI is designed for crisp, Bun-style developer ergonomics — run TypeScript files directly, scaffold projects, manage npm packages, run tests, build self-contained BEAM releases, and hot-reload live nodes.",
  body: `
${h2("Command Overview")}
${table(
  ["Command", "Description"],
  [
    ["<code>tsbeam &lt;file.ts&gt; [args...]</code>", "Direct shorthand: compile and run a TypeScript/JavaScript file (or directory with <code>index.ts</code>) on OTP 29 BEAM."],
    ["<code>tsbeam init [dir]</code>", "Scaffold a new project (<code>package.json</code>, <code>tsconfig.json</code>, <code>tsbeam.d.ts</code>, <code>src/index.ts</code>)."],
    ["<code>tsbeam add &lt;pkgs...&gt; [-D|--dev]</code>", "Add npm dependencies (wraps <code>npm install</code> with concise output)."],
    ["<code>tsbeam remove &lt;pkgs...&gt;</code>", "Remove npm dependencies."],
    ["<code>tsbeam install</code> (<code>i</code>)", "Install all dependencies from <code>package.json</code>."],
    ["<code>tsbeam run &lt;file-or-script&gt;</code>", "Run a TS/JS entrypoint (with optional Distributed Erlang flags) or a <code>package.json</code> script."],
    ["<code>tsbeam dev &lt;file.ts&gt;</code>", "Watch project <code>.ts</code>/<code>.tsx</code>/<code>.js</code>/<code>.erl</code> files and restart cleanly on save."],
    ["<code>tsbeam test [paths...]</code>", "Discover and run tests on BEAM (<code>node --test</code> compatible)."],
    ["<code>tsbeam build &lt;entry&gt;</code>", "Compile a project into genuine OTP 29 <code>.beam</code> bytecode files."],
    ["<code>tsbeam bundle &lt;entry&gt;</code>", "Build a self-contained BEAM production release bundle with an executable launcher."],
    ["<code>tsbeam reload --node &lt;n&gt; &lt;entry&gt;</code>", "Perform a zero-downtime hot code upgrade against a live running BEAM node."],
    ["<code>tsbeam check &lt;entry&gt;</code>", "Parse and validate a TypeScript/JavaScript project with <code>oxc</code> (no codegen)."],
    ["<code>tsbeam disasm &lt;file.beam&gt;</code>", "Disassemble a compiled <code>.beam</code> file via OTP <code>beam_disasm:file/1</code>."],
    ["<code>tsbeam gen-otp-types</code>", "Generate ambient <code>declare module \"otp:*\"</code> TypeScript declarations for all installed OTP 29 modules."],
  ]
)}

${h2("Running & Developing")}

${h3("tsbeam <file.ts> [args...]")}
<p>Execute any TypeScript or JavaScript file immediately with zero configuration:</p>
${codeBlock(
`tsbeam hello.ts
tsbeam src/server.ts --port 8080`,
  "bash"
)}

${h3("tsbeam init [dir]")}
<p>
  Scaffolds a fresh <code>tsbeam</code> project in <code>dir</code> (or the current directory if omitted),
  including <code>package.json</code>, <code>tsconfig.json</code>, embedded <code>tsbeam.d.ts</code> declarations
  for full IDE IntelliSense, and a working supervised <code>GenServer</code> example in <code>src/index.ts</code>.
</p>
${codeBlock(
`tsbeam init my-app
cd my-app && tsbeam src/index.ts`,
  "bash"
)}

${h3("tsbeam add / remove / install")}
${codeBlock(
`tsbeam add express zod
tsbeam add -D @types/express
tsbeam remove zod
tsbeam install   # or: tsbeam i`,
  "bash"
)}

${h3("tsbeam run <file-or-script> [flags] [-- args...]")}
<p>
  If <code>&lt;file-or-script&gt;</code> matches a script key in <code>package.json</code> (and is not a file on
  disk), <code>tsbeam run</code> executes that script — just like <code>bun run dev</code>. Otherwise it compiles
  and executes the entrypoint on OTP 29 BEAM with optional Distributed Erlang flags:
</p>
${codeBlock(
`# Run a package.json script
tsbeam run start

# Run with Distributed Erlang clustering flags
tsbeam run src/node.ts \\
  --sname app_a \\
  --cookie cluster_secret \\
  --erl-arg "+P 1048576" \\
  -- --env=prod`,
  "bash"
)}

${table(
  ["Flag", "Description"],
  [
    ["<code>--sname &lt;name&gt;</code>", "Start as a short-name Distributed Erlang node (e.g. <code>app_a@hostname</code>)."],
    ["<code>--name &lt;fqdn&gt;</code>", "Start as a long-name Distributed Erlang node (e.g. <code>app@10.0.1.10</code>)."],
    ["<code>--cookie &lt;cookie&gt;</code>", "Shared secret cookie for Distributed Erlang clustering and <code>tsbeam reload</code>."],
    ["<code>--tsconfig &lt;path&gt;</code>", "Explicit path to a <code>tsconfig.json</code> file."],
    ["<code>--extern-dir &lt;dir&gt;</code>", "Additional directory containing <code>.erl</code> extern modules."],
    ["<code>-o, --out-dir &lt;dir&gt;</code>", "Custom directory for compiled <code>.beam</code> output."],
    ["<code>--erl-arg &lt;arg&gt;</code>", "Forward an extra VM flag directly to <code>erl</code> (repeatable)."],
  ]
)}

${h3("tsbeam dev <file.ts>")}
<p>Watches project <code>.ts</code>, <code>.tsx</code>, <code>.js</code>, and <code>.erl</code> files and automatically recompiles and restarts on save:</p>
${codeBlock(
`tsbeam dev src/server.ts`,
  "bash"
)}

${h3("tsbeam test [paths...]")}
<p>Discovers test files (<code>*.test.ts</code>, <code>*.spec.ts</code>, etc.) and runs them on the BEAM with full <code>node:test</code> compatibility:</p>
${codeBlock(
`tsbeam test
tsbeam test tests/ --filter "counter" --bail`,
  "bash"
)}

${h2("Building, Bundling & Hot Reloading")}

${h3("tsbeam build <entry-or-dir>")}
<p>Emits OTP 29 <code>.beam</code> bytecode files for your project, referenced <code>node_modules</code>, and <code>.erl</code> externs:</p>
${codeBlock(
`tsbeam build src/index.ts -o build/ebin
tsbeam build src/index.ts -o build/ebin --no-runtime`,
  "bash"
)}

${h3("tsbeam bundle <entry> [-o <outdir>] [--name <app>] [--version <v>]")}
<p>
  Produces a self-contained production BEAM release bundle containing compiled <code>ebin/</code> bytecode,
  runtime <code>rt/</code> modules + <code>tsbeam_nif.so</code>, <code>manifest.json</code>, and an executable
  launcher script:
</p>
${codeBlock(
`tsbeam bundle src/index.ts -o dist --name my-app --version 1.0.0
./dist/my-app --sname my_app --cookie prod_secret`,
  "bash"
)}

${h3("tsbeam reload --node <target> [--cookie <cookie>] <entry-or-bundle>")}
<p>
  Compiles the updated TypeScript source and pushes live <code>.beam</code> binaries over Distributed Erlang to
  a running node, invoking <code>codeChange</code> on affected live <code>GenServer</code>s with zero downtime:
</p>
${codeBlock(
`tsbeam reload --node my_app@$(hostname -s) --cookie prod_secret src/index.ts`,
  "bash"
)}

${h2("Inspection & Tooling")}

${h3("tsbeam check / disasm / gen-otp-types")}
${codeBlock(
`# Fast syntax & module resolution check via oxc (no bytecode emitted)
tsbeam check src/index.ts

# Disassemble any .beam file using OTP's beam_disasm:file/1
tsbeam disasm 'build/ebin/tsbeam\$mod\$src_index_ts_'*.beam

# Generate declare module "otp:*" .d.ts files for all installed OTP 29 modules
tsbeam gen-otp-types -o types/otp`,
  "bash"
)}

${callout(
  "tip",
  "Inspecting ABI Details",
  `<p>For the complete binary layout, deterministic module atom formula (<code>tsbeam$mod$&lt;path&gt;_&lt;hash8&gt;</code>), and runtime signature contract, see <code>docs/ABI.md</code> in the repository.</p>`
)}
`,
};
