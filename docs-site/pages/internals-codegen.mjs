import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-codegen",
  title: "Codegen and BEAM JIT Fast Paths",
  group: "Internals",
  description:
    "Inside crates/sunbeam-codegen: Y-slot frame layout, uniform 3-arity JS function ABI, inline BeamAsm JIT fast paths, atomic closure cell increments, and zero-list-allocation call0..3 dispatch.",
  body: `
<p>
  <code>crates/sunbeam-codegen</code> lowers each validated <code>IrModule</code> into BEAM
  instructions through <code>BeamModuleBuilder</code>. Its design targets two goals simultaneously:
  100% ECMAScript dynamic semantics (fallback calls into <code>sunbeam_js</code> and
  <code>sunbeam_rt</code>) and direct BeamAsm JIT execution for hot integer arithmetic, bitwise
  operations, comparisons, control-flow branches, and low-arity function calls.
</p>

${h2("Uniform 3-arity JS function ABI and fn.length")}
<p>
  Every JavaScript function, arrow function, method, class constructor, and module initializer in an
  <code>IrModule</code> compiles to a local 3-arity Erlang function:
</p>

${codeBlock(
`'__fn_<id>'(This :: JsVal, ArgsList :: [JsVal], EnvTuple :: tuple()) -> JsVal`,
  "erlang"
)}

<ul>
  <li><code>x0</code> receives <code>This</code>. Non-arrow functions read <code>this</code> from <code>y(0)</code>; arrow functions ignore <code>x0</code> and read lexically captured <code>this</code> from <code>EnvTuple</code>.</li>
  <li><code>x1</code> receives <code>ArgsList</code>, a proper Erlang list of arguments. Formal parameters are extracted in the prologue via <code>sunbeam_rt:arg_at/2</code> and <code>sunbeam_rt:rest_args/2</code> (applying default initializers when a slot is <code>undefined</code>).</li>
  <li><code>x2</code> receives <code>EnvTuple</code>, an Erlang tuple holding captured outer values (raw values for immutable captures, or <code>{ts_cell, Ref}</code> for mutable captures).</li>
</ul>

<p>
  To construct a callable JavaScript function value <code>{ts_fn, Ref}</code>,
  <code>emit_make_closure</code> builds <code>EnvTuple</code> (or loads constant <code>{}</code>),
  creates a native 2-arity BEAM closure with <code>make_fun3</code> (<code>num_free = 1</code>,
  capturing <code>EnvTuple</code> so OTP automatically unpacks it into <code>x2</code> on every call),
  and wraps it via:
</p>

${codeBlock(
`sunbeam_rt:make_fn(BeamFun2, NameBin, ArityInt, KindAtom)`,
  "erlang"
)}

<p>
  <code>ArityInt</code> is the ECMAScript formal parameter count before the first default or
  <code>...rest</code> parameter (<code>IrFunction::arity</code>). <code>sunbeam_rt:make_fn/4</code>
  installs <code>&lt;&lt;"length"&gt;&gt; =&gt; ArityInt</code> on the function object so libraries like
  Express can inspect <code>fn.length === 4</code> to identify error-handling middleware
  <code>(err, req, res, next)</code>.
</p>

${h2("Y-slot stack frame layout and register allocation")}
<p>
  Because arbitrary JavaScript subexpressions can invoke external runtime functions (which clobber
  all <code>X</code> registers on the BEAM), <code>FuncCompiler</code> in
  <code>crates/sunbeam-codegen/src/func.rs</code> assigns every long-lived value a fixed
  <code>Y</code> stack slot and uses <code>x0..x4</code> strictly as evaluation and call registers:
</p>

${codeBlock(
`y(0)                                  This (saved from x0)
y(1)                                  ArgsList (saved from x1)
y(cap_base .. cap_base+C-1)           Unpacked captures from EnvTuple (x2)
y(try_base .. try_base+D-1)           Nested try catch-tag slots (outer = highest Y, inner = lowest Y)
[y_exports, y_module]                 Cached module exports/object (ModuleInit only)
[y_arguments]                         Materialized arguments object (only if uses_arguments == true)
y(local_base .. local_base+L-1)       One slot per IR local variable
y(temp_base .. max_y_slots-1)         Recycled LIFO temporary slots (alloc_temp / free_temp)`,
  "text"
)}

<p>
  Expression evaluation uses a single-pass convention: <code>emit_expr</code> leaves its result in
  <code>x0</code>. When evaluating binary operands or call arguments, <code>try_simple_operand</code>
  recognizes side-effect-free operands (locals, immutable captures, literals, <code>this</code>) and
  moves them directly into target <code>X</code> registers without touching the stack. Only complex
  subexpressions spill intermediate results into recycled <code>free_temps</code> Y slots.
</p>
<p>
  Because the exact peak temporary count (<code>max_y_slots</code>) is only known after the full
  function body is emitted, <code>FuncCompiler</code> buffers instructions in memory, emits
  <code>Deallocate(u32::MAX)</code> placeholders on every return, and patches the prologue
  (<code>allocate(total_y, 3)</code> + <code>init_yregs</code>) and every <code>deallocate</code> in
  <code>FuncCompiler::finish</code>.
</p>

${h2("Inline BEAM JIT fast paths")}
<p>
  Calling into <code>sunbeam_js</code> for every arithmetic operation or loop counter comparison adds
  an external call and dynamic type dispatch on every iteration. In
  <code>crates/sunbeam-codegen/src/expr.rs</code>, codegen guards common integer and binary cases with
  inline BEAM type tests and <code>gc_bif</code> instructions that OTP 29's BeamAsm JIT compiles
  directly to native x86-64 / ARM64 machine instructions, falling back to <code>sunbeam_js</code> on
  floats, strings, BigInts, objects, or overflow.
</p>

${table(
  ["Category", "Inline Guard / Range", "Fast-Path BEAM Instructions", "Fallback MFA"],
  [
    [
      "<code>+</code>, <code>-</code>",
      "Both operands <code>is_integer</code> in <code>[-2^52 + 1, 2^52 - 1]</code> (guarantees exact IEEE-754 double result <code>&lt;= 2^53 - 1</code>)",
      "<code>gc_bif2</code> <code>erlang:'+'</code> / <code>erlang:'-'</code>",
      "<code>sunbeam_js:add/2</code>, <code>sub/2</code>",
    ],
    [
      "<code>*</code>",
      "Both operands <code>is_integer</code> in <code>[-2^26 + 1, 2^26 - 1]</code> (product <code>&lt;= 2^52</code>)",
      "<code>gc_bif2</code> <code>erlang:'*'</code>",
      "<code>sunbeam_js:mul/2</code>",
    ],
    [
      "<code>%</code>",
      "Both <code>is_integer</code>, <code>x0 &gt;= 0</code> (avoids <code>-0.0</code>), <code>x1 =/= 0</code>",
      "<code>gc_bif2</code> <code>erlang:'rem'</code>",
      "<code>sunbeam_js:rem_op/2</code>",
    ],
    [
      "<code>&amp;</code>, <code>|</code>, <code>^</code>",
      "Both <code>is_integer</code> (including unsigned 32-bit values)",
      "<code>band</code> / <code>bor</code> / <code>bxor</code>, mask <code>0xFFFFFFFF</code>, sign-extend if <code>&gt;= 0x80000000</code>",
      "<code>sunbeam_js:bit_and/2</code>, <code>bit_or/2</code>, <code>bit_xor/2</code>",
    ],
    [
      "<code>&lt;&lt;</code>, <code>&gt;&gt;</code>, <code>&gt;&gt;&gt;</code>",
      "Shift count in <code>[0, 31]</code>; signed int32 guard for <code>&gt;&gt;</code>",
      "<code>bsl</code> / <code>bsr</code> + 32-bit mask and sign-extension (unsigned mask before <code>bsr</code> for <code>&gt;&gt;&gt;</code>)",
      "<code>sunbeam_js:shl/2</code>, <code>shr/2</code>, <code>ushr/2</code>",
    ],
    [
      "<code>&lt;</code>, <code>&lt;=</code>, <code>&gt;</code>, <code>&gt;=</code>",
      "Both <code>is_integer</code>",
      "<code>is_lt</code> / <code>is_ge</code> (swapping operand order for <code>&gt;</code> and <code>&lt;=</code>)",
      "<code>sunbeam_js:lt/2</code> .. <code>gte/2</code>",
    ],
    [
      "<code>===</code>, <code>!==</code>",
      "Both <code>is_integer</code> OR both <code>is_binary</code> (JS strings)",
      "<code>is_eq_exact</code> / <code>is_ne_exact</code>",
      "<code>sunbeam_js:strict_eq/2</code>, <code>strict_neq/2</code>",
    ],
    [
      "<code>Math.*</code>",
      "<code>Global(\"Math\")</code> with integer args: <code>imul</code>, <code>abs</code>, <code>floor</code>, <code>ceil</code>, <code>trunc</code>, <code>round</code>, 2-arg <code>min</code>/<code>max</code>",
      "<code>erlang:'*'</code> + 32-bit wrap (<code>imul</code>), <code>erlang:abs/1</code>, identity no-op (<code>floor</code>..<code>round</code>), <code>is_lt</code> select (<code>min</code>/<code>max</code>)",
      "<code>sunbeam_rt:call_method*</code> on <code>Math</code>",
    ],
    [
      "<code>Array.isArray(x)</code>",
      "<code>Global(\"Array\")</code>, 1 non-spread arg",
      "<code>is_tagged_tuple(x, 2, ts_arr)</code>; checks <code>ts_proxy</code> separately for Proxy safety",
      "<code>sunbeam_rt:call_method1</code> (if Proxy)",
    ],
  ]
)}

${h3("Boolean branch elimination")}
<p>
  Conditionals in <code>if</code>, <code>while</code>, <code>for</code>, <code>do..while</code>, and
  ternary expressions compile through <code>emit_branch_if_falsy</code> and
  <code>emit_branch_if_truthy</code> instead of materializing an intermediate <code>true</code> /
  <code>false</code> atom and then testing it:
</p>

${codeBlock(
`% TypeScript: while (i < n) { ... }
is_integer(slow_lbl, x0)
is_integer(slow_lbl, x1)
is_lt(loop_exit_lbl, x0, x1)   % jumps straight to loop_exit_lbl when !(i < n)
jump(loop_body_lbl)
label(slow_lbl)
call_ext(2, sunbeam_js:lt/2)
is_eq_exact(loop_exit_lbl, x0, true)
label(loop_body_lbl)`,
  "text"
)}

<p>
  Constant literals (<code>true</code>, <code>false</code>, <code>null</code>,
  <code>undefined</code>) fold away completely, and unary <code>!expr</code> flips directly between
  <code>emit_branch_if_falsy</code> and <code>emit_branch_if_truthy</code> with zero extra
  instructions.
</p>

${h2("Atomic cell_pre_incr and cell_post_incr for concurrent closures")}
<p>
  Because HTTP and TCP handlers execute concurrently in separate BEAM processes while sharing
  captured closure variables stored in ETS, a naive read-add-write sequence
  (<code>cell_get</code> -&gt; <code>+ 1</code> -&gt; <code>cell_set</code>) on a shared counter such
  as <code>count++</code> would lose increments under multi-core load.
</p>
<p>
  In <code>emit_update</code> and <code>emit_compound_assign</code>, whenever the target is a mutable
  closure cell (<code>IrAssignTarget::CellLocal</code> or <code>IrAssignTarget::CellCapture</code>)
  updated by an integer delta (<code>++</code>, <code>--</code>, <code>+= k</code>,
  <code>-= k</code>), codegen emits a single atomic call:
</p>

${codeBlock(
`% ++count  or  count += k
move(y(cell_slot), x0)
move(Delta, x1)
call_ext(2, sunbeam_rt:cell_pre_incr/2)   % atomic ets:update_counter on integer cells

