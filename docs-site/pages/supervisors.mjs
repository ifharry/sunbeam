import { codeBlock, admonition, h2, table } from "../lib/render.mjs";

export default {
  slug: "supervisors",
  title: "Supervisors",
  group: "Getting Started",
  description:
    "Supervise workers with Application.start, Supervisor, and DynamicSupervisor so crashed processes restart automatically.",
  body: `
<p>
  In the previous chapter we started a <code>GenServer</code> directly. If that process encounters an
  unexpected error and exits, nothing brings it back.
</p>
<p>
  A <code>Supervisor</code> is a process whose job is to monitor other processes (called children) and
  restart them if they crash. Instead of trying to catch every possible failure inside a worker, you let
  the worker crash and let its supervisor start a clean instance.
</p>

${h2("Starting an application supervision tree")}
<p>
  <code>Application.start</code> starts a top-level OTP supervisor for your children (and optionally a
  <code>Cluster</code> topology ahead of them):
</p>

${codeBlock(
`import { Application, defineServer, Process } from "sunbeam";

const Counter = defineServer({
  init: (start: number) => start,
  calls: {
    get: (n) => [n, n],
    inc: (n) => [n + 1, n + 1],
  },
});

const app = Application.start({
  name: "my_app",
  strategy: "one_for_one",
  children: [
    Counter.childSpec(100, { id: "counter", name: "counter" }),
  ],
});

console.log(app.supervisor.countChildren());`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`{ specs: 1, active: 1, supervisors: 0, workers: 1 }`,
  "text"
)}

<p>
  You can also create supervisors directly with <code>Supervisor.startLink({ strategy, children })</code>
  and compose nested supervision trees with <code>Supervisor.childSpec(...)</code>.
</p>

${h2("Watching a crashed child restart")}
<p>
  Now let's crash the <code>"counter"</code> process on purpose with <code>Process.exit</code> and see
  what the supervisor does:
</p>

${codeBlock(
`import { GenServer, Process } from "sunbeam";

const first = Counter.connect("counter");
console.log("Before crash:", first.inc());

// Kill the child process abnormally
Process.exit(first.pid, "boom");
Process.sleep(50);

// Look up "counter" again — the supervisor already started a new process
const restarted = Counter.connect("counter");
console.log("Old PID alive?", Process.alive(first.pid));
console.log("New PID alive?", restarted.alive());
console.log("Different PID?", restarted.pid !== first.pid);
console.log("State after restart:", restarted.get());

app.stop();`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`Before crash: 101
Old PID alive? false
New PID alive? true
Different PID? true
State after restart: 100`,
  "text"
)}

<p>
  The old process died, the supervisor noticed immediately through the process link, started a fresh
  <code>Counter</code> with its initial argument <code>100</code>, and re-registered it under
  <code>"counter"</code>.
</p>

${h2("Supervision strategies")}
<p>
  Set <code>strategy</code> based on how your children depend on each other:
</p>

${table(
  ["Strategy", "Behavior when a child crashes"],
  [
    ["<code>\"one_for_one\"</code>", "Restarts only the child that crashed."],
    ["<code>\"one_for_all\"</code>", "Terminates and restarts every child in the supervisor."],
    ["<code>\"rest_for_one\"</code>", "Terminates and restarts the crashed child and any child listed after it."],
  ]
)}

<p>
  You can also configure <code>maxRestarts</code> (default <code>3</code>) and <code>maxSeconds</code>
  (default <code>5</code>) to control how many restarts are allowed before the supervisor itself gives up.
  Each child spec accepts a <code>restart</code> policy: <code>"permanent"</code> (always restart),
  <code>"transient"</code> (restart only on abnormal exit), or <code>"temporary"</code> (never restart).
</p>

${h2("DynamicSupervisor")}
<p>
  <code>Supervisor</code> expects a fixed list of children at startup. When you need to start and stop
  supervised workers dynamically at runtime — for example, one worker per user session or background job —
  use <code>DynamicSupervisor</code>:
</p>

${codeBlock(
`import { DynamicSupervisor, defineServer } from "sunbeam";

const Worker = defineServer({
  init: (name: string) => name,
  calls: {
    who: (name) => [name, name],
  },
});

const dyn = DynamicSupervisor.startLink({ name: "workers" });

const p1 = dyn.startChild(Worker.childSpec("alice", { restart: "transient" }));
const p2 = dyn.startChild(Worker.childSpec("bob", { restart: "transient" }));

console.log(Worker.connect(p1).who(), Worker.connect(p2).who());
console.log("Active:", dyn.countChildren().active);

dyn.terminateChild(p2);
console.log("Active after stop:", dyn.countChildren().active);

dyn.stop();`,
  "ts"
)}

${codeBlock(
`alice bob
Active: 2
Active after stop: 1`,
  "text"
)}

${admonition(
  "tip",
  "Tip",
  `<p>Standard <code>node:http</code>, <code>express()</code>, and <code>node:net</code> servers are already supervised automatically under <code>sunbeam_node_sup</code>. Use explicit <code>Application.start</code> and <code>Supervisor</code> trees for your own stateful workers and caches.</p>`
)}

<p>
  When a supervised process restarts, its in-memory state resets. For shared in-memory data, TTL caching,
  process lookup, and pubsub, let's look at ETS, Cache, Registry, and PubSub next.
</p>
`,
};
