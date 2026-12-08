import { codeBlock, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "cli-reference",
  title: "CLI Reference",
  group: "Interop and Reference",
  description:
    "Command-line reference for the tsbeam CLI: running files, scaffolding projects, managing packages, testing, bundling, and hot reloading.",
  body: `
<p>
  This page lists all <code>tsbeam</code> commands and their options.
</p>

${h2("Summary")}
${table(
  ["Command", "Description"],
  [
    ["<code>tsbeam &lt;file.ts&gt; [args...]</code>", "Compile and run a TypeScript or JavaScript file directly."],
    ["<code>tsbeam init [dir]</code>", "Create a new project with <code>package.json</code>, <code>tsconfig.json</code>, <code>tsbeam.d.ts</code>, and <code>src/index.ts</code>."],
    ["<code>tsbeam add &lt;pkgs...&gt; [-D]</code>", "Install npm packages (pass <code>-D</code> or <code>--dev</code> for devDependencies)."],
    ["<code>tsbeam remove &lt;pkgs...&gt;</code>", "Uninstall npm packages (alias: <code>rm</code>)."],
    ["<code>tsbeam install</code>", "Install dependencies from <code>package.json</code> (alias: <code>i</code>)."],
    ["<code>tsbeam run &lt;file-or-script&gt;</code>", "Run a file with optional BEAM flags, or run a script from <code>package.json</code>."],
    ["<code>tsbeam dev &lt;file.ts&gt;</code>", "Watch source files and restart automatically on change."],
    ["<code>tsbeam test [paths...]</code>", "Discover and run tests (<code>node:test</code> compatible)."],
    ["<code>tsbeam build &lt;entry&gt;</code>", "Compile a project into <code>.beam</code> bytecode files."],
    ["<code>tsbeam bundle &lt;entry&gt;</code>", "Build a standalone BEAM release bundle with a launcher script."],
    ["<code>tsbeam reload --node &lt;node&gt; &lt;entry&gt;</code>", "Hot-reload updated modules into a running BEAM node."],
    ["<code>tsbeam check &lt;entry&gt;</code>", "Parse and resolve a project with <code>oxc</code> without emitting bytecode."],
    ["<code>tsbeam disasm &lt;file.beam&gt;</code>", "Disassemble a <code>.beam</code> file with <code>beam_disasm:file/1</code>."],
    ["<code>tsbeam gen-otp-types</code>", "Generate <code>declare module \"otp:*\"</code> files for installed OTP modules."],
  ]
)}

${h2("Running and developing")}

${h3("tsbeam <file.ts> [args...]")}
<p>Compile and execute a file directly:</p>
${codeBlock(
`tsbeam hello.ts
tsbeam src/server.ts --port 3000`,
  "bash"
)}

${h3("tsbeam init [dir] [--force]")}
<p>Scaffold a new project in <code>dir</code> (defaults to the current directory):</p>
${codeBlock(
`tsbeam init my_app
cd my_app
tsbeam src/index.ts`,
  "bash"
)}

${h3("tsbeam add / remove / install")}
${codeBlock(
`tsbeam add express
tsbeam add -D @types/express
tsbeam remove express
tsbeam install`,
  "bash"
)}

${h3("tsbeam run <file-or-script> [options] [-- args...]")}
<p>
  If the argument is not a file path, <code>tsbeam run</code> looks it up under <code>"scripts"</code> in
  <code>package.json</code>. Otherwise it compiles and runs the file on OTP 29.
</p>
${codeBlock(
`tsbeam run start
tsbeam run src/node.ts --sname app_a --cookie secret -- --env=dev`,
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

${h3("tsbeam dev <file.ts>")}
<p>Watch project <code>.ts</code>, <code>.tsx</code>, <code>.js</code>, and <code>.erl</code> files and restart on save:</p>
${codeBlock(
`tsbeam dev src/index.ts`,
  "bash"
)}

${h3("tsbeam test [paths...]")}
<p>Run test files matching <code>*.test.*</code> or <code>*.spec.*</code>:</p>
${codeBlock(
`tsbeam test
tsbeam test tests/ --filter "counter" --bail`,
  "bash"
)}

${h2("Building, bundling, and reloading")}

${h3("tsbeam build <entry> [-o <dir>] [--no-runtime]")}
<p>Emit <code>.beam</code> bytecode files without running the program:</p>
${codeBlock(
`tsbeam build src/index.ts -o build/ebin`,
  "bash"
)}

${h3("tsbeam bundle <entry> [-o <dir>] [--name <app>] [--version <v>]")}
<p>Create a self-contained release directory with compiled modules, runtime, manifest, and launcher:</p>
${codeBlock(
`tsbeam bundle src/index.ts -o dist --name my_app --version 1.0.0
./dist/my_app --sname my_app --cookie secret`,
  "bash"
)}

${h3("tsbeam reload --node <target> [--cookie <cookie>] <entry-or-bundle>")}
<p>Compile updated modules and push them to a running node over Distributed Erlang:</p>
${codeBlock(
`tsbeam reload --node my_app@$(hostname -s) --cookie secret src/index.ts`,
  "bash"
)}

${h2("Inspection")}
${codeBlock(
`tsbeam check src/index.ts
tsbeam disasm 'build/ebin/tsbeam\$mod\$src_index_ts_'*.beam
tsbeam gen-otp-types -o types/otp`,
  "bash"
)}
`,
};
