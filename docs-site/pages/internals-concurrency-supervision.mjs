import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-concurrency-supervision",
  title: "Event Loop, Async, and Supervision",
  group: "Internals",
  description:
    "Inside sunbeam_event_loop, 16-way sharded promise_mgr, BEAM-process async/await and generator coroutines, sunbeam_node_sup multi-acceptor pools, crash containment, and hot code upgrades.",
  body: `
<p>
  <code>sunbeam</code> reconciles Node.js's event-loop and Promise semantics with the BEAM's
  preemptive, multi-core process scheduler. Rather than funneling all microtasks, promises, and
  socket callbacks through a single bottleneck process, hot paths use lock-free <code>atomics</code>,
  public ETS tables, sharded promise workers, and OTP supervision trees.
</p>

${h2("Lock-free atomics event loop (sunbeam_event_loop)")}
<p>
  <code>runtime/erl/core/sunbeam_event_loop.erl</code> is a <code>gen_server</code> solely for timer
  wheel ownership (<code>setTimeout</code> / <code>setInterval</code> via
  <code>erlang:send_after/3</code>) and ETS table lifecycle. Every high-frequency operation
  (<code>queue_microtask/1</code>, <code>next_tick/1</code>, <code>post_callback/1</code>,
  <code>set_immediate/1</code>, <code>add_ref/1</code>, <code>remove_ref/1</code>,
  <code>enter_active_proc/0</code>, <code>leave_active_proc/0</code>, and async lifecycle hooks)
  bypasses the <code>gen_server</code> mailbox completely, updating a 6-slot signed
  <code>atomics</code> array stored in <code>persistent_term</code> (<code>sunbeam_el_atomics</code>)
  alongside ordered-set ETS queues:
</p>

${table(
  ["Atomics Slot", "Macro", "Tracks"],
  [
    ["1", "<code>?IDX_REFS</code>", "Active refed handles (open servers, sockets, watchers) via idempotent <code>sunbeam_el_refs</code>."],
    ["2", "<code>?IDX_ASYNC</code>", "Currently running (non-parked) <code>async</code> BEAM processes tracked via CAS in <code>sunbeam_el_async</code>."],
    ["3", "<code>?IDX_TIMERS</code>", "Active refed <code>setTimeout</code> / <code>setInterval</code> timers."],
    ["4", "<code>?IDX_PENDING</code>", "Queued items across <code>sunbeam_el_next_ticks</code>, <code>sunbeam_el_microtasks</code>, and <code>sunbeam_el_callbacks</code>."],
    ["5", "<code>?IDX_ACTIVE_PROCS</code>", "In-flight HTTP/TCP connection handler processes (zero ETS overhead via <code>enter_active_proc</code> / <code>leave_active_proc</code>)."],
    ["6", "<code>?IDX_WAITERS</code>", "Count of sleeping drainers registered in <code>sunbeam_el_waiter</code>."],
  ]
)}

${h3("Dekker-ordered wakeup guard (?IDX_WAITERS)")}
<p>
  When <code>drain/0</code> or <code>drain_until_settled/1</code> finds no pending microtasks or
  callbacks, it must sleep without missing a wakeup from another scheduler core, while producers must
  avoid scanning <code>sunbeam_el_waiter</code> when nobody is sleeping. Both sides enforce a strict
  Dekker ordering over <code>?IDX_PENDING</code> and <code>?IDX_WAITERS</code>:
</p>

${codeBlock(
`Producer (any core)                           Drainer (main / awaiting process)
──────────────────────────────────────────    ──────────────────────────────────────────
1. atomics:add(A, ?IDX_PENDING, 1)            1. ets:insert(sunbeam_el_waiter, {Self, true})
2. ets:insert(QueueTab, {Seq, Fun})           2. atomics:add(A, ?IDX_WAITERS, 1)
3. if atomics:get(A, ?IDX_WAITERS) > 0:       3. if atomics:get(A, ?IDX_PENDING) > 0:
     send sunbeam_loop_wake to waiters              unregister & continue draining
                                              4. else if is_active_atomics(A):
                                                   receive sunbeam_loop_wake (50ms fallback)`,
  "text"
)}

<p>
  Because the producer increments <code>?IDX_PENDING</code> <em>before</em> reading
  <code>?IDX_WAITERS</code>, and the drainer increments <code>?IDX_WAITERS</code> <em>before</em>
  re-checking <code>?IDX_PENDING</code>, at least one side is guaranteed to observe the other's
  update. Under steady load when no process is sleeping, <code>wake_waiter/0</code> sees
  <code>?IDX_WAITERS == 0</code> and returns after a single atomic load.
</p>
<p>
  Microtask draining (<code>drain_microtasks_loop/1</code>) always drains
  <code>sunbeam_el_next_ticks</code> before <code>sunbeam_el_microtasks</code> (matching Node.js's
  <code>process.nextTick</code> priority), popping strictly monotonic keys via
  <code>ets:first/1</code> + <code>ets:take/2</code>. Every queued callback is wrapped with
  <code>wrap_als/1</code> so <code>AsyncLocalStorage</code> contexts propagate across asynchronous
  boundaries.
</p>

${h2("16-way sharded promise_mgr")}
<p>
  Promise settlement and reaction registration must be atomic so a promise can never settle twice or
  drop a <code>.then()</code> handler racing with resolution. Rather than using a single global
  serializer, <code>sunbeam_builtins:start_promise_mgr_pool/0</code> spawns a 16-process pool
  (<code>?PMGR_SHARDS = 16</code>) stored as a 16-tuple in <code>persistent_term</code>
  (<code>sunbeam_pmgr_shards</code>).
</p>
<p>
  Every promise operation routes deterministically by bitmask on its heap <code>Ref</code>:
</p>

${codeBlock(
`ShardPid = element((Ref band (?PMGR_SHARDS - 1)) + 1, Shards)`,
  "erlang"
)}

<p>
  Operations on the same promise serialize on one shard (guaranteeing atomic
  <code>pending -&gt; fulfilled | rejected</code> transitions and ordered reaction lists), while
  independent promises across concurrent HTTP requests settle in parallel across all 16 shards.
  When <code>add_waiter</code> runs on an already-settled promise, it calls
  <code>sunbeam_event_loop:async_yield_microtask/2</code>, which enqueues the wakeup microtask
  <em>before</em> parking the awaiting process so <code>pending + running</code> never dips to zero
  prematurely.
</p>

${h2("BEAM-process async/await and generator coroutines")}
<p>
  Because BEAM processes cost roughly 300 words and switch preemptively, <code>sunbeam</code>
  implements both <code>async</code>/<code>await</code> and generators directly on native BEAM
  processes without CPS state-machine rewriting in the compiler:
</p>
<ul>
  <li>
    <strong><code>async_spawn/1</code> and JS sync-prefix ordering</strong>: Calling an
    <code>async</code> function creates a Promise, captures <code>AsyncLocalStorage</code>, and
    spawns a process that runs the synchronous prefix of the function body immediately while the
    caller blocks on <code>receive {sunbeam_async_yielded, Tag}</code>. At the first
    <code>await</code> (or completion/throw), <code>notify_async_caller/0</code> releases the caller
    with the Promise handle, preserving ECMAScript's synchronous-prefix execution order.
  </li>
  <li>
    <strong><code>await/1</code></strong>: For a <code>{ts_promise, Ref}</code>, the process
    registers a waiter with the promise's shard, transitions its state in
    <code>sunbeam_el_async</code> from <code>running</code> to <code>parked</code> via
    <code>ets:select_replace</code>, and suspends in a selective <code>receive</code>. Fulfillment
    returns the value directly; rejection calls <code>sunbeam_rt:throw_js/1</code> so native BEAM
    <code>try</code>/<code>catch</code> blocks catch rejected promises directly without extra
    wrapping. Non-promise thenables are assimilated via <code>.then(resolve, reject)</code>, and
    plain values yield one microtask tick.
  </li>
  <li>
    <strong>Generators (<code>gen_create/1</code> / <code>async_gen_create/1</code>)</strong>: Each
    generator spawns a suspended coroutine process stored in <code>{ts_gen, Ref}</code>. Calling
    <code>next(arg)</code>, <code>return(val)</code>, or <code>throw(err)</code> sends
    <code>{gen_cmd, Caller, Tag, Cmd}</code> and waits for <code>{gen_res, Tag, Res}</code>. Inside
    the coroutine, <code>gen_yield/1</code> replies <code>{yield, Val}</code> and parks for the next
    command; <code>return(R)</code> throws internal <code>{ts_gen_return, R}</code> so enclosing
    <code>finally</code> blocks execute cleanly before replying <code>{done, R}</code>.
    <code>gen_yield_star/1</code> delegates iteration to a sub-iterable and propagates its final
    return value.
  </li>
</ul>

${h2("Ranch-style multi-acceptor supervision (sunbeam_node_sup)")}
<p>
  Every <code>http.createServer().listen(...)</code>, <code>https.createServer().listen(...)</code>,
  <code>net.createServer().listen(...)</code>, <code>tls.createServer().listen(...)</code>, and
  <code>dgram.createSocket().bind(...)</code> automatically runs under a real OTP
  <code>-behaviour(supervisor)</code> tree (<code>sunbeam_node_sup</code>, strategy
  <code>one_for_one</code>, intensity <code>200</code> restarts per <code>10</code> seconds):
</p>

${codeBlock(
`sunbeam_node_sup (OTP one_for_one supervisor, intensity: 200 / 10s)
  ├── {lsock_holder, Ref}              (temporary) Owns the listen socket so acceptor
  │                                    restarts never close the bound port
  ├── {acceptor, PoolTag, Ref, 1}      (transient) Blocking gen_tcp:accept / ssl:transport_accept
  ├── {acceptor, PoolTag, Ref, 2}      (transient) ... up to min(schedulers_online, 8) acceptors
  │   ...
  └── {acceptor, PoolTag, Ref, N}      (transient)
        │
        └── on accept: spawn(per-connection worker) + gen_tcp:controlling_process/2
                         ├── enter_active_proc() / leave_active_proc()
                         ├── sync try/catch + async Promise rejection guard
                         └── HTTP/1.1 keep-alive loop (5s idle timeout)`,
  "text"
)}

<p>
  <code>sunbeam_node_sup:acceptor_count/0</code> sizes each pool to
  <code>min(max(1, erlang:system_info(schedulers_online)), 8)</code> concurrent acceptors. Because
  the listen socket is owned by the dedicated <code>lsock_holder</code> child rather than any
  individual acceptor, an unexpected acceptor crash is restarted by OTP without dropping the
  listening port, while closing the server causes acceptors to exit normally (and
  <code>restart =&gt; transient</code> prevents restart). Four unsigned <code>atomics</code>
  counters in <code>sunbeam_node_sup:stats/0</code> track <code>requests_served</code>,
  <code>crashes_isolated</code>, <code>supervised_servers</code>, and
  <code>connections_served</code> lock-free.
</p>

${h3("Per-connection isolation and sync/async crash containment")}
<p>
  In <code>sunbeam_node_http.erl</code>, each accepted TCP/TLS connection executes in its own unlinked
  BEAM process across all schedulers. Request handlers run directly inside the connection process
  wrapped in two containment layers:
</p>
<ul>
  <li>
    <strong>Synchronous crashes</strong>: <code>emit_http_request/3</code> and local
    <code>process.nextTick</code> draining execute inside a <code>try ... catch</code>. Any thrown JS
    error or BEAM exception invokes <code>handle_isolated_http_crash/4</code>, which increments
    <code>crashes_isolated</code>, logs the error to <code>standard_error</code>, and (if headers
    were not already sent) emits a clean <code>500 Internal Server Error</code> with
    <code>Connection: close</code> without affecting any other connection or the acceptor pool.
  </li>
  <li>
    <strong>Asynchronous crashes</strong>: If a request listener is an <code>async</code> function
    returning <code>{ts_promise, PRef}</code>, <code>maybe_attach_async_crash_guard/2</code> attaches
    an internal Erlang reaction via <code>sunbeam_builtins:promise_attach_erl/2</code>. An unhandled
    rejection routes into the exact same <code>handle_isolated_http_crash/4</code> path.
  </li>
</ul>

${h2("Zero-downtime hot code upgrades (sunbeam_std_hot_reload)")}
<p>
  <code>runtime/erl/beam/sunbeam_std_hot_reload.erl</code> implements live module replacement for both
  local <code>HotReload.upgradeModule</code> / <code>upgradeFromDir</code> calls and remote
  <code>sb reload --node &lt;target&gt; --cookie &lt;cookie&gt;</code> RPC calls
  (<code>apply_remote_upgrade/1,2</code>). Live TypeScript <code>GenServer</code> processes are
  registered in the <code>sunbeam_gs_registry</code> ETS table with their backing module atom so the
  upgrader can coordinate OTP's exact six-step protocol:
</p>

${codeBlock(
`1. Discover:    scan sunbeam_gs_registry for live Pids belonging to any upgraded ModAtom
2. Suspend:     sys:suspend(Pid, 5000) for every affected GenServer (queues incoming calls)
3. Load:        code:soft_purge(Mod) (falling back to code:purge(Mod))
                -> code:load_binary(Mod, FileStr, BeamBin)
4. Refresh JS:  clear upgraded batch from sunbeam_modules
                -> invalidate promoted static & prototype persistent_term caches
                -> sunbeam_rt:reload_module(Mod) to re-evaluate updated exports
5. Migrate:     sys:change_code(Pid, sunbeam_std_gen_server, OldVsn, Extra, 5000)
                -> invokes upgraded handler's codeChange(oldVsn, state, extra)
6. Resume:      sys:resume(Pid, 5000) inside an after block (always runs even on error)`,
  "text"
)}

${admonition(
  "note",
  "Batch export invalidation and side-effect entrypoints",
  `<p>In step 4, <code>refresh_js_modules/2</code> evicts every module in the upgrade batch from <code>sunbeam_modules</code> <em>before</em> re-running any <code>'__sunbeam_init'/0</code> so cross-module imports inside the batch immediately bind to the newly loaded siblings. Side-effect-only entrypoints that have no live GenServers and zero own exports are skipped during re-evaluation so reloading an application never re-executes top-level startup scripts.</p>`
)}
`,
};
