import { codeBlock, callout, h2, h3 } from "../lib/render.mjs";

export default {
  slug: "hot-code-reloading",
  title: "Bundling & Zero-Downtime Upgrades",
  group: "Distributed & Production",
  description:
    "Package self-contained BEAM release bundles with tsbeam bundle and perform live zero-downtime hot code upgrades over Distributed Erlang using tsbeam reload and GenServer codeChange.",
  lead:
    "One of the BEAM's signature superpowers is <strong>live hot code reloading</strong>: swapping compiled <code>.beam</code> modules in a running production node without dropping TCP connections, restarting processes, or losing in-memory <code>GenServer</code> state.",
  body: `
${h2("Building a Self-Contained Release Bundle")}
<p>
  <code>tsbeam bundle</code> compiles your entire TypeScript project (including <code>node_modules</code> and
  <code>.erl</code> externs), packages the <code>tsbeam</code> Erlang runtime (<code>core</code>,
  <code>node</code>, <code>beam</code>) and native <code>tsbeam_nif.so</code>, and generates an executable
  launcher script:
</p>

${codeBlock(
`tsbeam bundle src/index.ts -o dist --name my-service --version 1.0.0`,
  "bash"
)}

<p>The resulting bundle is completely self-contained and ready to ship to production:</p>

${codeBlock(
`dist/
├── my-service       # Executable launcher supporting --sname, --name, --cookie
├── manifest.json    # App name, version, entry module, and deterministic module atoms
├── ebin/            # Compiled TypeScript & .erl extern .beam bytecode
└── rt/              # tsbeam runtime .beam files + native tsbeam_nif.so`,
  "text",
  "Release bundle layout"
)}

<p>Start the bundled release as a named distributed node so it can accept live upgrades:</p>

${codeBlock(
`epmd -daemon
./dist/my-service --sname prod_app --cookie release_secret`,
  "bash"
)}

${h2("Implementing codeChange in a GenServer")}
<p>
  Suppose Version 1 of our service runs a stateful <code>Counter</code> <code>GenServer</code> whose state
  is a simple object <code>{ count: number }</code>:
</p>

${codeBlock(
`import { GenServer } from "tsbeam";

export interface StateV1 {
  count: number;
}

export class Counter implements GenServer<StateV1> {
  init(start: number) {
    return { ok: { count: start } };
  }

  handleCall(msg: { type: "inc"; by?: number } | { type: "info" }, _from: unknown, state: StateV1) {
    if (msg.type === "inc") {
      const next = { count: state.count + (msg.by ?? 1) };
      return { reply: next.count, state: next };
    }
    return { reply: { version: "v1", count: state.count }, state };
  }
}`,
  "ts",
  "src/counter.ts (v1)"
)}

<p>
  While the node is live in production, traffic increments <code>count</code> to <code>42</code>.
  Now we want to deploy Version 2, which adds a <code>version</code> field to state, doubles increments,
  and preserves the live <code>count = 42</code> without restarting the process!
</p>
<p>
  Update <code>src/counter.ts</code> and implement <code>codeChange(oldVsn, state, extra)</code>:
</p>

${codeBlock(
`import { GenServer } from "tsbeam";

export interface StateV2 {
  count: number;
  version: "v2";
  upgradedAt: number;
}

export class Counter implements GenServer<StateV2> {
  init(start: number) {
    return { ok: { count: start, version: "v2", upgradedAt: Date.now() } };
  }

  handleCall(msg: { type: "inc"; by?: number } | { type: "info" }, _from: unknown, state: StateV2) {
    if (msg.type === "inc") {
      // New v2 behavior: 2x multiplier!
      const next = { ...state, count: state.count + (msg.by ?? 1) * 2 };
      return { reply: next.count, state: next };
    }
    return { reply: { version: state.version, count: state.count }, state };
  }

  // Called atomically by OTP during hot upgrade while the process is suspended!
  codeChange(_oldVsn: unknown, oldState: { count: number }, _extra: unknown) {
    return {
      ok: {
        count: oldState.count, // Live count = 42 preserved with ZERO loss!
        version: "v2" as const,
        upgradedAt: Date.now(),
      },
    };
  }
}`,
  "ts",
  "src/counter.ts (v2)"
)}

${h2("Pushing a Live Upgrade with tsbeam reload")}
<p>
  Run <code>tsbeam reload</code> pointing at the running node and your updated source (or new bundle):
</p>

${codeBlock(
`tsbeam reload --node prod_app@$(hostname -s) --cookie release_secret src/index.ts`,
  "bash"
)}

<p>Here is what happens inside the running BEAM node in just a few milliseconds:</p>
<ol>
  <li><code>tsbeam</code> compiles the updated TypeScript files using the exact same deterministic BEAM module atoms (<code>tsbeam$mod$&lt;path&gt;_&lt;hash8&gt;</code>).</li>
  <li>A transient reloader node connects to <code>prod_app@host</code> over Distributed Erlang and sends the new <code>.beam</code> binaries via RPC to <code>tsbeam_std_hot_reload:apply_remote_upgrade/1</code>.</li>
  <li>For each live <code>GenServer</code> owned by an upgraded module, OTP executes:
    <code>sys:suspend(Pid)</code> → <code>code:purge(Mod)</code> → <code>code:load_binary(Mod, File, BeamBin)</code> → <code>tsbeam_rt:reload_module(Mod)</code> → <code>sys:change_code(Pid, ...)</code> (running your new <code>codeChange</code> callback!) → <code>sys:resume(Pid)</code>.
  </li>
  <li>Incoming messages during those few microseconds wait safely in the process mailbox and are processed immediately by the v2 handler once resumed.</li>
</ol>

${callout(
  "important",
  "Same PID, Live State Preserved, Zero Downtime",
  `<p>After <code>tsbeam reload</code> finishes, the <code>Counter</code> process still has the <strong>exact same BEAM PID</strong>, its live <code>count</code> is still <code>42</code>, and the very next <code>{ type: "info" }</code> call returns <code>{ version: "v2", count: 42 }</code>!</p>`
)}

${h2("Programmatic Upgrades via HotReload")}
<p>
  You can also trigger hot code upgrades programmatically from inside a running BEAM node using the
  <code>HotReload</code> module from <code>"tsbeam"</code> (or <code>"tsbeam/hot_reload"</code>):
</p>

${codeBlock(
`import { HotReload } from "tsbeam";
import fs from "node:fs";

// Upgrade a single module from raw .beam bytes
const beamBytes = fs.readFileSync("./dist/ebin/tsbeam$mod$src_counter_ts_a1b2c3d4.beam");
const res1 = HotReload.upgradeModule("tsbeam$mod$src_counter_ts_a1b2c3d4", beamBytes, {
  oldVsn: "1.0.0",
  extra: { reason: "v2-migration" },
});
console.log("Upgraded modules:", res1.upgradedModules, "Live servers:", res1.upgradedServers);

// Or upgrade every updated .beam file in a directory atomically
const res2 = HotReload.upgradeFromDir("./dist/ebin");
console.log("Directory upgrade:", res2);`,
  "ts",
  "src/programmatic_reload.ts"
)}
`,
};
