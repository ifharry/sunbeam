import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "ets-and-registry",
  title: "ETS & Process Registry",
  group: "BEAM & OTP Concurrency",
  description:
    "Use typed ETS shared in-memory tables with lock-free read/write concurrency and atomic counters, plus Registry for dynamic process lookup and pubsub dispatch.",
  lead:
    "While a <code>GenServer</code> serializes messages through one process mailbox, <strong>ETS</strong> (Erlang Term Storage) gives you lock-free, constant-time in-memory tables shared across all processes on a node — and <strong>Registry</strong> maps dynamic keys to live processes with automatic cleanup on exit.",
  body: `
${h2("Typed ETS Tables")}
<p>
  <code>ETS.new&lt;K, V&gt;(opts?)</code> creates a real Erlang ETS table with a clean, Map-like TypeScript API.
  By enabling <code>readConcurrency</code> and <code>writeConcurrency: "auto"</code>, dozens of BEAM processes
  can read and mutate entries concurrently across 16+ CPU cores without a single-process bottleneck:
</p>

${codeBlock(
`import { ETS } from "tsbeam";

interface Session {
  userId: string;
  role: "admin" | "member";
  expiresAt: number;
}

const sessions = ETS.new<string, Session>({
  name: "active_sessions",
  type: "set",
  access: "public",
  readConcurrency: true,
  writeConcurrency: "auto",
});

sessions.set("tok_abc", {
  userId: "u_42",
  role: "admin",
  expiresAt: Date.now() + 3_600_000,
});

console.log("Has token?", sessions.has("tok_abc")); // true
console.log("Session:", sessions.get("tok_abc"));
console.log("Size:", sessions.size);                // 1

// Another module or process can open the named table directly:
const sameTable = ETS.open<string, Session>("active_sessions")!;
console.log("Keys:", sameTable.keys());             // ["tok_abc"]

sessions.delete("tok_abc");
sessions.drop(); // Destroy the ETS table when no longer needed`,
  "ts",
  "src/ets_cache.ts"
)}

${h3("Atomic Counters with updateCounter")}
<p>
  Need ultra-fast rate limiters, metrics, or sequence generators? <code>table.updateCounter(key, incr, defaultVal?)</code>
  performs an atomic increment directly inside ETS without locking a GenServer:
</p>

${codeBlock(
`import { ETS, Task } from "tsbeam";

const counters = ETS.new<string, number>({
  name: "metrics",
  writeConcurrency: "auto",
});

// Increment from 8 concurrent BEAM tasks simultaneously
Task.asyncStream(
  Array.from({ length: 1000 }, (_, i) => i),
  () => counters.updateCounter("requests", 1, 0),
  { maxConcurrency: 8 }
);

console.log("Total requests:", counters.get("requests")); // 1000`,
  "ts",
  "src/ets_counters.ts"
)}

${table(
  ["Option / Method", "Details"],
  [
    ["<code>type</code>", "<code>\"set\"</code> (default), <code>\"ordered_set\"</code> (sorted keys), <code>\"bag\"</code>, or <code>\"duplicate_bag\"</code>."],
    ["<code>access</code>", "<code>\"public\"</code> (any process R/W), <code>\"protected\"</code> (owner W, any R), or <code>\"private\"</code> (owner only)."],
    ["<code>readConcurrency</code> / <code>writeConcurrency</code>", "<code>true</code> / <code>\"auto\"</code> optimizes ETS internal locks for multi-core workloads."],
    ["<code>get / set / put / has / delete</code>", "O(1) hash-table operations (O(log N) for <code>ordered_set</code>)."],
    ["<code>entries / keys / values / size / clear / drop</code>", "Full inspection and lifecycle management."],
    ["<code>updateCounter(key, incr, defaultVal?)</code>", "Atomic integer increment/decrement inside ETS."],
  ]
)}

${h2("Process Registry & Local PubSub")}
<p>
  Erlang's built-in process registry only accepts static string/atom names, which isn't suitable for dynamic
  entities like <code>"room:lobby"</code> or <code>"tenant:9812"</code>.
  <code>Registry</code> solves this by combining an ETS table with OTP process monitors:
</p>
<ul>
  <li><strong>Automatic cleanup</strong> — if a registered process crashes or exits, its entries vanish automatically.</li>
  <li><strong>Unique mode</strong> (<code>keys: "unique"</code>) — map each dynamic key to at most one process (ideal for named entity workers).</li>
  <li><strong>Duplicate mode</strong> (<code>keys: "duplicate"</code>) — allow many processes to subscribe to the same topic key and fan out events via <code>dispatch</code> (local PubSub!).</li>
</ul>

${h3("Unique Keys: Dynamic Process Lookup")}
${codeBlock(
`import { Registry, Process } from "tsbeam";

const reg = Registry.startLink<string, { role: string }>({
  name: "workers_registry",
  keys: "unique",
});

const workerPid = Process.spawn(() => {
  Registry.register("workers_registry", "job:42", { role: "encoder" });
  const msg = Process.receive(5000);
  console.log("Worker got:", msg);
});

Process.sleep(20);
const matches = reg.lookup("job:42");
console.log("Found:", matches.length, matches[0]?.value); // 1 { role: "encoder" }

if (matches[0]) {
  Process.send(matches[0].pid, { action: "start" });
}`,
  "ts",
  "src/registry_unique.ts"
)}

${h3("Duplicate Keys: Topic PubSub with dispatch")}
${codeBlock(
`import { Registry, Process } from "tsbeam";

const pubsub = Registry.startLink<string, string>({
  name: "chat_pubsub",
  keys: "duplicate",
});

// Two processes subscribe to the same topic "room:general"
for (const name of ["alice", "bob"]) {
  Process.spawn(() => {
    Registry.register("chat_pubsub", "room:general", name);
    const event = Process.receive(5000);
    console.log(\`[\${name}] received:\`, event);
  });
}

Process.sleep(25);

// Broadcast to all subscribers in "room:general"
pubsub.dispatch("room:general", (entries) => {
  for (const { pid, value: subscriber } of entries) {
    Process.send(pid, { room: "general", to: subscriber, text: "Hello BEAM!" });
  }
});`,
  "ts",
  "src/registry_pubsub.ts"
)}

${callout(
  "important",
  "Supervise Your Registries",
  `<p>Include <code>Registry.childSpec({ name: "workers_registry", keys: "unique" })</code> at the top of your application's <code>Supervisor</code> children list (often with <code>strategy: "rest_for_one"</code>) so the registry is always alive before workers register themselves.</p>`
)}
`,
};
