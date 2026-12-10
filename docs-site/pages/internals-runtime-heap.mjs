import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-runtime-heap",
  title: "Runtime Value Representation and ETS Heap",
  group: "Internals",
  description:
    "Inside runtime/erl/core: JsVal Erlang term layout, lock-free ETS heap tables, O(1) ETS arrays with atomic push, persistent_term caches with atomic invalidation, and cycle-safe disterl marshaling.",
  body: `
<p>
  Every JavaScript value in <code>sunbeam</code> is a standard Erlang term, and every mutable
  JavaScript object lives in shared, lock-free ETS tables owned by a dedicated
  <code>sunbeam_ets_owner</code> process. This design allows lightweight BEAM processes (HTTP
  handlers, <code>async</code> tasks, generators, and OTP workers) to share JavaScript objects and
  closures concurrently without copying entire object graphs between process heaps.
</p>

${h2("JsVal Erlang term layout")}
<p>
  Primitive values are represented directly as immediate or heap Erlang terms with zero ETS
  indirection, while mutable objects carry a tagged <code>pos_integer()</code> reference allocated
  via <code>erlang:unique_integer([positive])</code>:
</p>

${table(
  ["JavaScript Value", "Erlang Term Representation", "Storage"],
  [
    ["<code>undefined</code>, <code>null</code>, <code>true</code>, <code>false</code>", "Atoms <code>undefined</code>, <code>null</code>, <code>true</code>, <code>false</code>", "Immediate BEAM atom"],
    ["Finite Number", "BEAM <code>integer()</code> or <code>float()</code>", "Immediate small int or boxed float"],
    ["<code>NaN</code>, <code>+Infinity</code>, <code>-Infinity</code>", "<code>{ts_num, nan}</code>, <code>{ts_num, inf}</code>, <code>{ts_num, neg_inf}</code>", "2-tuple (BEAM floats are strictly finite)"],
    ["String", "UTF-8 BEAM <code>binary()</code> (e.g. <code>&lt;&lt;\"hello\"&gt;&gt;</code>)", "Refc or heap binary"],
    ["<code>BigInt</code>", "<code>{ts_bigint, Int}</code>", "2-tuple wrapping native arbitrary-precision integer"],
    ["<code>Symbol</code>", "<code>{ts_sym, Id, Desc}</code> (well-known atom, <code>{global, KeyBin}</code>, or unique int)", "3-tuple"],
    ["Plain Object / Prototype", "<code>{ts_obj, Ref}</code>", "ETS <code>sunbeam_heap</code>"],
    ["Array", "<code>{ts_arr, Ref}</code>", "ETS <code>sunbeam_heap</code> + <code>sunbeam_arr_len</code> + <code>sunbeam_arr_elems</code>"],
    ["Function / Closure / Class", "<code>{ts_fn, Ref}</code>", "ETS <code>sunbeam_heap</code> + <code>sunbeam_fn_call</code> + <code>persistent_term</code>"],
    ["Mutable Closure Cell", "<code>{ts_cell, Ref}</code>", "ETS <code>sunbeam_heap</code> row <code>{Ref, cell, Val}</code>"],
    ["Promise, Buffer, TypedArray, Map, Set, RegExp, Date, Generator, Error, Proxy", "<code>{ts_promise, Ref}</code>, <code>{ts_buf, Ref}</code>, <code>{ts_typed_arr, Ref}</code>, <code>{ts_map, Ref}</code>, <code>{ts_set, Ref}</code>, <code>{ts_regexp, Ref}</code>, <code>{ts_date, Ref}</code>, <code>{ts_gen, Ref}</code>, <code>{ts_err, Ref}</code>, <code>{ts_proxy, Ref}</code>", "ETS <code>sunbeam_heap</code>"],
    ["OTP Interop Wrappers &amp; BEAM Handles", "<code>{ts_otp_atom, A}</code>, <code>{ts_otp_tuple, T}</code>, <code>{ts_otp_charlist, L}</code>, <code>{ts_otp_bin, B}</code>, <code>{ts_otp_list, L}</code>, raw <code>pid()</code> / <code>reference()</code> / <code>port()</code>", "Passed directly across OTP/extern FFI boundaries"],
  ]
)}

${h2("Lock-free ETS heap tables")}
<p>
  On VM startup, <code>sunbeam_rt:init/0</code> spawns a registered <code>sunbeam_ets_owner</code>
  process so table ownership is never tied to a short-lived worker. All eleven core runtime tables
  are created with identical high-concurrency OTP 29 options:
</p>

${codeBlock(
`Opts = [
    named_table,
    public,
    set,
    {read_concurrency, true},
    {write_concurrency, auto},
    {decentralized_counters, true}
]`,
  "erlang"
)}

<p>
  <code>{write_concurrency, auto}</code> lets OTP dynamically adapt lock striping per table under
  multi-scheduler contention, while <code>{decentralized_counters, true}</code> eliminates global
  table-size counter contention on inserts and deletes.
</p>

${table(
  ["ETS Table", "Key / Row Shape", "Purpose"],
  [
    ["<code>sunbeam_heap</code>", "<code>{Ref, EntryMap}</code> or <code>{Ref, cell, Val}</code>", "Primary object/function/collection metadata store and mutable closure cells."],
    ["<code>sunbeam_arr_len</code>", "<code>{Ref, Len, Flags}</code>", "O(1) array length and fast/slow flag (<code>0</code> = fast dense path, <code>1</code> = custom descriptor/non-extensible slow path)."],
    ["<code>sunbeam_arr_elems</code>", "<code>{{Ref, Index}, Val}</code>", "O(1) per-element array storage keyed by <code>{Ref, 0..Len-1}</code>."],
    ["<code>sunbeam_modules</code>", "<code>{ModAtom, loading | loaded, ExportsObj, ModuleObj}</code>", "ESM/CJS module cache enabling circular imports to observe live <code>module.exports</code>."],
    ["<code>sunbeam_state</code>", "<code>{Key, Val}</code>", "Runtime singletons (built-in prototypes, constructors, OTP module wrappers, CJS require maps)."],
    ["<code>sunbeam_fn_call</code>", "<code>{FRef, Kind, CallSpec}</code>", "Fast-path callable dispatch table separating callable execution metadata from object properties."],
    ["<code>sunbeam_proto_cache</code> / <code>sunbeam_cached_protos</code>", "<code>{{PRef, Key}, Val}</code> / <code>{PRef, true}</code>", "Dynamic prototype lookup cache and tracked prototype membership for invalidation."],
    ["<code>sunbeam_promoted_protos</code> / <code>sunbeam_promoted_refs</code> / <code>sunbeam_promoted_fns</code>", "<code>{{pc, PRef}, true}</code>, <code>{{proto|static, Ref}, true}</code>, <code>{FRef, true}</code>", "Tracking tables recording which heap refs have been promoted into <code>persistent_term</code>."],
  ]
)}

${h2("O(1) ETS arrays and atomic push")}
<p>
  Storing a JavaScript array inside a single Erlang map or list in <code>sunbeam_heap</code> would
  require copying the entire array on every <code>arr[i] = v</code> or <code>arr.push(v)</code>
  write. Instead, <code>sunbeam_js</code> splits array storage across three tables:
</p>

${codeBlock(
`{ts_arr, Ref}
  ├── sunbeam_heap:      {Ref, #{type => arr, props => #{}, order => [], proto => ArrProto, extensible => true}}
  ├── sunbeam_arr_len:   {Ref, Len, Flags}            % Flags = 0 (fast) | 1 (slow)
  └── sunbeam_arr_elems: {{Ref, 0}, V0}, {{Ref, 1}, V1}, ...`,
  "text"
)}

<ul>
  <li>
    <strong>Bulk construction</strong>: <code>sunbeam_js:new_array(Elems)</code> builds a list of
    <code>{{Ref, Idx}, Val}</code> tuples and inserts all elements in one batched
    <code>ets:insert(sunbeam_arr_elems, Rows)</code> call.
  </li>
  <li>
    <strong>Atomic <code>push</code></strong>: on the fast path (<code>Flags =:= 0</code>),
    <code>array_push_len/2</code> executes <code>NewLen = ets:update_counter(sunbeam_arr_len, Ref, {2, 1})</code>
    and inserts <code>{{Ref, NewLen - 1}, Val}</code> into <code>sunbeam_arr_elems</code> in O(1)
    time without reading or rewriting existing elements.
  </li>
  <li>
    <strong>Truncation</strong>: shrinking <code>arr.length</code> deletes individual keys when
    fewer than 256 elements are removed, and switches to a single <code>ets:select_delete</code>
    match-spec sweep for larger truncations.
  </li>
</ul>

${h2("persistent_term caches and atomic invalidation guards")}
<p>
  Even with <code>{read_concurrency, true}</code>, every ETS lookup copies the returned term onto
  the calling process heap. To eliminate ETS reads and heap copies on hot built-in lookups
  (<code>Math</code>, <code>JSON</code>, <code>Buffer</code>, <code>Array.prototype</code>,
  <code>String.prototype</code>, and built-in methods), <code>sunbeam_rt:snapshot_init_caches/1</code>
  promotes immutable-by-default runtime structures into OTP's zero-copy <code>persistent_term</code>
  storage after bootstrap completes:
</p>
<ul>
  <li><strong>Global snapshot</strong> (<code>{sunbeam_pt, global_snap}</code>): plain data properties on <code>globalThis</code>.</li>
  <li><strong>Static namespace caches</strong> (<code>{sunbeam_pt, {sc, Ref}}</code>): pre-resolved method slots for <code>Math</code>, <code>JSON</code>, <code>Object</code>, <code>Array</code>, <code>Promise</code>, <code>Buffer</code>, <code>console</code>, <code>performance</code>, and primitive constructors.</li>
  <li><strong>Flattened prototype chains</strong> (<code>{sunbeam_pt, {pc, PRef}}</code>, plus direct shortcuts <code>arr_proto_pc</code> and <code>str_proto_pc</code>): resolves method dispatch on arrays, strings, and built-in instances with a single <code>persistent_term:get</code> and map lookup.</li>
  <li><strong>Promoted functions</strong> (<code>{sunbeam_pt, {fn, FRef}}</code>): caches built-in and hot function call specs (capped via atomics slot 8) for zero-ETS <code>call/3</code> and <code>call0..3</code> invocation.</li>
  <li><strong>Precompiled split patterns</strong> (<code>{sunbeam_pt, {split_pat, Sep}}</code>): stores <code>binary:compile_pattern/1</code> handles for common delimiters (<code>/</code>, <code>&amp;</code>, <code>=</code>, <code>?</code>, <code>\\n</code>, <code>\\r\\n</code>, <code>,</code>, space, <code>:</code>, <code>.</code>, <code>-</code>, <code>_</code>).</li>
</ul>

${h3("Atomic invalidation protocol")}
<p>
  Because JavaScript allows user code to monkey-patch prototypes or globals at runtime
  (<code>Array.prototype.foo = ...</code> or <code>globalThis.Math = ...</code>), every promoted
  object is marked <code>watched =&gt; true</code> in <code>sunbeam_heap</code>. An 8-slot unsigned
  <code>atomics</code> array stored at <code>{sunbeam_pt, cache_atomics}</code> coordinates
  invalidation so repeated writes never trigger redundant <code>persistent_term:erase</code> global
  GC scans:
</p>

${table(
  ["Atomics Slot", "Field", "Role"],
  [
    ["1", "<code>global_dirty</code>", "CAS <code>0 -&gt; 1</code> in <code>invalidate_global_snap/0</code> before erasing <code>global_snap</code>."],
    ["2", "<code>static_dirty</code>", "Tracks static cache invalidation state."],
    ["3", "<code>proto_dirty</code>", "CAS <code>0 -&gt; 1</code> in <code>invalidate_promoted_protos/0</code> before erasing all <code>{pc, PRef}</code>, <code>arr_proto_pc</code>, <code>str_proto_pc</code>, and <code>buf_fast_dispatch</code> entries."],
    ["4 / 5 / 6", "<code>max_proto_ref</code> / <code>max_static_ref</code> / <code>max_fn_ref</code>", "High-water Ref bounds to short-circuit promotion checks."],
    ["7 / 8", "<code>promoted_proto_count</code> / <code>promoted_fn_count</code>", "Caps total <code>persistent_term</code> entries to prevent unbounded memory growth."],
  ]
)}

<p>
  When <code>sunbeam_js:put_heap/2</code> writes to an entry with <code>watched := true</code>, it
  calls <code>invalidate_proto_cache/1</code> (or <code>invalidate_prop_write/2</code>), which checks
  <code>sunbeam_promoted_refs</code> and triggers the corresponding CAS-guarded invalidation before
  falling back cleanly to live ETS traversal.
</p>

${h2("Cycle-safe zero-ETS-ref disterl marshaling")}
<p>
  ETS references such as <code>{ts_obj, 42}</code> are meaningful only on the BEAM node that owns
  that <code>sunbeam_heap</code> entry. Sending a raw <code>JsVal</code> over distributed Erlang
  (<code>disterl</code>) to a remote node would arrive as a dangling integer reference.
</p>
<p>
  <code>sunbeam_otp:to_erlang_disterl/1</code> and <code>from_erlang_disterl/1</code> solve this by
  converting every cross-node message into pure, self-contained Erlang terms with zero ETS
  references:
</p>

${table(
  ["Source JsVal", "Wire Term (to_erlang_disterl/1)", "Restored JsVal (from_erlang_disterl/1)"],
  [
    ["<code>{ts_obj, Ref}</code>", "Erlang <code>map()</code> of enumerable non-function own properties", "Fresh local <code>{ts_obj, NewRef}</code>"],
    ["<code>{ts_arr, Ref}</code>", "Proper Erlang <code>list()</code>", "Fresh local <code>{ts_arr, NewRef}</code>"],
    ["<code>{ts_buf, Ref}</code> / <code>{ts_typed_arr, Ref}</code>", "<code>{sunbeam_wire_buf, Bin}</code>", "Node <code>Buffer</code> (or <code>Uint8Array</code>)"],
    ["<code>{ts_map, Ref}</code> / <code>{ts_set, Ref}</code>", "<code>{sunbeam_wire_map, [{K, V}]}</code> / <code>{sunbeam_wire_set, [V]}</code>", "Fresh JS <code>Map</code> / <code>Set</code> preserving insertion order"],
    ["<code>{ts_date, Ref}</code> / <code>{ts_err, Ref}</code>", "<code>{sunbeam_wire_date, Ms}</code> / <code>{sunbeam_wire_err, Name, Msg}</code>", "Fresh JS <code>Date</code> / <code>Error</code>"],
    ["<code>{ts_num, S}</code> / <code>{ts_bigint, I}</code>", "<code>{sunbeam_wire_num, S}</code> / <code>{sunbeam_wire_bigint, I}</code>", "Exact <code>NaN</code>/<code>Infinity</code> or <code>BigInt</code>"],
    ["<code>{ts_fn, Ref}</code>", "<code>undefined</code> (functions omitted from object properties)", "<code>undefined</code>"],
    ["<code>pid()</code>, <code>reference()</code>, <code>port()</code>", "Passed through unchanged (location-transparent in BEAM)", "Same handle"],
  ]
)}

<p>
  During recursive traversal of objects, arrays, maps, and sets, <code>to_disterl/2</code> threads a
  <code>Seen</code> map of active ancestor <code>Ref</code>s along the current path. If a reference
  appears in its own ancestor set, <code>check_disterl_cycle/2</code> throws a JavaScript
  <code>TypeError("Cannot serialize circular structure across BEAM nodes")</code> rather than
  looping infinitely. Local <code>GenServer</code> state stays inside the owning node's ETS heap and
  never incurs wire serialization.
</p>

${admonition(
  "note",
  "Local FFI vs cross-node disterl",
  `<p>Local OTP/extern FFI uses <code>sunbeam_otp:to_erlang/1</code> and <code>from_erlang/1</code>, which additionally wrap JavaScript closures into arity-0..8 Erlang <code>fun</code>s (with arity hints for <code>lists:*</code>, <code>maps:*</code>, <code>erlang:spawn*</code>, and <code>timer:tc</code>) and preserve Erlang tuples as iterable <code>{ts_otp_tuple, Tuple}</code> handles.</p>`
)}
`,
};
