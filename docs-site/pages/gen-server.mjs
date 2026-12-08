import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "gen-server",
  title: "GenServer",
  group: "BEAM & OTP Concurrency",
  description:
    "Build genuine Erlang/OTP gen_server processes in pure TypeScript using class implements GenServer or plain object literals — with zero otp:interop boilerplate.",
  lead:
    "<code>GenServer</code> is the workhorse of OTP applications: a stateful, isolated BEAM process that handles synchronous requests (<code>call</code>), asynchronous fire-and-forget messages (<code>cast</code>), raw mailbox messages (<code>handleInfo</code>), graceful shutdown (<code>terminate</code>), and live hot code upgrades (<code>codeChange</code>).",
  body: `
${h2("Zero Boilerplate, Genuine OTP gen_server")}
<p>
  Every <code>tsbeam</code> <code>GenServer</code> runs on a genuine Erlang/OTP 29 <code>-behaviour(gen_server)</code>
  process. Messages and replies are plain TypeScript values — objects, unions, arrays, numbers, strings, booleans —
  with <strong>zero</strong> Erlang tuple or atom wrappers required.
</p>
<p>
  <code>tsbeam</code> supports <strong>two equally ergonomic styles</strong>: a TypeScript <code>class</code>
  implementing <code>GenServer&lt;State, Call, Cast&gt;</code>, or a plain object literal typed with
  <code>GenServer&lt;State, Call, Cast&gt;</code>.
</p>

${h2("Style 1: Class Implementing GenServer")}
<p>
  When you pass a class constructor to <code>GenServer.startLink</code>, <code>tsbeam</code> instantiates
  <code>new Counter()</code> inside the OTP server process and invokes its lifecycle callbacks cleanly:
</p>

${codeBlock(
`import { GenServer, type GenServerFrom } from "tsbeam";

type CallMsg =
  | { type: "get" }
  | { type: "inc"; by: number }
  | { type: "reset" };

type CastMsg = { type: "add"; by: number };

class Counter implements GenServer<number, CallMsg, CastMsg> {
  init(initial: number) {
    return { ok: initial };
  }

  handleCall(msg: CallMsg, _from: GenServerFrom, count: number) {
    switch (msg.type) {
      case "get":
        return { reply: count, state: count };
      case "inc": {
        const next = count + msg.by;
        return { reply: next, state: next };
      }
      case "reset":
        return { reply: count, state: 0 };
    }
  }

  handleCast(msg: CastMsg, count: number) {
    return { noreply: count + msg.by };
  }

  terminate(reason: unknown, finalCount: number) {
    console.log("Counter shutting down:", reason, "final count =", finalCount);
  }
}

// Start locally registered as "counter" (no atom() wrapper needed!)
const ref = GenServer.startLink(Counter, 10, { name: "counter" });

console.log(ref.call({ type: "get" }));          // 10
console.log(ref.call({ type: "inc", by: 5 }));   // 15
ref.cast({ type: "add", by: 20 });
console.log(GenServer.call("counter", { type: "get" })); // 35

ref.stop();`,
  "ts",
  "src/counter_class.ts"
)}

${h2("Style 2: Plain Object Literal GenServer")}
<p>
  Prefer a functional/module style without classes? Pass a plain object literal directly to
  <code>GenServer.startLink</code> (or a factory function <code>() =&gt; handler</code>):
</p>

${codeBlock(
`import { GenServer } from "tsbeam";

type AuditCall = { type: "list" } | { type: "count" };
type AuditCast = { type: "record"; event: string };

const AuditLog: GenServer<string[], AuditCall, AuditCast> = {
  init(seed: string[] = []) {
    return { ok: [...seed] };
  },

  handleCall(msg, _from, entries) {
    if (msg.type === "list") return [entries, entries]; // [reply, state] tuple shorthand!
    return { reply: entries.length, state: entries };
  },

  handleCast(msg, entries) {
    return [...entries, msg.event]; // bare newState shorthand!
  },
};

const log = GenServer.startLink(AuditLog, ["boot"], { name: "audit_log" });
log.cast({ type: "record", event: "user:login" });
log.cast({ type: "record", event: "order:created" });

console.log(log.call({ type: "list" })); // ["boot", "user:login", "order:created"]`,
  "ts",
  "src/audit_log.ts"
)}

${h2("Ergonomic Callback Return Shapes")}
<p>
  Every callback accepts concise, idiomatic TypeScript return forms so you can pick the style that reads best:
