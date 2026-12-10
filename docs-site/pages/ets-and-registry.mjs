import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "ets-and-registry",
  title: "ETS, Cache, and PubSub",
  group: "Getting Started",
  description:
    "Store shared in-memory data in ETS tables and TTL-aware Caches, look up dynamic processes with Registry, and broadcast topics with PubSub.",
  body: `
<p>
  A <code>GenServer</code> processes one message at a time, which is great for serialized state transitions
  but can become a bottleneck for heavy concurrent reads. Erlang Term Storage (<code>ETS</code>) provides
  shared in-memory tables that any process on the same node can read and write concurrently.
</p>
<p>
  <code>sunbeam</code> also includes three higher-level tools built on ETS and OTP process groups:
  <code>Cache</code> (TTL-aware ETS cache), <code>Registry</code> (local dynamic process lookup), and
  <code>PubSub</code> (cluster-wide topic broadcast).
</p>

${h2("Creating and using an ETS table")}
<p>
  Create a typed table with <code>ETS.new&lt;K, V&gt;(opts?)</code>:
</p>

${codeBlock(
`import { ETS } from "sunbeam";

interface Session {
  userId: string;
  role: string;
}

const sessions = ETS.new<string, Session>({
  name: "sessions",
  type: "set",
  access: "public",
  readConcurrency: true,
  writeConcurrency: "auto",
});

sessions.set("tok_1", { userId: "42", role: "admin" });
console.log(sessions.get("tok_1"));
console.log("Size:", sessions.size);

// Another file can open the same named table
const handle = ETS.open<string, Session>("sessions")!;
console.log("Keys:", handle.keys());

sessions.delete("tok_1");
sessions.drop();`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`{ userId: '42', role: 'admin' }
Size: 1
Keys: [ 'tok_1' ]`,
  "text"
)}

${h3("Atomic counters")}
<p>
  Use <code>updateCounter(key, increment, defaultVal?)</code> to increment an integer atomically across
  concurrent processes:
</p>

${codeBlock(
`import { ETS, Task } from "sunbeam";

const metrics = ETS.new<string, number>({ writeConcurrency: "auto" });

Task.asyncStream(
  Array.from({ length: 100 }, (_, i) => i),
  () => metrics.updateCounter("hits", 1, 0),
  { maxConcurrency: 8 }
);

console.log("Total hits:", metrics.get("hits"));
metrics.drop();`,
  "ts"
)}

${codeBlock(
`Total hits: 100`,
  "text"
)}

${h2("TTL caching with Cache")}
<p>
  When you want an ETS cache with automatic entry expiration, compute-on-miss (<code>fetch</code>), and
  hit/miss statistics, use <code>Cache</code> (which runs a supervised background sweeper):
</p>

${codeBlock(
`import { Cache, Process } from "sunbeam";

const cache = Cache.startLink<string, string>({
  name: "profiles",
  ttlMs: 200,
  sweepIntervalMs: 100,
});

// Compute and cache on first call; return cached value on second call
const v1 = cache.fetch("user:1", () => "Ada Lovelace");
const v2 = cache.fetch("user:1", () => "never called");
console.log(v1, "|", v2, "| stats:", cache.stats());

// Override TTL per entry
cache.set("temp", "short-lived", 40);
Process.sleep(60);
console.log("temp after expiry:", cache.get("temp"));

cache.stop();`,
  "ts"
)}

${codeBlock(
`Ada Lovelace | Ada Lovelace | stats: { size: 1, hits: 1, misses: 1, evictions: 0 }
temp after expiry: undefined`,
  "text"
)}

<p>
  Add a cache to your supervision tree with <code>Cache.childSpec({ name: "profiles", ttlMs: 60_000 })</code>.
</p>

${h2("Process lookup with Registry")}
<p>
  Local process names registered with <code>Process.register</code> are fixed strings. When you want to
  index workers by dynamic keys like <code>"room:lobby"</code> or <code>"user:42"</code>, start a
  <code>Registry</code>. Each entry is tied to the registering process: if that process exits, the
  registry removes its entries automatically.
</p>

${codeBlock(
`import { Registry, Process } from "sunbeam";

const reg = Registry.startLink<string, { role: string }>({
  name: "workers",
  keys: "unique",
});

Process.spawn(() => {
  Registry.register("workers", "job:42", { role: "encoder" });
  const msg = Process.receive(5000);
  console.log("Worker received:", msg);
});

Process.sleep(20);

const entries = reg.lookup("job:42");
console.log("Lookup:", entries.length, entries[0]?.value);
if (entries[0]) {
  Process.send(entries[0].pid, "start");
}

Process.sleep(20);
reg.stop();`,
  "ts"
)}

${codeBlock(
`Lookup: 1 { role: 'encoder' }
Worker received: start`,
  "text"
)}

${h2("Topic broadcasting with PubSub")}
<p>
  <code>PubSub</code> provides topic-based publish/subscribe backed by OTP's distributed <code>pg</code>
  process groups. It works identically on a single node and across a multi-node cluster, with no external
  broker:
</p>

${codeBlock(
`import { PubSub, Process } from "sunbeam";

for (const name of ["alice", "bob"]) {
  Process.spawn(() => {
    PubSub.subscribe("room:general");
    const msg = Process.receive(5000);
    console.log(name, "got:", msg);
  });
}

Process.sleep(20);
console.log("Subscribers:", PubSub.subscribers("room:general").length);

PubSub.broadcast("room:general", { from: "system", text: "Welcome" });
Process.sleep(20);`,
  "ts"
)}

${codeBlock(
`Subscribers: 2
alice got: { from: 'system', text: 'Welcome' }
bob got: { from: 'system', text: 'Welcome' }`,
  "text"
)}

${table(
  ["PubSub method", "Purpose"],
  [
    ["<code>PubSub.subscribe(topic, pid?)</code>", "Subscribe the current process (or <code>pid</code>) to <code>topic</code>."],
    ["<code>PubSub.unsubscribe(topic, pid?)</code>", "Unsubscribe from <code>topic</code>."],
    ["<code>PubSub.broadcast(topic, msg)</code>", "Send <code>msg</code> to every subscriber across all connected nodes."],
    ["<code>PubSub.broadcastFrom(fromPid, topic, msg)</code>", "Send <code>msg</code> to every subscriber except <code>fromPid</code>."],
    ["<code>PubSub.subscribers(topic)</code>", "Return all subscriber PIDs across the cluster."],
  ]
)}

${admonition(
  "note",
  "Note",
  `<p>You can also use <code>Registry</code> with <code>keys: "duplicate"</code> and <code>dispatch(key, fn)</code> when you want node-local pubsub with per-subscriber metadata.</p>`
)}

<p>
  Up to this point everything has run on a single BEAM node. In the next chapter, we connect multiple
  nodes into a cluster.
</p>
`,
};
