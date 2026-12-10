import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "gen-server",
  title: "GenServer",
  group: "Getting Started",
  description:
    "Build typed OTP GenServer processes in TypeScript using defineServer or GenServer, with handleContinue, timeouts, and remote calls.",
  body: `
<p>
  A <code>GenServer</code> (generic server) is a BEAM process that holds state and processes messages one
  at a time. It handles synchronous requests (<code>call</code>), asynchronous fire-and-forget messages
  (<code>cast</code>), raw process messages (<code>handleInfo</code>), post-init work
  (<code>handleContinue</code>), inactivity timeouts, shutdown hooks (<code>terminate</code>), and live
  code upgrades (<code>codeChange</code>).
</p>
<p>
  Every server runs on Erlang/OTP's real <code>gen_server</code> behavior, and all messages and replies
  are plain TypeScript values.
</p>

${h2("Defining a typed server with defineServer")}
<p>
  The cleanest way to write a <code>GenServer</code> in <code>sunbeam</code> is <code>defineServer</code>.
  Instead of switching on tagged message objects by hand, you declare named <code>calls</code>
  (synchronous) and <code>casts</code> (asynchronous) methods directly:
</p>

${codeBlock(
`import { defineServer } from "sunbeam";

const Counter = defineServer({
  init: (start: number) => start,
  calls: {
    get: (state) => [state, state],
    inc: (state, by: number) => [state + by, state + by],
  },
  casts: {
    reset: () => 0,
  },
});

const c = Counter.startLink(10, { name: "counter" });

console.log(c.get());    // 10
console.log(c.inc(5));   // 15
c.reset();
console.log(c.get());    // 0

c.stop();`,
  "ts"
)}

<p>Save and run this file with <code>sb</code> to see:</p>

${codeBlock(
`10
15
0`,
  "text"
)}

<p>
  Notice how <code>defineServer</code> works anywhere you address a server:
</p>
<ul>
  <li><code>Counter.childSpec(10, { name: "counter" })</code> plugs straight into a <code>Supervisor</code> or <code>Application.start</code>.</li>
  <li><code>Counter.connect("counter")</code> returns a typed handle to an already-running local server.</li>
  <li><code>Counter.remote("counter", "app@host").inc(5)</code> calls the server on another node over Distributed Erlang with the exact same typed methods.</li>
</ul>

${h2("Using a class or plain GenServer object")}
<p>
  When you want direct control over the raw <code>GenServer</code> callbacks (or want a class with
  methods), implement <code>GenServer&lt;State, Call, Cast&gt;</code> and use the helper builders
  <code>GenServer.reply(value, state)</code> and <code>GenServer.noreply(state)</code>:
</p>

${codeBlock(
`import { GenServer, type GenServerFrom } from "sunbeam";

type CallMsg = { type: "get" } | { type: "inc"; by: number };
type CastMsg = { type: "add"; by: number };

class Counter implements GenServer<number, CallMsg, CastMsg> {
  init(initial: number) {
    return { ok: initial };
  }

  handleCall(msg: CallMsg, _from: GenServerFrom, count: number) {
    if (msg.type === "inc") {
      return GenServer.reply(count + msg.by, count + msg.by);
    }
    return GenServer.reply(count, count);
  }

  handleCast(msg: CastMsg, count: number) {
    return GenServer.noreply(count + msg.by);
  }
}

