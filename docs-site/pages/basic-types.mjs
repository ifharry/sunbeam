import { codeBlock, admonition, h2, table } from "../lib/render.mjs";

export default {
  slug: "basic-types",
  title: "TypeScript on the BEAM",
  group: "Getting Started",
  description:
    "How TypeScript types, numbers, strings, objects, closures, classes, and async/await work when compiled to BEAM bytecode.",
  body: `
<p>
  In this chapter we look at how standard TypeScript and JavaScript constructs map onto the Erlang VM.
  If you already know TypeScript, almost everything works the way you expect, with a few details worth
  understanding early.
</p>

${h2("Type annotations")}
<p>
  <code>sunbeam</code> parses <code>.ts</code>, <code>.tsx</code>, <code>.js</code>, <code>.mjs</code>, and
  <code>.cjs</code> files with <code>oxc</code>. Static syntax such as interfaces, type aliases,
  <code>implements</code>, <code>as</code>, and <code>satisfies</code> is removed during compilation.
  Runtime TypeScript features like <code>enum</code>, parameter properties, and namespaces are compiled
  into normal BEAM code.
</p>

${codeBlock(
`enum Status {
  Open = "open",
  Closed = "closed",
}

interface Ticket {
  id: number;
  title: string;
  status: Status;
}

function formatTicket(t: Ticket): string {
  return \`#\${t.id} [\${t.status}] \${t.title}\`;
}

console.log(formatTicket({ id: 7, title: "Add tests", status: Status.Open }));`,
  "ts"
)}

<p>Running this prints:</p>

${codeBlock(
`#7 [open] Add tests`,
  "text"
)}

<p>
  <code>sunbeam</code> also supports <code>const enum</code>, merged <code>namespace</code>s,
  <code>Map</code>, <code>Set</code>, <code>Symbol</code> (including well-known symbols like
  <code>Symbol.iterator</code> and <code>Symbol.asyncIterator</code>), <code>BigInt</code>,
  <code>RegExp</code>, <code>Proxy</code>, and JSX/TSX in <code>.tsx</code> files.
</p>

${h2("Values on the BEAM")}
<p>
  Every JavaScript value is represented as an Erlang term. Immutable primitives map directly to BEAM terms,
  while mutable values (objects, arrays, maps, sets, functions) are stored in a shared ETS heap table and
  passed around by reference.
</p>

${table(
  ["JavaScript value", "BEAM representation"],
  [
    ["<code>undefined</code>, <code>null</code>", "atoms <code>undefined</code>, <code>null</code>"],
    ["<code>true</code>, <code>false</code>", "atoms <code>true</code>, <code>false</code>"],
    ["Finite <code>number</code>", "BEAM <code>integer()</code> or <code>float()</code>"],
    ["<code>NaN</code>, <code>Infinity</code>, <code>-Infinity</code>", "<code>{ts_num, nan | inf | neg_inf}</code>"],
    ["<code>string</code>", "UTF-8 <code>binary()</code>"],
    ["<code>bigint</code>", "<code>{ts_bigint, Int}</code>"],
    ["Object, Array, Map, Set, Function", "ETS reference (<code>{ts_obj, Ref}</code>, <code>{ts_arr, Ref}</code>, ...)"],
    ["<code>Buffer</code>, TypedArray", "<code>{ts_buf, Ref}</code>, <code>{ts_typed_arr, Ref}</code>"],
    ["BEAM <code>Pid</code>, <code>MonitorRef</code>", "native <code>pid()</code>, <code>reference()</code>"],
  ]
)}

${admonition(
  "note",
  "Note",
  `<p>Because mutable JavaScript objects live in a public ETS table, lightweight processes on the same node can read and update shared objects. When you send messages across <em>separate</em> BEAM nodes, <code>sunbeam</code> converts objects and arrays into plain Erlang terms automatically.</p>`
)}

${h2("Functions and closures")}
<p>
  Functions compile to native BEAM closures. If a closure reads a variable from an outer scope without
  reassigning it, the compiler stores that value directly in the closure's environment tuple. If the outer
  variable is mutated, the compiler allocates a shared mutable cell so changes are visible everywhere the
  closure runs.
</p>

${codeBlock(
`function makeAdder(step: number) {
  let total = 0;
  return () => {
    total += step;
    return total;
  };
}

const next = makeAdder(5);
console.log(next(), next(), next());`,
  "ts"
)}

${codeBlock(
`5 10 15`,
  "text"
)}

${h2("Classes")}
<p>
  Classes support inheritance with <code>extends</code> and <code>super</code>, private fields
  (<code>#field</code>), getters, setters, static methods, and parameter properties:
</p>

${codeBlock(
`class BankAccount {
  #balance: number;

  constructor(public readonly owner: string, initial: number) {
    this.#balance = initial;
  }

  get balance(): number {
    return this.#balance;
  }

  deposit(amount: number): number {
    this.#balance += amount;
    return this.#balance;
  }
}

const acct = new BankAccount("Ada", 100);
console.log(acct.owner, acct.deposit(25));`,
  "ts"
)}

${codeBlock(
`Ada 125`,
  "text"
)}

${h2("Async/await and generators")}
<p>
  An <code>async</code> function runs inside its own BEAM process and returns a <code>Promise</code>.
  <code>await</code> suspends that process until the promise settles, and a rejected promise throws into
  normal <code>try</code>/<code>catch</code> blocks.
</p>
<p>
  Generators (<code>function*</code>) and async generators (<code>async function*</code>) also run as
  BEAM processes, suspending on each <code>yield</code> and resuming when <code>.next()</code> is called.
</p>

${codeBlock(
`function* countdown(from: number) {
  for (let i = from; i > 0; i--) {
    yield i;
  }
}

async function doubleLater(n: number): Promise<number> {
  return n * 2;
}

async function main() {
  console.log([...countdown(3)]);
  console.log(await doubleLater(21));
}

main();`,
  "ts"
)}

${codeBlock(
`[ 3, 2, 1 ]
42`,
  "text"
)}

<p>
  Next, we will add an npm package and build an HTTP server with Express.
</p>
`,
};
