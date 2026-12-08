import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "gen-server",
  title: "GenServer",
  group: "Getting Started",
  description:
    "Build stateful OTP GenServer processes step-by-step in TypeScript using classes or plain objects.",
  body: `
<p>
  A <code>GenServer</code> (generic server) is a BEAM process that holds state and processes messages one
  at a time. It handles synchronous requests (<code>call</code>), asynchronous fire-and-forget messages
  (<code>cast</code>), raw process messages (<code>handleInfo</code>), shutdown hooks
  (<code>terminate</code>), and live code upgrades (<code>codeChange</code>).
</p>
<p>
  Every <code>tsbeam</code> <code>GenServer</code> runs on Erlang/OTP's real <code>gen_server</code>
  behavior. Messages and replies are normal TypeScript values — you do not need Erlang tuples or atoms.
</p>

${h2("Building a counter GenServer")}
<p>
  Let's build a small stateful counter step by step. Start by defining the message types and a class that
  implements <code>GenServer&lt;State, Call, Cast&gt;</code>:
</p>

${codeBlock(
`import { GenServer, type GenServerFrom } from "tsbeam";

type CallMsg = { type: "get" } | { type: "inc"; by: number };
type CastMsg = { type: "add"; by: number };

class Counter implements GenServer<number, CallMsg, CastMsg> {
  init(initial: number) {
    return { ok: initial };
  }

  handleCall(msg: CallMsg, _from: GenServerFrom, count: number) {
    if (msg.type === "inc") {
      const next = count + msg.by;
      return { reply: next, state: next };
    }
    return { reply: count, state: count };
  }

  handleCast(msg: CastMsg, count: number) {
    return { noreply: count + msg.by };
  }
}`,
  "ts"
)}

<p>Now start the server with <code>GenServer.startLink</code> and interact with it:</p>

${codeBlock(
`const counter = GenServer.startLink(Counter, 10, { name: "counter" });

console.log(counter.call({ type: "get" }));
console.log(counter.call({ type: "inc", by: 5 }));

counter.cast({ type: "add", by: 20 });
console.log(GenServer.call("counter", { type: "get" }));

counter.stop();`,
  "ts"
)}

<p>Save and run this file to see:</p>

${codeBlock(
`10
15
35`,
  "text"
)}

<p>Notice two things:</p>
<ul>
  <li><code>call</code> blocks until <code>handleCall</code> returns a reply.</li>
  <li><code>cast</code> returns immediately without waiting. Because messages are processed in order, the <code>get</code> call right after <code>cast</code> sees the updated value <code>35</code>.</li>
</ul>

${h2("Using a plain object instead of a class")}
<p>
  If you prefer not to use classes, you can pass a plain object literal typed with <code>GenServer</code>
  directly to <code>GenServer.startLink</code>:
</p>

${codeBlock(
`import { GenServer } from "tsbeam";

const AuditLog: GenServer<string[], { type: "list" }, { type: "log"; entry: string }> = {
  init(seed: string[] = []) {
    return { ok: [...seed] };
  },

  handleCall(_msg, _from, entries) {
    return [entries, entries];
  },

  handleCast(msg, entries) {
    return [...entries, msg.entry];
  },
};

const log = GenServer.startLink(AuditLog, ["started"]);
log.cast({ type: "log", entry: "user signed in" });
console.log(log.call({ type: "list" }));
log.stop();`,
  "ts"
)}

${codeBlock(
`[ 'started', 'user signed in' ]`,
  "text"
)}

${h2("Callback return values")}
<p>
  Callbacks accept either explicit objects or short forms:
</p>

${table(
  ["Callback", "Accepted return shapes"],
  [
    ["<code>init(arg)</code>", "<code>{ ok: state }</code>, <code>{ stop: reason }</code>, <code>{ ignore: true }</code>, or <code>state</code>"],
    ["<code>handleCall(msg, from, state)</code>", "<code>{ reply, state }</code>, <code>[reply, state]</code>, <code>{ noreply: state }</code>, <code>{ stop: reason, reply, state }</code>, or <code>{ stop: reason, state }</code>"],
    ["<code>handleCast(msg, state)</code>", "<code>{ noreply: state }</code>, <code>{ stop: reason, state }</code>, or <code>newState</code>"],
    ["<code>handleInfo(msg, state)</code>", "<code>{ noreply: state }</code>, <code>{ stop: reason, state }</code>, or <code>newState</code>"],
    ["<code>codeChange(oldVsn, state, extra)</code>", "<code>{ ok: newState }</code> or <code>newState</code>"],
    ["<code>terminate(reason, state)</code>", "Optional cleanup hook returning <code>void</code>"],
  ]
)}

${h2("handleInfo and deferred replies")}
<p>
  Messages sent with <code>Process.send</code> arrive in <code>handleInfo(msg, state)</code> rather than
  <code>handleCall</code> or <code>handleCast</code>.
</p>
<p>
  If a <code>handleCall</code> needs to do slow work without blocking other callers, return
  <code>{ noreply: state }</code> and answer later from a spawned process using
  <code>GenServer.reply(from, value)</code>:
</p>

${codeBlock(
`import { GenServer, Process, type GenServerFrom } from "tsbeam";

class LookupServer implements GenServer<number> {
  init() {
    return { ok: 0 };
  }

  handleCall(msg: { key: string }, from: GenServerFrom, count: number) {
    Process.spawn(() => {
      Process.sleep(20);
      GenServer.reply(from, \`value-for-\${msg.key}\`);
    });
    return { noreply: count + 1 };
  }

  handleInfo(msg: unknown, count: number) {
    console.log("Received info:", msg);
    return { noreply: count };
  }
}

const srv = GenServer.startLink(LookupServer);
Process.send(srv, "ping");
console.log(srv.call({ key: "abc" }));
srv.stop();`,
  "ts"
)}

${codeBlock(
`Received info: ping
value-for-abc`,
  "text"
)}

${h2("Naming and addressing")}
<p>
  <code>GenServer.call</code>, <code>GenServer.cast</code>, <code>GenServer.stop</code>, and
  <code>GenServer.whereis</code> accept any of these targets:
</p>
<ul>
  <li>A <code>GenServerRef</code> returned by <code>startLink</code> or <code>whereis</code></li>
  <li>A raw <code>Pid</code></li>
  <li>A local string name (registered with <code>{ name: "counter" }</code>)</li>
  <li>A remote node target: <code>{ name: "counter", node: "app@host" }</code></li>
  <li>A cluster-wide global name (registered with <code>{ global: "counter" }</code>): <code>{ global: "counter" }</code></li>
</ul>

${admonition(
  "note",
  "Note",
  `<p>Starting a <code>GenServer</code> directly with <code>startLink</code> links it to the current process. In real applications, start your servers under a <code>Supervisor</code> so they restart automatically if they crash. That is the topic of the next chapter.</p>`
)}
`,
};