% count++  or  count--
move(y(cell_slot), x0)
move(Delta, x1)
call_ext(2, sunbeam_rt:cell_post_incr/2)  % returns previous value atomically`,
  "text"
)}

<p>
  In <code>sunbeam_rt</code>, <code>cell_pre_incr/2</code> and <code>cell_post_incr/2</code> execute
  an atomic <code>ets:update_counter(sunbeam_heap, Ref, {3, Delta})</code> fast path against the
  <code>{Ref, cell, Val}</code> tuple when the cell holds an integer and fall back to general JS
  numeric coercion only if the cell holds a float, BigInt, or non-numeric value.
</p>

${h2("Zero-list-allocation call0..3 and call_method0..3 dispatch")}
<p>
  Passing arguments through the generic <code>sunbeam_rt:call(Fn, This, [A1, A2])</code> requires
  allocating one cons cell (2 heap words) per argument at every call site. Because most JavaScript
  calls pass 0 to 3 non-spread arguments, codegen checks <code>extract_fixed_call_args</code> and
  dispatches directly to specialized arity entry points:
</p>

${table(
  ["Call Form", "0 Args", "1 Arg", "2 Args", "3 Args"],
  [
    [
      "Function call",
      "<code>sunbeam_rt:call0/2</code>",
      "<code>sunbeam_rt:call1/3</code>",
      "<code>sunbeam_rt:call2/4</code>",
      "<code>sunbeam_rt:call3/5</code>",
    ],
    [
      "Method call",
      "<code>sunbeam_rt:call_method0/2</code>",
      "<code>sunbeam_rt:call_method1/3</code>",
      "<code>sunbeam_rt:call_method2/4</code>",
      "<code>sunbeam_rt:call_method3/5</code>",
    ],
  ]
)}

<p>
  Both <code>emit_call_fixed</code> and <code>emit_method_call_fixed</code> include a zero-spill fast
  path when the callee/receiver and all arguments are simple operands (locals, immutable captures, or
  literals): arguments are moved straight into <code>x0..x4</code> with zero temporary Y-slot spills
  and zero heap allocations at the call site. For 1 to 3 complex arguments, exact JavaScript
  left-to-right evaluation order is preserved while evaluating the final argument directly into its
  destination <code>X</code> register. Calls with 4 or more arguments or <code>...spread</code>
  arguments build an argument list and call <code>sunbeam_rt:call/3</code> or
  <code>sunbeam_rt:call_method/3</code>.
</p>

${admonition(
  "note",
  "Exactness guarantees on every fast path",
  `<p>Every inline fast path preserves strict ECMAScript semantics: safe-integer bounds prevent silent bignum drift beyond <code>Number.MAX_SAFE_INTEGER</code>, remainder guards preserve <code>-0.0</code> on negative dividends, and <code>Array.isArray</code> checks for <code>{ts_proxy, Ref}</code> so revoked proxies still throw a <code>TypeError</code>.</p>`
)}
`,
};
