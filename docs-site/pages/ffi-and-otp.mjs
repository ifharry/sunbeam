import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "ffi-and-otp",
  title: "Erlang FFI, .erl & otp:*",
  group: "Distributed & Production",
  description:
    "Import custom .erl files directly from TypeScript, pass TypeScript callbacks into Erlang, call any of the 1,321+ installed OTP 29 modules via otp:*, generate types with tsbeam gen-otp-types, and leverage native C/AVX2 NIFs.",
  lead:
    "When you want to tap directly into Erlang's battle-tested ecosystem — from <code>mnesia</code> and <code>dets</code> to custom <code>.erl</code> modules — <code>tsbeam</code> gives you zero-friction, bidirectional interop with automatic JS ↔ Erlang term marshaling.",
  body: `
${h2("Importing Custom .erl Files Directly")}
<p>
  Place any Erlang source file alongside your TypeScript code and import it directly with a relative
  <code>.erl</code> path. <code>tsbeam</code> compiles referenced <code>.erl</code> modules automatically with
  <code>erlc</code> and exposes every exported Erlang function (dispatching across all arities!) as a
  callable TypeScript function.
</p>

${codeBlock(
`-module(math_extern).
-export([fib/1, dot_product/2, apply_twice/2, stats/1]).

fib(0) -> 0;
fib(1) -> 1;
fib(N) -> fib(N - 1) + fib(N - 2).

dot_product(A, B) ->
    lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]).

%% Higher-order Erlang function accepting a TypeScript callback!
apply_twice(Fun, X) ->
    Fun(Fun(X)).

stats(Nums) ->
    Count = length(Nums),
    Sum = lists:sum(Nums),
    #{<<"count">> => Count, <<"sum">> => Sum, <<"avg">> => Sum / Count}.`,
  "erl",
  "src/math_extern.erl"
)}

<p>Now import and call it straight from TypeScript — even passing TypeScript arrow functions as Erlang funs:</p>

${codeBlock(
`import * as math from "./math_extern.erl";

console.log(math.fib(20));                        // 6765
console.log(math.dot_product([1, 2, 3], [4, 5, 6])); // 32
console.log(math.stats([10, 20, 30, 40]));        // { count: 4, sum: 100, avg: 25 }

// TypeScript closures marshal directly to native Erlang funs!
const result = math.apply_twice((x: number) => x * 3, 2);
console.log(result); // 18`,
  "ts",
  "src/index.ts"
)}

${h2("Calling Any OTP 29 Library via \"otp:<module>\"")}
<p>
  Every Erlang/OTP 29 module installed on your system (<strong>1,321+ modules</strong> across 34 OTP applications)
  is importable immediately with the <code>"otp:&lt;module&gt;"</code> specifier:
</p>

${codeBlock(
`import * as lists from "otp:lists";
import * as maps from "otp:maps";
import * as otpCrypto from "otp:crypto";
import * as calendar from "otp:calendar";

// Pass TypeScript closures directly to Erlang higher-order functions!
const doubled = lists.map((x: number) => x * 10, [1, 2, 3, 4]);
console.log(doubled); // [10, 20, 30, 40]

const folded = lists.foldl((elem: number, acc: number) => acc + elem, 100, [1, 2, 3, 4]);
console.log(folded);  // 110

// Merge Erlang maps cleanly from plain JS objects
const merged = maps.merge({ lang: "tsbeam" }, { otp: 29, fast: true });
console.log(merged);  // { lang: "tsbeam", otp: 29, fast: true }

console.log("Day of week:", calendar.day_of_the_week(2026, 12, 8));`,
  "ts",
  "src/otp_demo.ts"
)}

${h2("Generating Full OTP TypeScript Declarations")}
<p>
  Run <code>tsbeam gen-otp-types</code> to introspect every installed OTP 29 module on your machine and
  generate ambient <code>declare module "otp:*"</code> TypeScript declarations for full IDE autocomplete:
</p>

${codeBlock(
`tsbeam gen-otp-types -o types/otp
# Generated 1,322 declare module "otp:*" declarations across 34 OTP applications`,
  "bash"
)}

${h2("JS ↔ Erlang Type Marshaling Table")}
<p>
  When values cross the boundary between TypeScript and an <code>"otp:*"</code> or <code>.erl</code> module,
  <code>tsbeam_otp</code> automatically converts types in both directions:
