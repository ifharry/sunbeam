import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "supervisors",
  title: "Supervisors & Fault Tolerance",
  group: "BEAM & OTP Concurrency",
  description:
    "Embrace Let It Crash fault tolerance in TypeScript using OTP Supervisor (one_for_one, one_for_all, rest_for_one), GenServer.childSpec, and DynamicSupervisor.",
  lead:
    "Instead of wrapping every line in defensive <code>try</code>/<code>catch</code> blocks that leave corrupted state behind, OTP embraces <strong>\"Let it crash\"</strong>: isolate stateful workers in processes and let a <code>Supervisor</code> restart failed workers cleanly to a known-good state.",
  body: `
${h2("The \"Let It Crash\" Philosophy")}
<p>
  In traditional single-threaded Node.js servers, an unhandled exception in one subsystem can tear down the
  entire server or silently corrupt shared memory. On the BEAM, every <code>GenServer</code> runs in an
  isolated process supervised by an OTP <code>Supervisor</code>.
</p>
<p>
  When a supervised worker encounters an unexpected error or exit signal, it crashes cleanly in isolation.
  Its <code>Supervisor</code> immediately notices via process links, restarts a fresh instance of the worker
  according to its supervision strategy, and re-registers its name — while the rest of your application
  never skips a beat.
</p>

${h2("Starting a Supervision Tree")}
<p>
  Pass an array of child specs (built with <code>GenServer.childSpec</code>, <code>Agent.childSpec</code>,
  <code>Registry.childSpec</code>, <code>Cluster.childSpec</code>, or nested <code>Supervisor.childSpec</code>)
  to <code>Supervisor.startLink</code>:
</p>

${codeBlock(
`import { GenServer, Supervisor, Process } from "tsbeam";

type Call = { type: "get" } | { type: "inc" } | { type: "crash" };

class Counter implements GenServer<number, Call> {
  init(start: number) {
    return { ok: start };
  }

  handleCall(msg: Call, _from: unknown, count: number) {
    if (msg.type === "inc") return { reply: count + 1, state: count + 1 };
    if (msg.type === "crash") throw new Error("unexpected failure!");
    return { reply: count, state: count };
  }
}

const sup = Supervisor.startLink({
  name: "app_supervisor",
  strategy: "one_for_one",
  maxRestarts: 5,
  maxSeconds: 10,
  children: [
    GenServer.childSpec(Counter, 100, {
      id: "counter_worker",
      name: "counter",
      restart: "permanent",
      shutdown: 5000,
    }),
  ],
});

console.log("Counts:", sup.countChildren());
// { specs: 1, active: 1, supervisors: 0, workers: 1 }`,
  "ts",
  "src/supervisor_tree.ts"
)}

${h2("Watching Automatic Crash Recovery Live")}
<p>
  Let's deliberately kill the supervised <code>"counter"</code> process with <code>Process.exit</code> and
  watch OTP's <code>Supervisor</code> automatically bring it back with a brand-new PID:
</p>

${codeBlock(
`// 1. Capture the initial PID and increment state
const firstRef = GenServer.whereis("counter")!;
const firstPid = firstRef.pid;
console.log("Before crash:", GenServer.call("counter", { type: "inc" })); // 101

// 2. Kill the process abruptly!
Process.exit(firstPid, "boom");
Process.sleep(50);

// 3. Supervisor automatically restarted "counter" with a new PID and clean initial state (100)
const recoveredRef = GenServer.whereis("counter")!;
console.log("Old PID alive?", Process.alive(firstPid));             // false
console.log("New PID alive?", recoveredRef.alive());                // true
console.log("Different PID?", recoveredRef.pid !== firstPid);       // true
console.log("After recovery:", recoveredRef.call({ type: "get" })); // 100`,
  "ts",
  "src/crash_recovery.ts"
)}

${h2("Supervision Strategies")}
<p>
  Choose the restart strategy that matches the dependencies between sibling children:
</p>

${table(
  ["Strategy", "Behavior When a Child Crashes", "Best For"],
  [
    ["<code>\"one_for_one\"</code>", "Restarts <em>only</em> the failed child process.", "Independent services (caches, workers, HTTP handlers)."],
    ["<code>\"one_for_all\"</code>", "Terminates and restarts <em>all</em> children in the supervisor.", "Tightly coupled subsystems that cannot function without each other."],
    ["<code>\"rest_for_one\"</code>", "Terminates and restarts the failed child plus every child defined <em>after</em> it in <code>children</code>.", "Ordered dependency pipelines (e.g., Registry → Pool → Worker)."],
  ]
)}

${h3("Child Restart Policies")}
<ul>
  <li><code>"permanent"</code> (default) — always restarted, even on normal exit.</li>
  <li><code>"transient"</code> — restarted only if the process terminates abnormally (non-normal crash).</li>
  <li><code>"temporary"</code> — never automatically restarted.</li>
</ul>

${h2("DynamicSupervisor for On-Demand Workers")}
<p>
  When you don't know the children upfront — such as spawning one stateful process per connected WebSocket user,
  tenant, or background job — use <code>DynamicSupervisor</code>:
</p>

${codeBlock(
`import { DynamicSupervisor, GenServer } from "tsbeam";

class SessionWorker implements GenServer<{ userId: string; ops: number }> {
  init(userId: string) {
    return { ok: { userId, ops: 0 } };
  }

  handleCall(msg: { type: "ping" }, _from: unknown, state: { userId: string; ops: number }) {
    const next = { ...state, ops: state.ops + 1 };
    return { reply: next, state: next };
  }
}

const dynSup = DynamicSupervisor.startLink({
  name: "session_supervisor",
  maxRestarts: 10,
  maxSeconds: 60,
});

// Spawn supervised children dynamically at runtime
const alicePid = dynSup.startChild(
  GenServer.childSpec(SessionWorker, "alice", { restart: "transient" })
);
const bobPid = dynSup.startChild(
  GenServer.childSpec(SessionWorker, "bob", { restart: "transient" })
);

console.log(GenServer.call(alicePid, { type: "ping" })); // { userId: "alice", ops: 1 }
console.log("Active sessions:", dynSup.countChildren().active); // 2

// Cleanly terminate a single dynamic child
dynSup.terminateChild(bobPid);`,
  "ts",
  "src/dynamic_supervisor.ts"
)}

${callout(
  "tip",
  "Nesting Supervisors",
  `<p>You can compose arbitrarily deep supervision trees by placing <code>Supervisor.childSpec({ id: "sub_sup", ... })</code> or <code>DynamicSupervisor.childSpec({ id: "sessions", name: "session_supervisor" })</code> inside a parent supervisor's <code>children</code> array.</p>`
)}
`,
};
