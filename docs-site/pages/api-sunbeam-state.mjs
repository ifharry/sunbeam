import { codeBlock, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "api-sunbeam-state",
  title: "sunbeam: Processes, State, and PubSub",
  group: "API Reference",
  description:
    "API reference for Process, Task, Agent, ETS, Registry, Cache, and PubSub in sunbeam.",
  body: `
<p>
  All symbols on this page are exported from <code>"sunbeam"</code> and from their subpaths:
  <code>"sunbeam/process"</code>, <code>"sunbeam/task"</code>, <code>"sunbeam/agent"</code>,
  <code>"sunbeam/ets"</code>, <code>"sunbeam/registry"</code>, <code>"sunbeam/cache"</code>, and
  <code>"sunbeam/pubsub"</code>.
</p>

${h2("Process")}
<p>Direct primitives for BEAM processes, mailboxes, links, monitors, and local naming.</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Process.self()</code>", "<code>Pid</code>", "Returns the current process's PID."],
    ["<code>Process.spawn(fn)</code>", "<code>Pid</code>", "Spawns an unlinked BEAM process executing <code>fn</code>."],
    ["<code>Process.spawnLink(fn)</code>", "<code>Pid</code>", "Spawns a process linked to the caller."],
    ["<code>Process.send(target, msg)</code>", "<code>void</code>", "Sends <code>msg</code> to a <code>Pid</code>, <code>GenServerRef</code>, local string name, or <code>{ name, node }</code>."],
    ["<code>Process.receive&lt;T&gt;(timeoutMs?)</code>", "<code>T | undefined</code>", "Reads the next message from the current mailbox (returns <code>undefined</code> on timeout)."],
    ["<code>Process.monitor(pidOrRef)</code>", "<code>MonitorRef</code>", "Starts monitoring a process for exit."],
    ["<code>Process.demonitor(ref)</code>", "<code>void</code>", "Cancels a process monitor."],
    ["<code>Process.link(pidOrRef)</code> / <code>unlink(pidOrRef)</code>", "<code>void</code>", "Links or unlinks two processes."],
    ["<code>Process.register(name, pid?)</code> / <code>unregister(name)</code>", "<code>void</code>", "Binds or unbinds a local string name (defaults to <code>Process.self()</code>)."],
    ["<code>Process.whereis(name)</code>", "<code>Pid | null</code>", "Looks up a locally registered process."],
    ["<code>Process.alive(pidOrRef)</code>", "<code>boolean</code>", "Checks whether a local process is alive."],
    ["<code>Process.exit(pidOrRef, reason?)</code>", "<code>void</code>", "Sends an exit signal (default reason <code>\"normal\"</code>; <code>\"kill\"</code> is untrappable)."],
    ["<code>Process.sleep(ms)</code>", "<code>void</code>", "Suspends the current process for <code>ms</code> milliseconds."],
    ["<code>Process.flag(flag, value)</code>", "<code>unknown</code>", "Sets a BEAM process flag such as <code>\"trap_exit\"</code> and returns the previous value."],
    ["<code>Process.info(pid?)</code>", "<code>Record&lt;string, unknown&gt; | null</code>", "Returns BEAM process metadata (heap size, reductions, message queue length)."],
  ]
)}

${h2("Task")}
<p>Structured async computations and bounded-concurrency fan-out across BEAM schedulers.</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Task.async&lt;T&gt;(fn)</code>", "<code>TaskRef&lt;T&gt;</code>", "Runs <code>fn</code> in a linked BEAM process and returns a handle with <code>.await()</code>, <code>.yield()</code>, and <code>.shutdown()</code>."],
    ["<code>Task.await(task, timeoutMs?)</code>", "<code>T</code>", "Blocks for the task result (default 5000ms); throws on timeout or task crash."],
    ["<code>Task.awaitMany(tasks, timeoutMs?)</code>", "<code>T[]</code>", "Awaits an array of tasks and returns results in order."],
    ["<code>Task.yield(task, timeoutMs?)</code>", "<code>{ ok: T } | { exit: unknown } | null</code>", "Polls a task without crashing the caller; returns <code>null</code> if still running."],
    ["<code>Task.shutdown(task, timeoutMs?)</code>", "<code>{ ok: T } | { exit: unknown } | null</code>", "Stops a task cleanly and returns its result if it finished just in time."],
    ["<code>Task.start(fn)</code> / <code>Task.startLink(fn)</code>", "<code>Pid</code>", "Fire-and-forget task returning its PID."],
    ["<code>Task.childSpec(fn, opts?)</code>", "<code>ChildSpec</code>", "Creates a supervisor child spec for a background task."],
    ["<code>Task.asyncStream(items, fn, opts?)</code>", "<code>R[]</code>", "Maps <code>items</code> across a worker pool. Options: <code>{ maxConcurrency?, timeout?, ordered? }</code>."],
    ["<code>Task.parallel(fns, timeoutMs?)</code>", "<code>T[]</code>", "Runs all functions concurrently and returns their results in order."],
    ["<code>Task.race(fns, timeoutMs?)</code>", "<code>T</code>", "Runs all functions concurrently and returns the first completed result."],
  ]
)}

${h2("Agent")}
<p>Lightweight OTP process holding state updated via functions.</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Agent.startLink(initFn, opts?)</code> / <code>Agent.start</code>", "<code>AgentRef&lt;T&gt;</code>", "Options: <code>{ name?, global?, id?, restart? }</code>."],
    ["<code>Agent.childSpec(initFn, opts?)</code>", "<code>ChildSpec</code>", "Returns a supervisor child specification."],
    ["<code>ref.get(fn, timeoutMs?)</code>", "<code>R</code>", "Runs <code>fn(state)</code> inside the agent process and returns the result."],
    ["<code>ref.update(fn, timeoutMs?)</code>", "<code>void</code>", "Synchronously replaces state with <code>fn(state)</code>."],
    ["<code>ref.getAndUpdate(fn, timeoutMs?)</code>", "<code>R</code>", "<code>fn(state)</code> returns <code>[reply, nextState]</code> or <code>{ value, state }</code>."],
    ["<code>ref.cast(fn)</code>", "<code>void</code>", "Asynchronously updates state without waiting."],
    ["<code>ref.stop(reason?)</code> / <code>ref.alive()</code>", "<code>void</code> / <code>boolean</code>", "Stops the agent or checks liveness."],
  ]
)}

<p>Static forms <code>Agent.get(name, fn)</code>, <code>Agent.update(name, fn)</code>, <code>Agent.getAndUpdate(name, fn)</code>, and <code>Agent.stop(name)</code> also accept a local string name.</p>

${h2("ETS")}
<p>Shared, concurrent in-memory Erlang Term Storage tables.</p>

${table(
  ["Method / Property", "Returns", "Description"],
  [
    ["<code>ETS.new&lt;K, V&gt;(opts?)</code> / <code>ETS.create</code>", "<code>EtsTable&lt;K, V&gt;</code>", "Options: <code>{ name?, type?, access?, readConcurrency?, writeConcurrency? }</code>."],
    ["<code>ETS.open&lt;K, V&gt;(name)</code>", "<code>EtsTable&lt;K, V&gt; | null</code>", "Opens an existing named ETS table."],
    ["<code>tab.get(k)</code> / <code>tab.has(k)</code>", "<code>V | undefined</code> / <code>boolean</code>", "Constant-time lookup (<code>O(log N)</code> for <code>ordered_set</code>)."],
    ["<code>tab.set(k, v)</code> / <code>tab.put(k, v)</code>", "<code>void</code>", "Inserts or overwrites an entry."],
    ["<code>tab.delete(k)</code>", "<code>boolean</code>", "Deletes a key."],
    ["<code>tab.keys()</code> / <code>values()</code> / <code>entries()</code>", "arrays", "Returns all keys, values, or <code>[k, v]</code> pairs."],
    ["<code>tab.size</code> / <code>tab.name</code>", "<code>number</code> / <code>string | null</code>", "Current entry count and optional table name."],
    ["<code>tab.updateCounter(k, incr, defaultVal?)</code>", "<code>number</code>", "Atomic integer increment/decrement."],
    ["<code>tab.clear()</code> / <code>tab.drop()</code>", "<code>void</code>", "Deletes all entries or destroys the table."],
  ]
)}

${h2("Registry")}
<p>Dynamic local process registry backed by ETS and process monitors (dead processes unregister automatically).</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Registry.startLink(opts)</code>", "<code>RegistryRef</code>", "Options: <code>{ name: string, keys?: \"unique\" | \"duplicate\", id? }</code>."],
    ["<code>Registry.childSpec(opts)</code>", "<code>ChildSpec</code>", "Creates a supervisor child spec."],
    ["<code>ref.register(key, value?)</code>", "<code>void</code>", "Registers the calling process under <code>key</code>."],
    ["<code>ref.unregister(key)</code>", "<code>void</code>", "Removes the calling process's registration for <code>key</code>."],
    ["<code>ref.lookup(key)</code>", "<code>{ pid: Pid, value: V }[]</code>", "Returns all live entries for <code>key</code>."],
    ["<code>ref.keys(pid?)</code>", "<code>K[]</code>", "Returns all keys registered by <code>pid</code> (default: caller)."],
    ["<code>ref.dispatch(key, fn)</code>", "<code>void</code>", "Invokes <code>fn(entries)</code> with all entries under <code>key</code>."],
    ["<code>ref.count()</code> / <code>ref.stop()</code>", "<code>number</code> / <code>void</code>", "Entry count or clean shutdown."],
  ]
)}

${h2("Cache")}
<p>TTL-aware ETS cache with a supervised background sweeper and atomic stats.</p>

${codeBlock(
`import { Cache } from "sunbeam";

const c = Cache.startLink<string, number>({
  name: "scores",
  ttlMs: 60_000,
  sweepIntervalMs: 5_000,
});

const val = c.fetch("player:1", () => 42);
console.log(val, c.stats()); // 42 { size: 1, hits: 0, misses: 1, evictions: 0 }
c.stop();`,
  "ts"
)}

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Cache.startLink(opts?)</code> / <code>start</code> / <code>childSpec</code>", "<code>CacheRef</code> / <code>ChildSpec</code>", "Options: <code>{ name?, ttlMs?, sweepIntervalMs?, id?, restart? }</code>."],
    ["<code>ref.get(key)</code> / <code>ref.has(key)</code>", "<code>V | undefined</code> / <code>boolean</code>", "Reads non-expired entry and updates hit/miss stats."],
    ["<code>ref.set(key, value, ttlMs?)</code>", "<code>void</code>", "Stores entry with optional per-key TTL override."],
    ["<code>ref.fetch(key, computeFn, ttlMs?)</code>", "<code>V</code>", "Returns cached value or computes, stores, and returns <code>computeFn()</code>."],
    ["<code>ref.delete(key)</code> / <code>ref.clear()</code>", "<code>boolean</code> / <code>void</code>", "Removes one or all entries."],
    ["<code>ref.size()</code> / <code>ref.stats()</code>", "<code>number</code> / <code>CacheStats</code>", "<code>CacheStats</code>: <code>{ size, hits, misses, evictions }</code>."],
    ["<code>ref.stop(reason?)</code>", "<code>void</code>", "Stops the sweeper and drops the backing ETS table."],
  ]
)}

<p>All <code>Cache</code> operations also have static forms taking a <code>CacheRef</code> or registered string name as the first argument (e.g., <code>Cache.get("scores", "player:1")</code>).</p>

${h2("PubSub")}
<p>Cluster-wide topic pubsub backed by OTP <code>pg</code>.</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>PubSub.subscribe(topic, pidOrRef?)</code>", "<code>void</code>", "Subscribes <code>pidOrRef</code> (default: <code>Process.self()</code>) to <code>topic</code>."],
    ["<code>PubSub.unsubscribe(topic, pidOrRef?)</code>", "<code>void</code>", "Unsubscribes from <code>topic</code>."],
    ["<code>PubSub.broadcast(topic, msg)</code>", "<code>void</code>", "Sends <code>msg</code> to every subscriber of <code>topic</code> across all connected nodes."],
    ["<code>PubSub.broadcastFrom(fromPid, topic, msg)</code>", "<code>void</code>", "Sends <code>msg</code> to every subscriber except <code>fromPid</code>."],
    ["<code>PubSub.subscribers(topic)</code>", "<code>Pid[]</code>", "Returns all subscriber PIDs across the cluster."],
  ]
)}
`,
};