</p>

${table(
  ["Callback", "Accepted Return Values"],
  [
    ["<code>init(arg)</code>", "<code>{ ok: state }</code> · <code>{ stop: reason }</code> · <code>{ ignore: true }</code> · bare <code>state</code>"],
    ["<code>handleCall(msg, from, state)</code>", "<code>{ reply, state }</code> · <code>[reply, state]</code> · <code>{ noreply: state }</code> · <code>{ noreply: true, state }</code> · <code>{ stop: reason, reply, state }</code> · <code>{ stop: reason, state }</code>"],
    ["<code>handleCast(msg, state)</code>", "<code>{ noreply: state }</code> · <code>{ stop: reason, state }</code> · bare <code>newState</code>"],
    ["<code>handleInfo(msg, state)</code>", "<code>{ noreply: state }</code> · <code>{ stop: reason, state }</code> · bare <code>newState</code>"],
    ["<code>codeChange(oldVsn, state, extra)</code>", "<code>{ ok: newState }</code> · bare <code>newState</code>"],
    ["<code>terminate(reason, state)</code>", "<code>void</code> (optional cleanup hook)"],
  ]
)}

${h2("handleInfo, Deferred Replies & GenServer.reply")}
<p>
  Raw messages sent to a GenServer's PID with <code>Process.send(ref, msg)</code> (or cluster broadcasts via
  <code>Cluster.pgBroadcast</code>) arrive in <code>handleInfo(msg, state)</code>.
</p>
<p>
  When a <code>handleCall</code> wants to offload slow work without blocking the GenServer's mailbox, return
  <code>{ noreply: state }</code> and reply asynchronously from a worker process using
  <code>GenServer.reply(from, value)</code>:
</p>

${codeBlock(
`import { GenServer, Process, type GenServerFrom } from "tsbeam";

class AsyncLookup implements GenServer<number> {
  init() {
    return { ok: 0 };
  }

  handleCall(msg: { key: string }, from: GenServerFrom, count: number) {
    // Delegate work to another BEAM process so this GenServer stays responsive
    Process.spawn(() => {
      Process.sleep(25);
      GenServer.reply(from, { key: msg.key, value: \`resolved-\${msg.key}\` });
    });
    return { noreply: count + 1 };
  }

  handleInfo(info: unknown, count: number) {
    console.log("Out-of-band info message:", info);
    return { noreply: count };
  }
}`,
  "ts",
  "src/async_reply.ts"
)}

${h2("Local, Remote & Global Addressing")}
<p>
  <code>GenServer.call</code>, <code>GenServer.cast</code>, <code>GenServer.stop</code>, and
  <code>GenServer.whereis</code> all accept flexible targets — local or across a distributed BEAM cluster:
</p>

${codeBlock(
`// 1. Direct GenServerRef returned by startLink / start / whereis
ref.call({ type: "get" });

// 2. Local registered string name
GenServer.call("counter", { type: "get" });

// 3. Named GenServer on a remote BEAM cluster node
GenServer.call({ name: "counter", node: "app@host2" }, { type: "inc", by: 1 });

// 4. Cluster-wide globally registered GenServer (started with { global: "singleton_counter" })
GenServer.startLink(Counter, 0, { global: "singleton_counter" });
GenServer.call({ global: "singleton_counter" }, { type: "get" });

// Look up any local or global server dynamically (returns GenServerRef | null)
const found = GenServer.whereis({ global: "singleton_counter" });
if (found && found.alive()) {
  found.cast({ type: "add", by: 3 });
}`,
  "ts",
  "src/addressing.ts"
)}

${callout(
  "note",
  "Automatic Cross-Node Marshaling",
  `<p>When calling a remote <code>{ name, node }</code> or <code>{ global }</code> GenServer, <code>tsbeam</code> automatically marshals JS objects, arrays, and primitives into pure Erlang terms over Distributed Erlang and unmarshals them back on the receiving node — zero local ETS references ever leak across nodes.</p>`
)}

${h2("Preparing for Supervision")}
<p>
  In production OTP apps, you rarely start GenServers standalone with <code>GenServer.startLink</code>.
  Instead, you describe them with <code>GenServer.childSpec(handler, initArg, opts)</code> and hand them to
  a <a href="supervisors.html">Supervisor</a> so crashes are automatically detected and recovered.
</p>
`,
};
