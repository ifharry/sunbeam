import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "processes",
  title: "Processes",
  group: "Getting Started",
  description:
    "Spawn BEAM processes, send and receive messages, use links and monitors, and run parallel work with Agent and Task.",
  body: `
<p>
  In the BEAM virtual machine, all code runs inside processes. BEAM processes are not operating system
  threads: they are isolated, scheduled across all CPU cores by the VM, and cheap enough to spawn by the
  thousands.
</p>
<p>
  This chapter introduces raw processes via <code>Process</code>, simple state wrappers via
  <code>Agent</code>, and parallel computations via <code>Task</code>.
</p>

${h2("Spawning processes")}
<p>
  Use <code>Process.spawn</code> to run a function in a new process. It immediately returns a
  <code>Pid</code> (process identifier):
</p>

${codeBlock(
`import { Process } from "tsbeam";

const pid = Process.spawn(() => {
  console.log("Running in child process");
});

console.log("Spawned:", pid);
console.log("Still alive?", Process.alive(pid));`,
  "ts"
)}

<p>
  Once the function finishes, the process exits. Notice that <code>Process.self()</code> returns the
  <code>Pid</code> of the current process.
</p>

${h2("Sending and receiving messages")}
<p>
  Each process has a mailbox. You send messages with <code>Process.send(target, message)</code> and read
  the next message from your own mailbox with <code>Process.receive(timeoutMs?)</code>:
</p>

${codeBlock(
`import { Process } from "tsbeam";

const parent = Process.self();

const worker = Process.spawn(() => {
  const msg = Process.receive<{ from: typeof parent; value: number }>(5000);
  if (msg) {
    Process.send(msg.from, { result: msg.value * 2 });
  }
});

Process.send(worker, { from: parent, value: 21 });
const reply = Process.receive<{ result: number }>(5000);
console.log(reply);`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`{ result: 42 }`,
  "text"
)}

<p>
  If no message arrives within <code>timeoutMs</code>, <code>Process.receive</code> returns
  <code>undefined</code>.
</p>

${h2("Links, monitors, and names")}
<p>
  Processes are isolated by default: if a child started with <code>Process.spawn</code> throws an error,
  the parent keeps running.
</p>
<ul>
  <li><code>Process.spawnLink(fn)</code> (or <code>Process.link(pid)</code>) creates a bidirectional link: if either process exits abnormally, the other exits too.</li>
  <li><code>Process.monitor(pid)</code> watches a process without linking; call <code>Process.demonitor(ref)</code> to stop watching.</li>
  <li><code>Process.register("name", pid)</code> binds a local string name to a process so other processes can send messages to <code>"name"</code> directly or look it up with <code>Process.whereis("name")</code>.</li>
</ul>

${table(
  ["Function", "Purpose"],
  [
    ["<code>Process.self()</code>", "Returns the current process's <code>Pid</code>."],
    ["<code>Process.spawn(fn)</code> / <code>spawnLink(fn)</code>", "Starts a new process, optionally linked to the caller."],
    ["<code>Process.send(target, msg)</code>", "Sends a message to a <code>Pid</code>, <code>GenServerRef</code>, local name, or <code>{ name, node }</code>."],
    ["<code>Process.receive(timeoutMs?)</code>", "Waits for the next mailbox message."],
    ["<code>Process.monitor(pid)</code> / <code>demonitor(ref)</code>", "Monitors a process for exit."],
    ["<code>Process.register(name, pid?)</code> / <code>whereis(name)</code>", "Registers or looks up a local process name."],
    ["<code>Process.alive(pid)</code> / <code>exit(pid, reason?)</code>", "Checks liveness or terminates a process."],
    ["<code>Process.sleep(ms)</code>", "Pauses the current process for <code>ms</code> milliseconds."],
  ]
)}

${h2("State with Agent")}
<p>
  When a process only needs to hold a piece of state and update it safely across callers, you do not need
  to write a manual receive loop. <code>Agent</code> wraps a state value in a process and lets you read or
  update it by passing functions:
</p>

${codeBlock(
`import { Agent } from "tsbeam";

const store = Agent.startLink<Record<string, number>>(() => ({}), {
  name: "kv",
});

store.update((state) => ({ ...state, apples: 3 }));
store.update((state) => ({ ...state, oranges: 5 }));

console.log(store.get((state) => state.apples));

const prev = store.getAndUpdate((state) => [
  state.apples,
  { ...state, apples: state.apples + 1 },
]);
console.log("Was:", prev, "Now:", Agent.get("kv", (s) => s.apples));

store.stop();`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`3
Was: 3 Now: 4`,
  "text"
)}

${h2("Parallel work with Task")}
<p>
  <code>Task</code> spawns a process for a single computation and returns a handle you can await later.
  This is useful when you want to run independent work concurrently across CPU cores.
</p>

${h3("Task.async and Task.await")}
${codeBlock(
`import { Task } from "tsbeam";

function fib(n: number): number {
  return n <= 1 ? n : fib(n - 1) + fib(n - 2);
}

const a = Task.async(() => fib(26));
const b = Task.async(() => fib(27));

console.log(a.await(), b.await());`,
  "ts"
)}

${codeBlock(
`121393 196418`,
  "text"
)}

<p>
  To wait for an array of tasks at once, call <code>Task.awaitMany(tasks)</code>. For non-blocking checks,
  use <code>Task.yield(task, timeoutMs)</code> and <code>Task.shutdown(task)</code>.
</p>

${h3("Bounded parallelism with Task.asyncStream")}
<p>
  When you have a list of items to process in parallel with a concurrency limit, use
  <code>Task.asyncStream</code>:
</p>

${codeBlock(
`import { Task } from "tsbeam";

const squares = Task.asyncStream([1, 2, 3, 4, 5, 6], (n) => n * n, {
  maxConcurrency: 4,
  ordered: true,
});

console.log(squares);`,
  "ts"
)}

${codeBlock(
`[ 1, 4, 9, 16, 25, 36 ]`,
  "text"
)}

${admonition(
  "note",
  "Note",
  `<p>Use <code>Task</code> for one-off or parallel computations and <code>Agent</code> for simple shared state. When a process needs a structured request/reply protocol, timers, or live code upgrades, use <code>GenServer</code>, covered in the next chapter.</p>`
)}
`,
};
