import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "basic-types",
  title: "TypeScript on the BEAM",
  group: "Getting Started",
  description:
    "How TypeScript types, primitives, closures, classes, async/await, and generators compile to OTP 29 BEAM bytecode and map onto BEAM terms and ETS.",
  lead:
    "<code>tsbeam</code> parses full modern TypeScript and JavaScript using <code>oxc</code>, erases static type annotations at compile time, and lowers runtime constructs onto native BEAM terms, ETS heap cells, and OTP 29 JIT fast paths.",
  body: `
${h2("Type Erasure with oxc")}
<p>
  <code>tsbeam-frontend</code> uses <code>oxc_parser</code>, <code>oxc_semantic</code>, <code>oxc_resolver</code>,
  and <code>oxc_transformer</code> to handle <code>.ts</code>, <code>.tsx</code>, <code>.mts</code>,
  <code>.cts</code>, <code>.js</code>, <code>.jsx</code>, <code>.mjs</code>, and <code>.cjs</code> files.
  Interfaces, type aliases, generic parameters, <code>implements</code> clauses, <code>as</code> casts,
  and <code>satisfies</code> expressions are erased cleanly with zero runtime cost, while runtime TypeScript
  features such as <code>enum</code>, <code>const enum</code>, merged <code>namespace</code>s, parameter
  properties, and JSX/TSX compile directly to BEAM bytecode.
</p>

${codeBlock(
`interface User {
  id: number;
  name: string;
  role: Role;
}

enum Role {
  Admin = "admin",
  Member = "member",
}

const config = {
  maxRetries: 3,
  timeoutMs: 5000,
} satisfies Record<string, number>;

function summarize(user: User): string {
  return \`#\${user.id} \${user.name} (\${user.role})\`;
}

console.log(summarize({ id: 1, name: "Ada", role: Role.Admin }));
console.log("Retries:", config.maxRetries);`,
  "ts",
  "types_and_enums.ts"
)}

${h2("How JavaScript Values Map to BEAM Terms")}
<p>
  Every JavaScript value in <code>tsbeam</code> is a valid Erlang term. Immutable primitives map directly onto
  unboxed BEAM terms so the OTP 29 JIT can operate on integers, floats, booleans, and UTF-8 binaries at native speed:
</p>

${table(
  ["TypeScript / JS Value", "BEAM Term Representation", "Notes"],
  [
    ["<code>undefined</code> / <code>null</code>", "<code>undefined</code> / <code>null</code> (atoms)", "Zero allocation"],
    ["<code>true</code> / <code>false</code>", "<code>true</code> / <code>false</code> (atoms)", "Direct BEAM branch guards"],
    ["Finite <code>number</code>", "BEAM <code>integer()</code> or <code>float()</code>", "Inline JIT <code>is_integer</code> fast paths"],
    ["<code>NaN</code>, <code>±Infinity</code>", "<code>{ts_num, nan | inf | neg_inf}</code>", "Full IEEE-754 JS semantics"],
    ["<code>string</code>", "UTF-8 BEAM <code>binary()</code>", "Zero-copy sub-binaries &amp; direct OTP interop"],
    ["<code>bigint</code>", "<code>{ts_bigint, Int}</code>", "Native BEAM arbitrary-precision integers"],
    ["<code>symbol</code>", "<code>{ts_sym, Id, Desc}</code>", "Includes all well-known ES symbols"],
    ["Objects, Arrays, Maps, Sets, Functions", "<code>{ts_obj, Ref}</code>, <code>{ts_arr, Ref}</code>, …", "Backed by lock-free public ETS heap"],
    ["<code>Buffer</code> / TypedArrays", "<code>{ts_buf, Ref}</code> / <code>{ts_typed_arr, Ref}</code>", "Zero-copy native C <code>mutbuf</code> + AVX2 NIFs"],
    ["BEAM <code>Pid</code> / <code>MonitorRef</code>", "Native <code>pid()</code> / <code>reference()</code>", "Passed through untouched as opaque handles"],
  ]
)}

${h3("Mutable Heap in Concurrent ETS")}
<p>
  Erlang terms are immutable, whereas JavaScript objects, arrays, and maps are mutable. To reconcile both worlds
  cleanly across concurrent BEAM processes, mutable JavaScript objects live in a lock-free public ETS table
  (<code>tsbeam_heap</code> configured with <code>read_concurrency</code> and <code>write_concurrency: auto</code>),
  referenced by compact tagged handles like <code>{ts_obj, Ref}</code>.
