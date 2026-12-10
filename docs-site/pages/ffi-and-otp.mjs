import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "ffi-and-otp",
  title: "Erlang FFI and otp:*",
  group: "API Reference",
  description:
    "Import custom .erl files from TypeScript, call installed OTP modules via otp:*, generate type declarations, and understand JS to Erlang value mapping.",
  body: `
<p>
  <code>sunbeam</code> can call any Erlang module installed in your OTP 29 environment as well as custom
  <code>.erl</code> files in your project. Arguments and return values are converted between JavaScript
  and Erlang terms automatically.
</p>

${h2("Importing .erl files directly")}
<p>
  Save an Erlang module in your project directory, for example <code>src/math_extern.erl</code>:
</p>

${codeBlock(
`-module(math_extern).
-export([fib/1, dot_product/2, apply_twice/2]).

fib(0) -> 0;
fib(1) -> 1;
fib(N) -> fib(N - 1) + fib(N - 2).

dot_product(A, B) ->
    lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]).

apply_twice(Fun, X) ->
    Fun(Fun(X)).`,
  "erl"
)}

<p>
  Import it from TypeScript using its relative path. <code>sunbeam</code> compiles the <code>.erl</code>
  file with <code>erlc</code> automatically and lets you pass TypeScript functions as Erlang funs:
</p>

${codeBlock(
`import * as math from "./math_extern.erl";

console.log(math.fib(20));
console.log(math.dot_product([1, 2, 3], [4, 5, 6]));
console.log(math.apply_twice((x: number) => x * 3, 2));`,
  "ts"
)}

<p>Output:</p>

${codeBlock(
`6765
32
18`,
  "text"
)}

${h2("Calling OTP modules via \"otp:<module>\"")}
<p>
  Any Erlang/OTP module on the code path (over 1,320 modules in OTP 29) can be imported with the
  <code>"otp:"</code> prefix:
</p>

${codeBlock(
`import * as lists from "otp:lists";
import * as maps from "otp:maps";
import * as calendar from "otp:calendar";

console.log(lists.map((x: number) => x * 10, [1, 2, 3]));
console.log(lists.foldl((el: number, acc: number) => acc + el, 0, [1, 2, 3, 4]));
console.log(maps.merge({ a: 1 }, { b: 2 }));
console.log(calendar.day_of_the_week(2026, 12, 8));`,
  "ts"
)}

${codeBlock(
`[ 10, 20, 30 ]
10
{ a: 1, b: 2 }
2`,
  "text"
)}

${h2("Generating TypeScript declarations for OTP")}
<p>
  Run <code>sb gen-otp-types</code> to inspect all OTP modules installed on your system and write
  <code>declare module "otp:*"</code> files for your editor:
</p>

${codeBlock(
`sb gen-otp-types -o types/otp`,
  "bash"
)}

${h2("Value conversion table")}
<p>
  When calling across the TypeScript / Erlang boundary, values convert as follows:
</p>

${table(
  ["TypeScript", "To Erlang", "From Erlang", "TypeScript"],
  [
    ["<code>number</code>", "<code>integer() | float()</code>", "<code>integer() | float()</code>", "<code>number</code>"],
    ["<code>boolean</code>, <code>null</code>, <code>undefined</code>", "matching atom", "<code>true</code>, <code>false</code>, <code>null</code>, <code>undefined</code>", "JS primitive"],
    ["<code>string</code>", "UTF-8 <code>binary()</code>", "UTF-8 <code>binary()</code>", "<code>string</code>"],
    ["<code>Array</code>", "<code>list()</code>", "<code>list()</code>", "<code>Array</code>"],
    ["Plain object", "<code>map()</code> (binary keys)", "<code>map()</code>", "Plain object"],
    ["<code>Buffer</code> / TypedArray", "<code>binary()</code>", "Non-UTF8 <code>binary()</code>", "<code>{ts_otp_bin, Bin}</code>"],
    ["<code>bigint</code>", "<code>integer()</code>", "other <code>atom()</code>", "Atom handle (coerces to string)"],
    ["Function / closure", "Erlang <code>fun/0..8</code>", "<code>tuple()</code>", "Array-like destructurable tuple"],
    ["<code>Pid</code>, <code>MonitorRef</code>", "<code>pid()</code>, <code>reference()</code>", "<code>pid()</code>, <code>reference()</code>, <code>port()</code>", "Opaque handle"],
  ]
)}

${h3("Explicit Erlang terms with otp:interop")}
<p>
  When you use the <code>"sunbeam"</code> standard library (<code>defineServer</code>,
  <code>GenServer</code>, <code>Supervisor</code>, <code>ETS</code>, <code>Cache</code>,
  <code>PubSub</code>, <code>Cluster</code>), you do not need <code>"otp:interop"</code>. If you call a
  low-level Erlang function that specifically requires an atom, tuple, or charlist,
  <code>"otp:interop"</code> provides explicit constructors:
</p>

${codeBlock(
`import * as interop from "otp:interop";

const tag = interop.atom("ok");
const pair = interop.tuple(tag, 42);
const chars = interop.charlist("*.ts");

const [first, second] = pair;
console.log(String(first), second, interop.isTuple(pair));`,
  "ts"
)}

${codeBlock(
`ok 42 true`,
  "text"
)}

${admonition(
  "note",
  "Guides and internals",
  `<p>For step-by-step walkthroughs, see <a href="howto-erlang-ffi.html">Write and Call Custom Erlang Modules</a> and <a href="howto-native-nifs.html">Write and Load Native C/Rust NIFs</a>. For details on the built-in C/SIMD NIF layer, see <a href="internals-nifs.html">Native C and SIMD NIF Layer</a>.</p>`
)}
`,
};