</p>

${table(
  ["JavaScript / TypeScript", "→ Erlang Term", "Erlang Term →", "JavaScript / TypeScript"],
  [
    ["<code>number</code>", "<code>integer() | float()</code>", "<code>integer() | float()</code>", "<code>number</code>"],
    ["<code>boolean</code> / <code>null</code> / <code>undefined</code>", "atoms (<code>true</code>, <code>false</code>, …)", "<code>true</code> / <code>false</code> / <code>null</code> / <code>undefined</code>", "JS primitive"],
    ["<code>string</code>", "UTF-8 <code>binary()</code>", "UTF-8 <code>binary()</code>", "<code>string</code>"],
    ["<code>Array</code>", "Proper Erlang <code>list()</code>", "Proper <code>list()</code>", "<code>Array</code>"],
    ["Plain <code>Object</code>", "Erlang <code>map()</code> (binary keys)", "<code>map()</code>", "Plain <code>Object</code>"],
    ["<code>Buffer</code> / TypedArray", "Raw <code>binary()</code>", "Non-UTF8 <code>binary()</code>", "<code>{ts_otp_bin, Bin}</code>"],
    ["<code>bigint</code>", "Arbitrary-precision <code>integer()</code>", "<code>atom()</code> (e.g. <code>ok</code>)", "String-friendly atom handle"],
    ["JS Function / Closure", "Native Erlang <code>fun/0..8</code>", "<code>tuple()</code>", "Destructurable array-like tuple"],
    ["<code>Pid</code> / <code>MonitorRef</code>", "Native <code>pid()</code> / <code>reference()</code>", "<code>pid()</code> / <code>reference()</code> / <code>port()</code>", "Opaque native handle"],
  ]
)}

${h3("Explicit Erlang Terms with \"otp:interop\"")}
<p>
  Remember: for day-to-day OTP concurrency (<code>GenServer</code>, <code>Supervisor</code>, <code>ETS</code>,
  <code>Cluster</code>), import from <code>"tsbeam"</code> — you never need <code>otp:interop</code>!
  When calling low-level Erlang functions that specifically require an Erlang atom, tuple, or charlist
  (e.g., <code>filelib:wildcard/1</code>), <code>"otp:interop"</code> gives you explicit constructors:
</p>

${codeBlock(
`import * as interop from "otp:interop";
import * as ets from "otp:ets";

// Explicit Erlang atom, tuple, and charlist helpers for low-level OTP APIs
const atomOk = interop.atom("ok");
const pair = interop.tuple("key", 42);
const chars = interop.charlist("*.ts");

// Returned Erlang tuples support indexing and array destructuring:
const [tag, value] = pair;
console.log(String(atomOk), tag, value, interop.isTuple(pair));`,
  "ts",
  "src/low_level_interop.ts"
)}

${h2("Native C / AVX2 NIF Acceleration")}
<p>
  <code>tsbeam</code> also ships with a high-performance native C NIF library
  (<code>runtime/nif/tsbeam_nif.c</code>, compiled with <code>-O3 -march=native -flto=auto</code>) using
  Erlang's dirty-CPU and dirty-IO schedulers so native C operations never block BEAM normal schedulers:
</p>
<ul>
  <li><strong>POSIX <code>fs</code> NIFs</strong> — direct <code>open</code>/<code>fstat</code>/<code>read</code>/<code>write</code>/<code>stat</code> syscalls bypassing Erlang's single-process <code>file_server_2</code>.</li>
  <li><strong>AVX2/SIMD <code>Buffer</code> &amp; <code>mutbuf</code></strong> — zero-copy mutable native byte buffers with vectorized hex, base64, swap, fill, compare, and <code>memmem</code> <code>indexOf</code>.</li>
  <li><strong>OpenSSL <code>libcrypto</code> &amp; <code>libdeflate</code></strong> — dirty-CPU parallel PBKDF2, SHA-256, HMAC, AES-256-GCM, gzip/gunzip, and deflate/inflate.</li>
  <li><strong>Native <code>libsqlite3</code></strong> — prepared statement caching and zero-copy parameter binding for <code>node:sqlite</code>.</li>
</ul>
`,
};
