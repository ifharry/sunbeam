import { codeBlock, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "cli-reference",
  title: "CLI Reference (sb)",
  group: "API Reference",
  description:
    "Command-line reference for sb (sunbeam): running files, scaffolding projects, managing packages, testing, bundling, and hot reloading.",
  body: `
<p>
  This page lists all <code>sb</code> commands and their options. Every command can also be invoked as
  <code>sunbeam</code> (an identical alias for <code>sb</code>).
</p>

${h2("Summary")}
${table(
  ["Command", "Description"],
  [
    ["<code>sb &lt;file.ts&gt; [args...]</code>", "Compile and run a TypeScript or JavaScript file directly."],
    ["<code>sb init [dir]</code>", "Create a new project with <code>package.json</code>, <code>tsconfig.json</code>, <code>sunbeam.d.ts</code>, and <code>src/index.ts</code>."],
    ["<code>sb add &lt;pkgs...&gt; [-D]</code>", "Install npm packages (pass <code>-D</code> or <code>--dev</code> for devDependencies)."],
    ["<code>sb remove &lt;pkgs...&gt;</code>", "Uninstall npm packages (alias: <code>rm</code>)."],
    ["<code>sb install</code>", "Install dependencies from <code>package.json</code> (alias: <code>i</code>)."],
    ["<code>sb run &lt;file-or-script&gt;</code>", "Run a file with optional BEAM flags, or run a script from <code>package.json</code>."],
    ["<code>sb watch &lt;file.ts&gt;</code>", "Run a file and automatically hot-reload changed modules on save without restarting (pass <code>--restart</code> to restart instead)."],
    ["<code>sb dev &lt;file.ts&gt;</code>", "Watch source files and restart automatically on change."],
    ["<code>sb test [paths...]</code>", "Discover and run tests (<code>node:test</code> compatible)."],
    ["<code>sb build &lt;entry&gt;</code>", "Compile a project into <code>.beam</code> bytecode files."],
    ["<code>sb bundle &lt;entry&gt;</code>", "Build a standalone BEAM release bundle with a launcher script."],
    ["<code>sb reload --node &lt;node&gt; &lt;entry&gt;</code>", "Hot-reload updated modules into a running BEAM node."],
    ["<code>sb check &lt;entry&gt;</code>", "Parse and resolve a project with <code>oxc</code> without emitting bytecode."],
    ["<code>sb disasm &lt;file.beam&gt;</code>", "Disassemble a <code>.beam</code> file with <code>beam_disasm:file/1</code>."],
    ["<code>sb gen-otp-types</code>", "Generate <code>declare module \"otp:*\"</code> files for installed OTP modules."],
  ]
)}

${h2("Running and developing")}

${h3("sb <file.ts> [args...]")}
<p>Compile and execute a file directly:</p>
${codeBlock(
`sb hello.ts
sb src/server.ts --port 3000`,
  "bash"
)}

${h3("sb init [dir] [--force]")}
<p>Scaffold a new project in <code>dir</code> (defaults to the current directory):</p>
${codeBlock(
`sb init my_app
cd my_app
sb src/index.ts`,
  "bash"
)}

${h3("sb add / remove / install")}
${codeBlock(
`sb add express
sb add -D @types/express
sb remove express
sb install`,
  "bash"
)}

${h3("sb run <file-or-script> [options] [-- args...]")}
<p>
  If the argument is not a file path, <code>sb run</code> looks it up under <code>"scripts"</code> in
  <code>package.json</code>. Otherwise it compiles and runs the file on OTP 29.
</p>
${codeBlock(
`sb run start
sb run src/node.ts --sname app_a --cookie secret -- --env=dev`,
  "bash"
)}

${table(
  ["Option", "Description"],
  [
    ["<code>--sname &lt;name&gt;</code>", "Start a short-name Distributed Erlang node."],
    ["<code>--name &lt;fqdn&gt;</code>", "Start a long-name Distributed Erlang node."],
    ["<code>--cookie &lt;cookie&gt;</code>", "Set the Distributed Erlang cookie."],
    ["<code>--tsconfig &lt;path&gt;</code>", "Use a specific <code>tsconfig.json</code>."],
    ["<code>--extern-dir &lt;dir&gt;</code>", "Include additional <code>.erl</code> files from a directory."],
    ["<code>-o, --out-dir &lt;dir&gt;</code>", "Write compiled <code>.beam</code> files to a specific directory."],
    ["<code>--erl-arg &lt;arg&gt;</code>", "Pass an extra flag to <code>erl</code> (repeatable)."],
  ]
)}

${h3("sb watch <file.ts> [options] [-- args...]")}
<p>
  Starts your program as a local distributed BEAM node and watches project source files
  (<code>.ts</code>, <code>.tsx</code>, <code>.js</code>, <code>.mjs</code>, <code>.cjs</code>,
  <code>.erl</code>, <code>.hrl</code>, <code>.json</code>). On save, <code>sb watch</code> recompiles,
  diffs <code>.beam</code> hashes, and pushes only the changed modules live via
  <code>sunbeam_std_hot_reload:apply_remote_upgrade/1</code> without restarting processes or dropping
  connections. If a save contains a syntax or compile error, the error is printed while the running node
  stays alive.
</p>
${codeBlock(
`# Live zero-downtime hot reload on save (default)
sb watch src/index.ts

# With explicit node name and cookie
sb watch src/index.ts --sname dev_app --cookie dev_secret

# Restart the VM on save instead of hot-reloading
sb watch src/index.ts --restart`,
  "bash"
)}

${h3("sb dev <file.ts>")}
<p>Watch project <code>.ts</code>, <code>.tsx</code>, <code>.js</code>, and <code>.erl</code> files and restart on save:</p>
${codeBlock(
`sb dev src/index.ts`,
  "bash"
)}

${h3("sb test [paths...]")}
<p>Run test files matching <code>*.test.*</code> or <code>*.spec.*</code>:</p>
${codeBlock(
`sb test
sb test tests/ --filter "counter" --bail`,
  "bash"
)}

${h2("Building, bundling, and reloading")}

${h3("sb build <entry> [-o <dir>] [--no-runtime]")}
<p>Emit <code>.beam</code> bytecode files without running the program:</p>
${codeBlock(
`sb build src/index.ts -o build/ebin`,
  "bash"
)}

${h3("sb bundle <entry> [-o <dir>] [--name <app>] [--version <v>]")}
<p>Create a self-contained release directory with compiled modules, runtime, manifest, and launcher:</p>
${codeBlock(
`sb bundle src/index.ts -o dist --name my_app --version 1.0.0
./dist/my_app --sname my_app --cookie secret`,
  "bash"
)}

${h3("sb reload --node <target> [--cookie <cookie>] <entry-or-bundle>")}
<p>Compile updated modules and push them to a running node over Distributed Erlang:</p>
${codeBlock(
`sb reload --node my_app@$(hostname -s) --cookie secret src/index.ts`,
  "bash"
)}

${h2("Inspection")}
${codeBlock(
`sb check src/index.ts
sb disasm 'build/ebin/sunbeam\$mod\$src_index_ts_'*.beam
sb gen-otp-types -o types/otp
sb --version`,
  "bash"
)}

${h2("Environment variables")}
${table(
  ["Variable", "Description"],
  [
    ["<code>SUNBEAM_RUNTIME_DIR</code>", "Override path to the <code>runtime/</code> (or <code>runtime/erl</code>) directory. Falls back to <code>SUNBEAM_RUNTIME_DIR</code>, then <code>../share/sunbeam/runtime</code> relative to the <code>sb</code> binary."],
    ["<code>SUNBEAM_CACHE_DIR</code>", "Override directory for compiled runtime <code>.beam</code> files and <code>sunbeam_nif.so</code> (falls back to <code>SUNBEAM_CACHE_DIR</code>, then system temp dir). Safe with read-only Homebrew installs."],
    ["<code>SUNBEAM_ERL</code> / <code>SUNBEAM_ERLC</code>", "Explicit path to <code>erl</code> or <code>erlc</code> if not in <code>PATH</code>, <code>~/.local/bin</code>, or <code>/opt/homebrew/bin</code>."],
    ["<code>SUNBEAM_DEBUG_NIF</code>", "When set, prints compiler diagnostics if building <code>sunbeam_nif.so</code> fails."],
  ]
)}

${h2("Exit codes")}
<ul>
  <li><code>0</code> — command or script completed normally.</li>
  <li><code>1</code> — parse error, compilation error, uncaught JavaScript exception, failing test, or unreachable reload target.</li>
  <li>Custom exit code — calling <code>process.exit(code)</code> forwards <code>code</code> directly as the OS process exit status.</li>
</ul>
`,
};
