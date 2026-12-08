import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "ets-and-registry",
  title: "ETS and Registry",
  group: "Getting Started",
  description:
    "Store shared in-memory key-value data in ETS tables and map dynamic keys to live processes with Registry.",
  body: `
<p>
  A <code>GenServer</code> processes one message at a time, which is great for serialized state transitions
  but can become a bottleneck for heavy concurrent reads. Erlang Term Storage (<code>ETS</code>) provides
  shared in-memory tables that any process on the same node can read and write concurrently.
</p>
<p>
  <code>Registry</code> builds on ETS and process monitors to let you look up processes by arbitrary keys
  or publish messages to groups of local subscribers.
</p>

${h2("Creating and using an ETS table")}
<p>
  Create a typed table with <code>ETS.new&lt;K, V&gt;(opts?)</code>:
</p>

${codeBlock(
`import { ETS } from "tsbeam";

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
`import { ETS, Task } from "tsbeam";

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

${table(
  ["Option or method", "Description"],
  [
    ["<code>type</code>", "<code>\"set\"</code> (default), <code>\"ordered_set\"</code>, <code>\"bag\"</code>, or <code>\"duplicate_bag\"</code>."],
    ["<code>access</code>", "<code>\"public\"</code> (default), <code>\"protected\"</code>, or <code>\"private\"</code>."],
    ["<code>get</code>, <code>set</code>, <code>put</code>, <code>has</code>, <code>delete</code>", "Basic key-value operations."],
    ["<code>keys</code>, <code>values</code>, <code>entries</code>, <code>size</code>", "Inspect table contents."],
    ["<code>clear</code>, <code>drop</code>", "Remove all rows or delete the table."],
    ["<code>updateCounter(k, incr, default?)</code>", "Atomically increment or decrement an integer entry."],
  ]
)}

${h2("Process lookup with Registry")}
<p>
  Local process names registered with <code>Process.register</code> are fixed strings. When you want to
  index workers by dynamic keys like <code>"room:lobby"</code> or <code>"user:42"</code>, start a
  <code>Registry</code>. Each entry is tied to the registering process: if that process exits, the
  registry removes its entries automatically.
</p>

${codeBlock(
`import { Registry, Process } from "tsbeam";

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

${h2("Local pubsub with duplicate keys")}
<p>
  With <code>keys: "duplicate"</code>, multiple processes can register under the same key. Calling
  <code>dispatch(key, fn)</code> passes all current subscribers for that key to your callback:
</p>

${codeBlock(
`import { Registry, Process } from "tsbeam";

const pubsub = Registry.startLink<string, string>({
  name: "events",
  keys: "duplicate",
});

for (const name of ["alice", "bob"]) {
  Process.spawn(() => {
    Registry.register("events", "news", name);
    const msg = Process.receive(5000);
    console.log(name, "got:", msg);
  });
}

Process.sleep(20);

pubsub.dispatch("news", (entries) => {
  for (const { pid } of entries) {
    Process.send(pid, "hello subscribers");
  }
});

Process.sleep(20);
pubsub.stop();`,
  "ts"
)}

${codeBlock(
`alice got: hello subscribers
bob got: hello subscribers`,
  "text"
)}

${admonition(
  "note",
  "Note",
  `<p>You can place <code>Registry.childSpec({ name: "workers", keys: "unique" })</code> inside a <code>Supervisor</code> so the registry starts before any workers that depend on it.</p>`
)}

<p>
  Up to this point everything has run on a single BEAM node. In the next chapter, we connect multiple
  nodes into a cluster.
</p>
`,
};
