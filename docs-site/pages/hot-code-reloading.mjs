import { codeBlock, admonition, h2 } from "../lib/render.mjs";

export default {
  slug: "hot-code-reloading",
  title: "Bundling and Hot Upgrades",
  group: "Getting Started",
  description:
    "Package an application with sb bundle and upgrade running servers without downtime using codeChange and sb reload.",
  body: `
<p>
  When you are ready to run an application outside of development, <code>sb bundle</code> packages
  your compiled bytecode, the runtime modules, and a launcher script into a single directory. While a
  bundled node is running, <code>sb reload</code> can replace compiled modules in memory without
  restarting processes or losing live server state.
</p>

${h2("Automatic hot reload during development with sb watch")}
<p>
  During local development you do not have to bundle and run <code>sb reload</code> manually on every
  edit. Run <code>sb watch</code> against your entry file:
</p>

${codeBlock(
`sb watch src/index.ts`,
  "bash"
)}

<p>
  <code>sb watch</code> starts a local distributed BEAM node automatically and monitors project
  <code>.ts</code>, <code>.tsx</code>, <code>.js</code>, <code>.erl</code>, and <code>.json</code> files.
  Each time you save:
</p>
<ul>
  <li>Changed modules are recompiled and pushed live into the running node with <code>codeChange</code>, preserving existing <code>GenServer</code> and <code>defineServer</code> state and open HTTP/SSE/WebSocket connections:
    <code>[sb watch] hot-reloaded 1 module(s) (1 live GenServer(s) upgraded) in 92ms</code>.
  </li>
  <li>If you save a file with a syntax error mid-edit, <code>sb watch</code> prints the compiler error and keeps the running node alive until you fix and save again.</li>
  <li>Pass <code>--restart</code> if you prefer a full VM restart on save instead of live module replacement.</li>
</ul>

${h2("Bundling a release")}
<p>
  Run <code>sb bundle</code> against your entry file:
</p>

${codeBlock(
`sb bundle src/index.ts -o dist --name my_app --version 1.0.0`,
  "bash"
)}

<p>This creates a standalone directory:</p>

${codeBlock(
`dist/
├── my_app          # Executable launcher
├── manifest.json   # App metadata and compiled module list
├── ebin/           # Your compiled .beam files
└── rt/             # Runtime .beam files and sunbeam_nif.so`,
  "text"
)}

<p>Start the release as a named node so it can accept reload requests:</p>

${codeBlock(
`./dist/my_app --sname my_app --cookie release_secret`,
  "bash"
)}

${h2("Migrating state with codeChange")}
<p>
  Suppose version 1 of a <code>Counter</code> server holds <code>{ count: number }</code>:
</p>

${codeBlock(
`import { GenServer } from "sunbeam";

export class Counter implements GenServer<{ count: number }> {
  init(start: number) {
    return { ok: { count: start } };
  }

  handleCall(msg: { type: "inc"; by?: number } | { type: "info" }, _from: unknown, state: { count: number }) {
    if (msg.type === "inc") {
      const next = { count: state.count + (msg.by ?? 1) };
      return GenServer.reply(next.count, next);
    }
    return GenServer.reply({ version: "v1", count: state.count }, state);
  }
}`,
  "ts"
)}

<p>
  Now suppose the running server has been incremented to <code>count = 42</code>, and we want to deploy
  version 2 where increments multiply by <code>2</code> and state includes a <code>version</code> field.
  Add a <code>codeChange(oldVsn, state, extra)</code> method (also supported directly on
  <code>defineServer</code>) to convert the live v1 state into v2 state:
</p>

${codeBlock(
`import { GenServer } from "sunbeam";

interface StateV2 {
  count: number;
  version: "v2";
}

export class Counter implements GenServer<StateV2> {
  init(start: number) {
    return { ok: { count: start, version: "v2" as const } };
  }

  handleCall(msg: { type: "inc"; by?: number } | { type: "info" }, _from: unknown, state: StateV2) {
    if (msg.type === "inc") {
      const next = { ...state, count: state.count + (msg.by ?? 1) * 2 };
      return GenServer.reply(next.count, next);
    }
    return GenServer.reply({ version: state.version, count: state.count }, state);
  }

  codeChange(_oldVsn: unknown, oldState: { count: number }, _extra: unknown) {
    return { ok: { count: oldState.count, version: "v2" as const } };
  }
}`,
  "ts"
)}

${h2("Reloading a live node")}
<p>
  Push the updated code to the running node with <code>sb reload</code>:
</p>

${codeBlock(
`sb reload --node my_app@$(hostname -s) --cookie release_secret src/index.ts`,
  "bash"
)}

<p>Output:</p>

${codeBlock(
`Reloaded 2 module(s), 1 live GenServer(s) upgraded in 134ms`,
  "text"
)}

<p>During the reload, OTP performs these steps inside the target node:</p>
<ol>
  <li>Suspends each live <code>GenServer</code> whose module is being replaced (<code>sys:suspend</code>).</li>
  <li>Purges the old version and loads the new <code>.beam</code> binary (<code>code:purge</code> and <code>code:load_binary</code>).</li>
  <li>Refreshes the module exports in the runtime cache.</li>
  <li>Calls <code>sys:change_code</code>, which runs your new <code>codeChange</code> callback with the process's live state.</li>
  <li>Resumes the process (<code>sys:resume</code>) with the same PID and any messages that arrived while suspended.</li>
</ol>

<p>
  After the reload completes, the running <code>Counter</code> still has the same PID and
  <code>count = 42</code>, and the next <code>{ type: "info" }</code> call returns
  <code>{ version: "v2", count: 42 }</code>.
</p>

${h2("Programmatic upgrades with HotReload")}
<p>
  You can also load upgraded <code>.beam</code> files from inside a running node with the
  <code>HotReload</code> module:
</p>

${codeBlock(
`import { HotReload } from "sunbeam";
import fs from "node:fs";

const bytes = fs.readFileSync("./dist/ebin/sunbeam$mod$src_counter_ts_a1b2c3d4.beam");
const res = HotReload.upgradeModule("sunbeam$mod$src_counter_ts_a1b2c3d4", bytes);
console.log(res.upgradedModules, res.upgradedServers);

// Or upgrade every module in a directory
HotReload.upgradeFromDir("./dist/ebin");`,
  "ts"
)}

${admonition(
  "warning",
  "Note on module paths",
  `<p>Compiled BEAM module names are derived from each file's relative path in the project. Keep the file path unchanged between v1 and v2 so the reloaded module replaces the existing one.</p>`
)}

<p>
  That concludes the core Getting Started chapters. The next chapters cover calling Erlang code directly,
  the CLI reference, and Node.js compatibility details.
</p>
`,
};
