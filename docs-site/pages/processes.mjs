import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "processes",
  title: "Processes, Agents & Tasks",
  group: "BEAM & OTP Concurrency",
  description:
    "Spawn lightweight BEAM processes with Process.spawn, exchange messages with Process.send and Process.receive, manage simple state with Agent, and run multi-core parallel work with Task.async and Task.asyncStream.",
  lead:
    "On the BEAM, all code runs inside <strong>processes</strong>. BEAM processes are not OS threads — they are isolated, preemptively scheduled actors that take only a couple kilobytes of memory and spawn in microseconds.",
  body: `
${h2("Spawning Lightweight Processes")}
<p>
  Import <code>Process</code> from <code>"tsbeam"</code> (or <code>"tsbeam/process"</code>) to spawn
  lightweight BEAM processes, inspect process liveness, and exchange messages through mailboxes:
</p>

${codeBlock(
`import { Process } from "tsbeam";

const parent = Process.self();

const worker = Process.spawn(() => {
  const msg = Process.receive<{ from: typeof parent; value: number }>(5000);
  if (msg) {
    Process.send(msg.from, { doubled: msg.value * 2 });
  }
});

Process.send(worker, { from: parent, value: 21 });
const reply = Process.receive<{ doubled: number }>(5000);
console.log("Reply from worker:", reply); // { doubled: 42 }`,
  "ts",
  "src/processes.ts"
)}

${h3("Links, Monitors & Process Naming")}
<p>
  Processes are isolated by default: if a spawned process crashes, the parent keeps running. To react to
  failures, use <strong>links</strong> (bidirectional crash propagation) or <strong>monitors</strong>
  (unidirectional notifications):
</p>

${codeBlock(
`import { Process } from "tsbeam";

// Register a local name for a process (no atoms needed!)
const pid = Process.spawn(() => {
  const msg = Process.receive(5000);
  console.log("Named worker received:", msg);
});

Process.register("greeter", pid);
console.log("Alive?", Process.alive(pid));         // true
console.log("Found?", Process.whereis("greeter")); // Pid

// Send directly by string name
Process.send("greeter", { hello: "BEAM" });

// Monitor a process for exit
const monRef = Process.monitor(pid);
Process.sleep(20);
Process.demonitor(monRef);`,
  "ts",
  "src/monitors.ts"
)}

${table(
  ["Method", "Description"],
  [
    ["<code>Process.self()</code>", "Returns the current process's <code>Pid</code>."],
    ["<code>Process.spawn(fn)</code> / <code>spawnLink(fn)</code>", "Spawns a new BEAM process (optionally linked to the caller)."],
    ["<code>Process.send(target, msg)</code>", "Sends <code>msg</code> to a <code>Pid</code>, <code>GenServerRef</code>, local string name, or <code>{ name, node }</code>."],
    ["<code>Process.receive&lt;T&gt;(timeoutMs?)</code>", "Blocks the current process waiting for the next mailbox message (returns <code>undefined</code> on timeout)."],
    ["<code>Process.monitor(pid)</code> / <code>demonitor(ref)</code>", "Monitors a process for termination."],
    ["<code>Process.link(pid)</code> / <code>unlink(pid)</code>", "Links or unlinks two processes."],
    ["<code>Process.register(name, pid?)</code> / <code>whereis(name)</code>", "Registers or looks up a locally named process."],
    ["<code>Process.alive(pid)</code> / <code>exit(pid, reason?)</code>", "Checks whether a process is alive or sends an exit signal."],
    ["<code>Process.sleep(ms)</code> / <code>info(pid?)</code>", "Pauses the current process or inspects BEAM process metadata."],
  ]
)}

${h2("Simple State with Agent")}
<p>
  When you just need a concurrent, thread-safe wrapper around state without defining a full message protocol,
  use <code>Agent</code>. Under the hood, an <code>Agent</code> is a genuine OTP process whose state is read
  and updated via functions:
</p>

${codeBlock(
`import { Agent } from "tsbeam";

// Start an Agent holding a key-value record
const kv = Agent.startLink<Record<string, number>>(() => ({ hits: 0 }), {
  name: "metrics_agent",
});

// Synchronously update state
kv.update((state) => ({ ...state, hits: state.hits + 1 }));

// Read derived values without copying the whole state out
const hits = kv.get((state) => state.hits);
console.log("Hits:", hits); // 1

// Atomically read and update in one serialized step
const previous = kv.getAndUpdate((state) => [
  state.hits,
  { ...state, hits: state.hits + 10 },
]);
console.log("Previous:", previous, "Now:", kv.get((s) => s.hits)); // 1, 11

// Fire-and-forget asynchronous cast
kv.cast((state) => ({ ...state, hits: 0 }));

kv.stop();`,
  "ts",
  "src/agent_demo.ts"
)}

<p>
  You can also address a named agent from anywhere via static methods like
  <code>Agent.get("metrics_agent", (s) =&gt; s.hits)</code> or plug it straight into a
  <a href="supervisors.html">Supervisor</a> using <code>Agent.childSpec(() =&gt; ({}), { name: "metrics_agent" })</code>.
</p>

${h2("Parallel Computation with Task")}
<p>
  <code>Task</code> builds on BEAM processes to make parallel work effortless — whether spawning one-off
  background jobs or fanning out across all CPU cores with bounded concurrency.
</p>

${h3("Task.async & Task.await")}
${codeBlock(
`import { Task, Process } from "tsbeam";

const t1 = Task.async(() => {
  Process.sleep(30);
  return "profile loaded";
});

const t2 = Task.async(() => {
  Process.sleep(20);
  return [101, 102, 103];
});

// Await individually or wait on a batch
const [profile, orders] = [t1.await(), Task.await(t2)];
console.log(profile, orders);

// Or await many homogeneous tasks at once:
const tasks = [1, 2, 3, 4].map((n) => Task.async(() => n * n));
console.log(Task.awaitMany(tasks)); // [1, 4, 9, 16]`,
  "ts",
  "src/tasks.ts"
)}

<p>
  Need non-blocking polling or strict deadlines? Use <code>Task.yield(task, timeoutMs)</code> (returns
  <code>{ ok: value }</code>, <code>{ exit: reason }</code>, or <code>null</code> if still running) and
  <code>Task.shutdown(task)</code> to cancel cleanly.
</p>

${h3("Multi-Core Fan-Out with Task.asyncStream")}
<p>
  <code>Task.asyncStream</code> maps an array or iterable across a pool of BEAM processes with configurable
  <code>maxConcurrency</code>, <code>timeout</code>, and <code>ordered</code> preservation — effortlessly
  saturating 16+ CPU cores:
</p>

${codeBlock(
`import { Task } from "tsbeam";
import crypto from "node:crypto";

const payloads = Array.from({ length: 64 }, (_, i) => \`payload-\${i}\`);

const digests = Task.asyncStream(
  payloads,
  (item) => crypto.createHash("sha256").update(item).digest("hex"),
  {
    maxConcurrency: 16,
    timeout: 10_000,
    ordered: true,
  }
);

console.log(\`Hashed \${digests.length} items across 16 BEAM workers\`);`,
  "ts",
  "src/async_stream.ts"
)}

${callout(
  "tip",
  "When to choose Process, Agent, Task, or GenServer?",
  `<p>Use <strong>Task</strong> for concurrent compute and fan-out pipelines, <strong>Agent</strong> for simple shared state, <strong>ETS</strong> for high-throughput lock-free key-value reads/writes, and <strong><a href="gen-server.html">GenServer</a></strong> when you need structured synchronous/asynchronous protocols, lifecycle hooks, timers, and zero-downtime hot upgrades.</p>`
)}
`,
};