</p>
<p>
  Because ETS tables are shared across processes on the same BEAM node, lightweight processes spawned by
  <code>async</code> functions, HTTP servers, or generators can read and update JS objects without copying
  entire object graphs. When messages cross <em>distributed</em> BEAM nodes (via <code>GenServer</code> or
  <code>Cluster</code>), <code>tsbeam</code> automatically marshals JS objects into self-contained Erlang maps
  and lists with zero local ETS references.
</p>

${h2("Closures & Immutable Capture Unboxing")}
<p>
  JavaScript closures compile to native OTP 29 <code>make_fun3</code> closures with a uniform 3-argument ABI
  (<code>This</code>, <code>ArgsList</code>, <code>EnvTuple</code>) and ES-spec <code>fn.length</code> formal
  parameter counts (required by libraries like Express to detect 4-argument error middleware).
</p>
<p>
  During semantic analysis, <code>tsbeam-frontend</code> identifies whether each captured outer variable is ever
  reassigned:
</p>
<ul>
  <li><strong>Read-only captures</strong> are unboxed and stored directly in the closure's BEAM <code>EnvTuple</code> — zero ETS cell allocation!</li>
  <li><strong>Mutated captures</strong> share a lightweight <code>{ts_cell, Ref}</code> so updates stay visible across closures just as ECMAScript specifies.</li>
</ul>

${codeBlock(
`function makeCounter(step: number) {
  let total = 0; // mutated capture -> shared cell
  // 'step' is read-only -> unboxed directly in BEAM EnvTuple!
  return () => {
    total += step;
    return total;
  };
}

const nextFive = makeCounter(5);
console.log(nextFive(), nextFive(), nextFive()); // 5 10 15`,
  "ts",
  "closures.ts"
)}

${h2("Classes, Inheritance & Private Fields")}
<p>
  <code>tsbeam</code> supports full ES/TS classes including <code>extends</code>, <code>super</code>,
  <code>#private</code> fields, getters/setters, static members, and TypeScript parameter properties:
</p>

${codeBlock(
`class Account {
  #balance: number;

  constructor(public readonly owner: string, initial: number) {
    this.#balance = initial;
  }

  get balance(): number {
    return this.#balance;
  }

  deposit(amount: number): number {
    if (amount <= 0) throw new Error("Amount must be positive");
    this.#balance += amount;
    return this.#balance;
  }
}

class SavingsAccount extends Account {
  constructor(owner: string, initial: number, private rate: number) {
    super(owner, initial);
  }

  applyInterest(): number {
    return this.deposit(this.balance * this.rate);
  }
}

const acct = new SavingsAccount("Grace", 1000, 0.05);
console.log(acct.owner, acct.applyInterest()); // Grace 1050`,
  "ts",
  "classes.ts"
)}

${h2("Async/Await & Generators as BEAM Coroutines")}
<p>
  Rather than rewriting your functions into giant state machines, <code>tsbeam</code> leverages the BEAM's
  native lightweight processes for both <code>async</code>/<code>await</code> and generators:
</p>
<ul>
  <li><strong><code>async function</code></strong> runs its body inside a lightweight BEAM process and returns a standard JS <code>Promise</code>. <code>await</code> parks that process cleanly until the promise settles, and rejected promises throw directly into native BEAM <code>try</code>/<code>catch</code> blocks.</li>
  <li><strong><code>function*</code> and <code>async function*</code></strong> run as suspended BEAM coroutine processes communicating via <code>yield</code> and <code>yield*</code>, honoring <code>try</code>/<code>finally</code> cleanup on <code>.return()</code> and <code>.throw()</code>.</li>
</ul>

${codeBlock(
`function* range(start: number, end: number) {
  for (let i = start; i <= end; i++) {
    yield i;
  }
}

async function fetchTwice(url: string) {
  const [a, b] = await Promise.all([fetch(url), fetch(url)]);
  return [a.status, b.status];
}

console.log([...range(1, 5)]); // [1, 2, 3, 4, 5]`,
  "ts",
  "async_and_gen.ts"
)}

${callout(
  "important",
  "Native BEAM try/catch/finally",
  `<p>JavaScript <code>try</code>/<code>catch</code>/<code>finally</code> compiles to genuine BEAM <code>try</code>/<code>try_case</code> instructions. Throwing a JS <code>Error</code> (or catching a rejected <code>await</code>) unwinds the BEAM stack natively and preserves stack traces.</p>`
)}
`,
};
