import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "api-sunbeam-otp",
  title: "sunbeam: OTP and Supervision",
  group: "API Reference",
  description:
    "API reference for defineServer, GenServer, Supervisor, DynamicSupervisor, and Application in sunbeam.",
  body: `
<p>
  All symbols on this page are exported from the barrel module <code>"sunbeam"</code> as well as their
  individual subpaths (<code>"sunbeam/gen_server"</code>, <code>"sunbeam/supervisor"</code>, and
  <code>"sunbeam/application"</code>). Full TypeScript declarations live in <code>types/sunbeam.d.ts</code>
  (copied into new projects as <code>sunbeam.d.ts</code> by <code>sb init</code>).
</p>

${h2("defineServer(spec)")}
<p>
  Creates a typed OTP <code>gen_server</code> definition with direct call and cast methods on returned
  handles.
</p>

${codeBlock(
`import { defineServer } from "sunbeam";

const Bank = defineServer({
  init: (initial: number) => ({ ok: initial }),
  calls: {
    balance: (state) => [state, state],
    deposit: (state, amount: number) => [state + amount, state + amount],
  },
  casts: {
    reset: () => 0,
  },
  info: (msg, state) => state,
  continue: (arg, state) => state,
  codeChange: (_oldVsn, state, _extra) => ({ ok: state }),
  terminate: (_reason, _state) => {},
});`,
  "ts"
)}

${h3("Spec properties")}
${table(
  ["Property", "Type", "Description"],
  [
    ["<code>init</code>", "<code>(arg: InitArg) =&gt; GenServerInitResult&lt;State&gt;</code>", "Required. Initializes process state."],
    ["<code>calls</code>", "<code>Record&lt;string, (state, ...args) =&gt; GenServerCallResult&gt;</code>", "Synchronous handlers exposed as methods returning the reply value."],
    ["<code>casts</code>", "<code>Record&lt;string, (state, ...args) =&gt; GenServerCastResult&gt;</code>", "Asynchronous handlers exposed as void methods."],
    ["<code>info</code>", "<code>(msg, state) =&gt; GenServerCastResult&lt;State&gt;</code>", "Handles raw mailbox messages, timeouts (<code>\"timeout\"</code>), and PubSub messages."],
    ["<code>continue</code>", "<code>(arg, state) =&gt; GenServerCastResult&lt;State&gt;</code>", "Runs immediately after a transition with <code>{ continue: arg }</code>."],
    ["<code>codeChange</code>", "<code>(oldVsn, state, extra) =&gt; { ok: State } | State</code>", "Migrates live state during <code>sb reload</code>."],
    ["<code>terminate</code>", "<code>(reason, state) =&gt; void</code>", "Cleanup hook invoked on graceful stop."],
  ]
)}

${h3("DefinedServer methods")}
${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>startLink(arg, opts?)</code>", "<code>DefinedServerHandle</code>", "Starts and links the server to the caller."],
    ["<code>start(arg, opts?)</code>", "<code>DefinedServerHandle</code>", "Starts an unlinked server."],
    ["<code>childSpec(arg, opts?)</code>", "<code>ChildSpec</code>", "Returns a supervisor child specification."],
    ["<code>connect(target)</code>", "<code>DefinedServerHandle</code>", "Wraps an existing local name, <code>Pid</code>, or <code>{ global }</code> target with typed methods."],
    ["<code>remote(name, node)</code>", "<code>DefinedServerHandle</code>", "Returns a typed handle targeting <code>{ name, node }</code> over Distributed Erlang."],
  ]
)}

${h2("GenServer")}
<p>
  Lower-level interface supporting class constructors (<code>class X implements GenServer&lt;State, Call, Cast&gt;</code>),
  plain handler objects, and factory functions <code>() =&gt; handler</code>.
</p>

${h3("Methods")}
${table(
  ["Method", "Signature / Returns", "Description"],
  [
    ["<code>GenServer.startLink</code>", "<code>(handler, initArg?, opts?) =&gt; GenServerRef</code>", "Starts and links a GenServer; throws on startup error."],
    ["<code>GenServer.start</code>", "<code>(handler, initArg?, opts?) =&gt; GenServerRef</code>", "Starts an unlinked GenServer."],
    ["<code>GenServer.call</code>", "<code>(target, msg, timeoutMs?) =&gt; Reply</code>", "Synchronous request (default timeout 5000ms)."],
    ["<code>GenServer.cast</code>", "<code>(target, msg) =&gt; void</code>", "Asynchronous fire-and-forget message."],
    ["<code>GenServer.stop</code>", "<code>(target, reason?, timeoutMs?) =&gt; void</code>", "Stops the server cleanly (default reason <code>\"normal\"</code>)."],
    ["<code>GenServer.whereis</code>", "<code>(name | { name, node } | { global }) =&gt; GenServerRef | null</code>", "Resolves a registered server or returns <code>null</code>."],
    ["<code>GenServer.reply</code>", "<code>(from, value) =&gt; void</code> or <code>(reply, state, opts?)</code>", "Sends a deferred reply to a <code>GenServerFrom</code> handle, or constructs a <code>{ reply, state }</code> return object."],
    ["<code>GenServer.noreply</code>", "<code>(state, opts?) =&gt; { noreply: state, ... }</code>", "Constructs a noreply callback return value with optional <code>continue</code>, <code>timeout</code>, or <code>hibernate</code>."],
    ["<code>GenServer.stopResult</code>", "<code>(reason, state, reply?)</code>", "Constructs a stop return value from a callback."],
    ["<code>GenServer.childSpec</code>", "<code>(handler, initArg?, opts?) =&gt; ChildSpec</code>", "Creates a child spec for <code>Supervisor</code> or <code>DynamicSupervisor</code>."],
  ]
)}

${h3("GenServerStartOptions")}
${table(
  ["Option", "Type", "Default", "Description"],
  [
    ["<code>name</code>", "<code>string</code>", "—", "Register locally on this node."],
    ["<code>global</code>", "<code>string</code>", "—", "Register globally across the cluster via OTP <code>global</code>."],
    ["<code>timeout</code>", "<code>number</code>", "<code>5000</code>", "Startup timeout in milliseconds."],
    ["<code>id</code>", "<code>string</code>", "auto", "Child ID when used in <code>childSpec</code>."],
    ["<code>restart</code>", "<code>\"permanent\" | \"transient\" | \"temporary\"</code>", "<code>\"permanent\"</code>", "Supervision restart policy."],
    ["<code>shutdown</code>", "<code>number | \"brutal_kill\" | \"infinity\"</code>", "<code>5000</code>", "Graceful termination timeout in ms."],
  ]
)}

${h3("GenServerActionOptions")}
<p>
  Accepted on <code>init</code>, <code>GenServer.reply</code>, and <code>GenServer.noreply</code>:
</p>
<ul>
  <li><code>continue?: unknown</code> — immediately invokes <code>handleContinue(arg, state)</code> before reading the next mailbox message.</li>
  <li><code>timeout?: number</code> — delivers <code>"timeout"</code> to <code>handleInfo</code> after <code>timeout</code> ms of inactivity.</li>
  <li><code>hibernate?: boolean</code> — puts the process into BEAM hibernation to minimize idle memory.</li>
</ul>

${h2("Supervisor")}
<p>
  Genuine OTP <code>-behaviour(supervisor)</code> for fixed child trees.
</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Supervisor.startLink(opts)</code>", "<code>SupervisorRef</code>", "Starts and links a supervisor with <code>{ strategy?, maxRestarts?, maxSeconds?, name?, children }</code>."],
    ["<code>Supervisor.start(opts)</code>", "<code>SupervisorRef</code>", "Starts an unlinked supervisor."],
    ["<code>Supervisor.childSpec(opts)</code>", "<code>ChildSpec</code>", "Creates a nested supervisor child spec (<code>type: \"supervisor\"</code>)."],
    ["<code>ref.whichChildren()</code>", "<code>SupervisorChildInfo[]</code>", "Returns <code>{ id, pid, type, restart }</code> for every child."],
    ["<code>ref.countChildren()</code>", "<code>SupervisorCounts</code>", "Returns <code>{ specs, active, supervisors, workers }</code>."],
    ["<code>ref.startChild(spec)</code>", "<code>Pid</code>", "Adds and starts a child under this supervisor."],
    ["<code>ref.terminateChild(id)</code>", "<code>void</code>", "Stops child <code>id</code> without deleting its spec."],
    ["<code>ref.restartChild(id)</code>", "<code>Pid</code>", "Restarts a previously terminated child <code>id</code>."],
    ["<code>ref.deleteChild(id)</code>", "<code>void</code>", "Deletes a stopped child spec by <code>id</code>."],
    ["<code>ref.stop(reason?)</code> / <code>ref.alive()</code>", "<code>void</code> / <code>boolean</code>", "Stops the supervisor tree or checks liveness."],
  ]
)}

${h2("DynamicSupervisor")}
<p>
  Starts and stops children on demand at runtime using <code>one_for_one</code> restarts.
</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>DynamicSupervisor.startLink(opts?)</code>", "<code>DynamicSupervisorRef</code>", "Options: <code>{ name?, maxRestarts?, maxSeconds?, maxChildren? }</code>."],
    ["<code>DynamicSupervisor.start(opts?)</code>", "<code>DynamicSupervisorRef</code>", "Starts an unlinked dynamic supervisor."],
    ["<code>DynamicSupervisor.childSpec(opts?)</code>", "<code>ChildSpec</code>", "Creates a supervisor child spec to embed inside a parent supervisor."],
    ["<code>ref.startChild(childSpec)</code>", "<code>Pid</code>", "Starts a new supervised child process."],
    ["<code>ref.terminateChild(pidOrRefOrId)</code>", "<code>void</code>", "Terminates a running dynamic child."],
    ["<code>ref.whichChildren()</code> / <code>ref.countChildren()</code>", "info / counts", "Inspect active dynamic children."],
    ["<code>ref.stop(reason?)</code> / <code>ref.alive()</code>", "<code>void</code> / <code>boolean</code>", "Stops the dynamic supervisor or checks liveness."],
  ]
)}

${h2("Application")}
<p>
  Top-level helper for starting an application's supervision tree (optionally prepending a
  <code>Cluster</code> supervisor child).
</p>

${codeBlock(
`import { Application, Cluster, Cache } from "sunbeam";

const app = Application.start({
  name: "shop_app",
  strategy: "one_for_one",
  cluster: {
    local: Cluster.Strategy.LocalEpmd({ prefix: "shop_" }),
  },
  children: [
    Cache.childSpec({ name: "catalog", ttlMs: 30_000 }),
  ],
});

// Later:
app.stop();`,
  "ts"
)}

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Application.start(opts)</code>", "<code>{ supervisor: SupervisorRef, stop(reason?) }</code>", "Starts the top-level supervisor; if <code>opts.cluster</code> is provided, starts <code>Cluster</code> first."],
    ["<code>Application.stop(appOrName, reason?)</code>", "<code>void</code>", "Stops a running application cleanly."],
  ]
)}

${admonition(
  "note",
  "Error handling",
  `<p>Startup and call failures throw standard JavaScript <code>Error</code> objects with readable messages (for example timeouts, <code>noproc</code>, or invalid options) instead of returning raw Erlang <code>{error, Reason}</code> tuples.</p>`
)}
`,
};
