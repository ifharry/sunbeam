import { codeBlock, admonition, h2 } from "../lib/render.mjs";

export default {
  slug: "introduction",
  title: "Introduction",
  group: "Getting Started",
  description:
    "Install sunbeam, run your first TypeScript script with sb, and create a new project.",
  body: `
<p>Welcome!</p>
<p>
  This guide introduces <code>sunbeam</code> — a compiler that turns TypeScript, JavaScript, and
  <code>npm</code> packages directly into Erlang/OTP 29 <code>.beam</code> bytecode. Standard
  <code>node:http</code>, <code>express</code>, and <code>node:net</code> programs automatically run
  across all CPU cores with per-request crash isolation, and you can also import OTP's process model,
  supervision trees, ETS tables, pubsub, caching, clustering, and live code upgrades directly from
  <code>"sunbeam"</code>.
</p>
<p>
  This chapter covers installing <code>sunbeam</code> (CLI command <code>sb</code>, with
  <code>sunbeam</code> as an alias), running a standalone script, and creating your first project.
</p>

${h2("Installation")}
<p>
  On macOS and Linux, the quickest way to install <code>sunbeam</code> is with Homebrew (this also
  installs Erlang/OTP automatically):
</p>

${codeBlock(
`brew install ifharry/tap/sunbeam
sb --version`,
  "bash"
)}

<p>
  To build from source instead, you need Rust (<code>cargo</code> and <code>rustc</code>),
  Erlang/OTP 29 (<code>erl</code> and <code>erlc</code> in your <code>PATH</code>), and a C compiler
  for the optional native NIF library:
</p>

${codeBlock(
`git clone https://github.com/ifharry/sunbeam.git
cd sunbeam
cargo build --release --workspace
bash runtime/nif/build_nif.sh
export PATH="$PWD/target/release:$PATH"
sb --help`,
  "bash"
)}

${admonition(
  "note",
  "Note",
  `<p>The native NIF library (<code>sunbeam_nif.so</code>) accelerates filesystem, buffer, crypto, zlib, and SQLite operations. If you skip building it, those modules still work through their Erlang implementations.</p>`
)}

${h2("Running your first script")}
<p>
  You do not need a project directory or a configuration file to run a script. Create a file named
  <code>hello.ts</code> with the following contents:
</p>

${codeBlock(
`function greet(name: string): string {
  return \`hello \${name}\`;
}

console.log(greet("world"));
console.log(40 + 2);`,
  "ts"
)}

<p>Save the file and run it with <code>sb</code>:</p>

${codeBlock(
`sb hello.ts`,
  "bash"
)}

<p>You should see:</p>

${codeBlock(
`hello world
42`,
  "text"
)}

<p>
  When you run <code>sb hello.ts</code>, the compiler parses the TypeScript file with <code>oxc</code>,
  strips type annotations, emits a <code>.beam</code> bytecode file directly from Rust, and executes it on
  the Erlang/OTP 29 VM.
</p>

${h2("Creating a project")}
<p>
  For applications with more than one file, scaffold a project with <code>sb init</code>:
</p>

${codeBlock(
`sb init my_app
cd my_app`,
  "bash"
)}

<p>This creates four files:</p>

${codeBlock(
`my_app/
├── package.json
├── tsconfig.json
├── sunbeam.d.ts
└── src/
    └── index.ts`,
  "text"
)}

<p>
  <code>sunbeam.d.ts</code> contains the TypeScript type definitions for the built-in <code>"sunbeam"</code>
  modules so your editor provides autocomplete and type checking. Run the generated entry file:
</p>

${codeBlock(
`sb src/index.ts`,
  "bash"
)}

<p>
  You can also inspect the compiled bytecode at any time by running <code>sb build</code> and
  <code>sb disasm</code>:
</p>

${codeBlock(
`sb build hello.ts -o build
sb disasm 'build/sunbeam\$mod\$hello_ts_'*.beam`,
  "bash"
)}

<p>
  Now that <code>sb</code> is working on your machine, let's look at how TypeScript types, values,
  functions, and async code behave on the BEAM in <a href="basic-types.html">TypeScript on the BEAM</a>.
  If you are migrating an existing Node.js or Bun project, you can also jump straight to
  <a href="howto-migrate-from-node-bun.html">Migrate from Node.js or Bun</a> or browse the
  <a href="api-sunbeam-otp.html">API Reference</a> and <a href="internals-architecture.html">Internals</a>.
</p>
`,
};