const ref = GenServer.startLink(Counter, 10, { name: "counter" });
console.log(ref.call({ type: "inc", by: 5 }));
ref.cast({ type: "add", by: 20 });
console.log(GenServer.call("counter", { type: "get" }));
ref.stop();`,
  "ts"
)}

${codeBlock(
`15
35`,
  "text"
)}

<p>
  You can also pass a plain object literal typed as <code>GenServer&lt;State, Call, Cast&gt;</code>
  instead of a class.
</p>

${h2("Callback return shapes")}
${table(
  ["Callback", "Accepted return shapes"],
  [
    ["<code>init(arg)</code>", "<code>{ ok: state, continue?, timeout?, hibernate? }</code>, <code>{ stop: reason }</code>, <code>{ ignore: true }</code>, or <code>state</code>"],
    ["<code>handleCall(msg, from, state)</code>", "<code>GenServer.reply(val, state, opts?)</code>, <code>[val, state]</code>, <code>GenServer.noreply(state, opts?)</code>, or <code>GenServer.stopResult(reason, state, reply?)</code>"],
    ["<code>handleCast(msg, state)</code>", "<code>GenServer.noreply(state, opts?)</code>, <code>GenServer.stopResult(reason, state)</code>, or <code>newState</code>"],
    ["<code>handleInfo(msg, state)</code>", "<code>GenServer.noreply(state, opts?)</code>, <code>GenServer.stopResult(reason, state)</code>, or <code>newState</code>"],
    ["<code>handleContinue(arg, state)</code>", "<code>GenServer.noreply(state, opts?)</code>, <code>GenServer.stopResult(reason, state)</code>, or <code>newState</code>"],
    ["<code>codeChange(oldVsn, state, extra)</code>", "<code>{ ok: newState }</code> or <code>newState</code>"],
    ["<code>terminate(reason, state)</code>", "Optional cleanup hook returning <code>void</code>"],
  ]
)}

${h2("handleContinue and inactivity timeouts")}
<p>
  To finish <code>init</code> quickly without blocking the parent supervisor, return
  <code>{ ok: state, continue: arg }</code>. OTP immediately invokes <code>continue</code> (in
  <code>defineServer</code>) or <code>handleContinue</code> (on a <code>GenServer</code> class) before
  processing any incoming messages.
</p>
<p>
  You can also pass <code>timeout: ms</code> on any transition; if no message arrives within
  <code>ms</code> milliseconds, OTP delivers <code>"timeout"</code> to <code>info</code> /
  <code>handleInfo</code>. Passing <code>hibernate: true</code> compacts the process heap while idle.
</p>

${codeBlock(
`import { defineServer, GenServer, Process } from "sunbeam";

const Loader = defineServer({
  init: (source: string) => ({
    ok: { source, loaded: false },
    continue: "load_data",
  }),
  continue: (_step, state) =>
    GenServer.noreply({ ...state, loaded: true }, { timeout: 50 }),
  calls: {
    status: (state) => [state, state],
  },
  info: (msg, state) => {
    if (msg === "timeout") {
      console.log("Idle timeout reached for", state.source);
    }
    return state;
  },
});

const srv = Loader.startLink("config.json");
console.log(srv.status());
Process.sleep(80);
srv.stop();`,
  "ts"
)}

${codeBlock(
`{ source: 'config.json', loaded: true }
Idle timeout reached for config.json`,
  "text"
)}

${h2("handleInfo and deferred replies")}
<p>
  Messages sent with <code>Process.send</code> arrive in <code>handleInfo(msg, state)</code>. If a
  <code>handleCall</code> wants to offload slow work without blocking other callers, return
  <code>GenServer.noreply(state)</code> and answer later from a spawned process with
  <code>GenServer.reply(from, value)</code>:
</p>

${codeBlock(
`import { GenServer, Process, type GenServerFrom } from "sunbeam";

class LookupServer implements GenServer<number> {
  init() {
    return { ok: 0 };
  }

  handleCall(msg: { key: string }, from: GenServerFrom, count: number) {
    Process.spawn(() => {
      Process.sleep(20);
      GenServer.reply(from, \`value-for-\${msg.key}\`);
    });
    return GenServer.noreply(count + 1);
  }
}

const srv = GenServer.startLink(LookupServer);
console.log(srv.call({ key: "abc" }));
srv.stop();`,
  "ts"
)}

${codeBlock(
`value-for-abc`,
  "text"
)}

${admonition(
  "note",
  "Note",
  `<p>Starting a server directly with <code>startLink</code> links it to the calling process. In real applications, start your servers under a <code>Supervisor</code> or <code>Application.start</code> so they restart automatically if they crash. That is the topic of the next chapter.</p>`
)}
`,
};
