import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "supervisors",
  title: "Supervisors",
  group: "Getting Started",
  description:
    "Supervise GenServer workers with Supervisor and DynamicSupervisor so crashed processes restart automatically.",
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

${h2("Starting a supervisor")}
<p>
  Use <code>GenServer.childSpec</code> to describe how a worker should be started, and pass it to
  <code>Supervisor.startLink</code>:
</p>

${codeBlock(
`import { GenServer, Supervisor, Process } from "tsbeam";

type Call = { type: "get" } | { type: "inc" };

class Counter implements GenServer<number, Call> {
  init(start: number) {
    return { ok: start };
  }

  handleCall(msg: Call, _from: unknown, count: number) {
    if (msg.type === "inc") return { reply: count + 1, state: count + 1 };
    return { reply: count, state: count };
  }
}

const sup = Supervisor.startLink({
  name: "app_sup",
  strategy: "one_for_one",
  children: [
    GenServer.childSpec(Counter, 100, { id: "counter", name: "counter" }),
  ],
});

console.log(sup.countChildren());`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`{ specs: 1, active: 1, supervisors: 0, workers: 1 }`,
  "text"
)}

${h2("Watching a crashed child restart")}
<p>
  Now let's crash the <code>"counter"</code> process on purpose with <code>Process.exit</code> and see
  what the supervisor does:
</p>

${codeBlock(
`const first = GenServer.whereis("counter")!;
console.log("Before crash:", first.call({ type: "inc" }));

// Kill the child process abnormally
Process.exit(first.pid, "boom");
Process.sleep(50);

// Look up "counter" again — the supervisor already started a new process
const restarted = GenServer.whereis("counter")!;
console.log("Old PID alive?", Process.alive(first.pid));
console.log("New PID alive?", restarted.alive());
console.log("Different PID?", restarted.pid !== first.pid);
console.log("State after restart:", restarted.call({ type: "get" }));

sup.stop();`,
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
  Each child spec also accepts a <code>restart</code> policy: <code>"permanent"</code> (always restart),
  <code>"transient"</code> (restart only on abnormal exit), or <code>"temporary"</code> (never restart).
</p>

${h2("DynamicSupervisor")}
<p>
  <code>Supervisor</code> expects a fixed list of children at startup. When you need to start and stop
  supervised workers dynamically at runtime — for example, one worker per user session or background job —
  use <code>DynamicSupervisor</code>:
</p>

${codeBlock(
`import { DynamicSupervisor, GenServer } from "tsbeam";

class Worker implements GenServer<string> {
  init(name: string) {
    return { ok: name };
  }

  handleCall(_msg: "who", _from: unknown, name: string) {
    return { reply: name, state: name };
  }
}

const dyn = DynamicSupervisor.startLink({ name: "workers" });

const p1 = dyn.startChild(GenServer.childSpec(Worker, "alice", { restart: "transient" }));
const p2 = dyn.startChild(GenServer.childSpec(Worker, "bob", { restart: "transient" }));

console.log(GenServer.call(p1, "who"), GenServer.call(p2, "who"));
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
  `<p>Standard <code>node:http</code>, <code>express()</code>, and <code>node:net</code> servers are already supervised automatically under <code>tsbeam_node_sup</code>. Use explicit <code>Supervisor</code> trees for your own stateful <code>GenServer</code>s and workers; you can also nest supervisors by passing <code>Supervisor.childSpec(...)</code> or <code>DynamicSupervisor.childSpec(...)</code> inside a parent supervisor's <code>children</code> array.</p>`
)}

<p>
  When a supervised process restarts, its in-memory state resets. If you want shared in-memory data that
  lives outside any single worker process, ETS is the right tool. We cover ETS and Registry next.
</p>
`,
};
