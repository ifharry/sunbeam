import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-erlang-ffi",
  title: "Write and Call Custom Erlang Modules",
  group: "How-To Guides",
  description:
    "Write custom .erl modules and OTP gen_servers, import them from TypeScript, pass TS callbacks as Erlang funs, call otp:mnesia/dets/lists/timer, use otp:interop, and organize code with --extern-dir.",
  body: `
<p>
  Because <code>sunbeam</code> compiles TypeScript straight to BEAM bytecode, calling an Erlang
  module does not cross a serialization bridge or spawn a subprocess—it compiles to a direct
  BEAM external call. You can keep application orchestration in TypeScript while reaching into
  custom <code>.erl</code> modules for binary protocol parsing, pattern matching, or OTP
  applications such as <code>dets</code> and <code>mnesia</code>.
</p>

${h2("1. Write and import a custom .erl module")}
<p>
  Create <code>src/packet_parser.erl</code> alongside your TypeScript files. The
  <code>-module(...)</code> name must match the filename stem:
</p>

${codeBlock(
`-module(packet_parser).
-export([parse_frame/1, sum_matching/2, word_counts/1]).

%% Match a 2-byte big-endian version, 2-byte length, and payload binary
parse_frame(<<Version:16/big-unsigned, Len:16/big-unsigned, Payload:Len/binary, Rest/binary>>) ->
    #{
        <<"ok">> => true,
        <<"version">> => Version,
        <<"payload">> => Payload,
        <<"remaining">> => byte_size(Rest)
    };
parse_frame(_) ->
    #{<<"ok">> => false, <<"error">> => <<"invalid_frame">>}.

%% Accept a TypeScript predicate callback as a regular Erlang fun/1
sum_matching(Items, Pred) when is_list(Items), is_function(Pred, 1) ->
    lists:foldl(
        fun(Item, Acc) ->
            case Pred(Item) of
                true -> Acc + Item;
                _ -> Acc
            end
        end,
        0,
        Items
    ).

%% Count occurrences of words in a binary map
word_counts(Words) when is_list(Words) ->
    lists:foldl(
        fun(W, Acc) ->
            maps:update_with(W, fun(N) -> N + 1 end, 1, Acc)
        end,
        #{},
        Words
    ).`,
  "erl"
)}

<p>
  Import the <code>.erl</code> file from TypeScript using a relative path. <code>sb</code> invokes
  <code>erlc</code> automatically during compilation and links the resulting <code>.beam</code>
  file into your build and bundle:
</p>

${codeBlock(
`import * as parser from "./packet_parser.erl";

// Build a binary frame: version=1 (0x0001), len=4 (0x0004), payload="beam"
const frame = Buffer.from([0x00, 0x01, 0x00, 0x04, 0x62, 0x65, 0x61, 0x6d]);
console.log(parser.parse_frame(frame));

// Pass a TypeScript closure as an Erlang fun/1
const evenSum = parser.sum_matching([1, 2, 3, 4, 5, 6], (n: number) => n % 2 === 0);
console.log("evenSum:", evenSum);

console.log(parser.word_counts(["otp", "beam", "otp", "ts"]));`,
  "ts"
)}

<p>Run with <code>sb src/index.ts</code>:</p>

${codeBlock(
`{ ok: true, payload: 'beam', remaining: 0, version: 1 }
evenSum: 12
{ beam: 1, otp: 2, ts: 1 }`,
  "text"
)}

<p>
  Notice how Erlang maps with binary keys (<code>&lt;&lt;"ok"&gt;&gt; =&gt; true</code>) convert
  directly into plain TypeScript objects, lists convert to arrays, and TypeScript closures pass
  through as callable Erlang funs (up to arity 8).
</p>

${h2("2. Write an OTP gen_server in Erlang and call it from TypeScript")}
<p>
  When you want a process written directly in Erlang—for instance to reuse an existing OTP
  <code>gen_server</code>—expose thin helper functions that accept binary keys or return maps so
  TypeScript callers stay clean:
</p>

${codeBlock(
`-module(rate_bucket).
-behaviour(gen_server).

-export([start_link/2, take/2, stats/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2]).

start_link(Name, Capacity) when is_binary(Name), is_integer(Capacity) ->
    AtomName = binary_to_atom(Name, utf8),
    {ok, Pid} = gen_server:start_link({local, AtomName}, ?MODULE, Capacity, []),
    Pid.

take(Name, Tokens) when is_binary(Name), is_integer(Tokens) ->
    gen_server:call(binary_to_atom(Name, utf8), {take, Tokens}).

stats(Name) when is_binary(Name) ->
    gen_server:call(binary_to_atom(Name, utf8), stats).

stop(Name) when is_binary(Name) ->
    gen_server:stop(binary_to_atom(Name, utf8)).

init(Capacity) ->
    {ok, #{capacity => Capacity, remaining => Capacity}}.

handle_call({take, N}, _From, #{remaining := Rem} = State) when Rem >= N ->
    Next = State#{remaining => Rem - N},
    {reply, #{<<"allowed">> => true, <<"remaining">> => Rem - N}, Next};
handle_call({take, _N}, _From, #{remaining := Rem} = State) ->
    {reply, #{<<"allowed">> => false, <<"remaining">> => Rem}, State};
handle_call(stats, _From, #{capacity := Cap, remaining := Rem} = State) ->
    {reply, #{<<"capacity">> => Cap, <<"remaining">> => Rem}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.`,
  "erl"
)}

<p>Call it from TypeScript:</p>

${codeBlock(
`import * as bucket from "./rate_bucket.erl";

bucket.start_link("api_bucket", 5);
console.log(bucket.take("api_bucket", 3));
console.log(bucket.take("api_bucket", 4));
console.log(bucket.stats("api_bucket"));
bucket.stop("api_bucket");`,
  "ts"
)}

${codeBlock(
`{ allowed: true, remaining: 2 }
{ allowed: false, remaining: 2 }
{ capacity: 5, remaining: 2 }`,
  "text"
)}

${h2("3. Explicit Erlang terms with otp:interop")}
<p>
  JavaScript strings convert to Erlang UTF-8 binaries by default, and JavaScript arrays convert to
  Erlang lists. Many classic OTP modules—including <code>dets</code>, <code>mnesia</code>, and
  <code>file</code>—specifically expect Erlang <strong>atoms</strong>, <strong>tuples</strong>, or
  <strong>charlists</strong>. Use <code>"otp:interop"</code> to construct and inspect them
  explicitly:
</p>

${table(
  ["Function", "Purpose"],
  [
    ["<code>interop.atom(str)</code>", "Create an Erlang atom (e.g., <code>ok</code>, <code>set</code>, <code>ram_copies</code>)."],
    ["<code>interop.tuple(...items)</code>", "Create an Erlang tuple. Returned tuples are array-like and destructurable (<code>const [tag, val] = res</code>)."],
    ["<code>interop.charlist(str)</code>", "Create an Erlang character list (<code>list()</code> of codepoints) for legacy path/pattern APIs."],
    ["<code>interop.binary(val)</code>", "Wrap a string, <code>Buffer</code>, or byte array explicitly as an Erlang binary."],
    ["<code>interop.list(...items)</code>", "Construct an explicit Erlang list term."],
    ["<code>interop.isTuple / isAtom / isPid / isRef / isBinary</code>", "Type guards for inspecting opaque Erlang return values."],
  ]
)}

${h2("4. Call installed OTP modules (lists, timer, dets, mnesia)")}
<p>
  Every module in your OTP 29 installation is importable with the <code>"otp:&lt;module&gt;"</code>
  specifier.
</p>

${h3("otp:lists and otp:timer")}
${codeBlock(
`import * as lists from "otp:lists";
import * as timer from "otp:timer";

const [microseconds, sorted] = timer.tc(() =>
  lists.sort([42, 7, 19, 3, 99]),
);
console.log("sorted:", sorted, "in", microseconds, "us");`,
  "ts"
)}

${h3("Disk-backed key-value storage with otp:dets")}
<p>
  <code>dets</code> provides durable disk-backed ETS tables built into OTP. Pass explicit atoms and
  tuples for its option list and records:
</p>

${codeBlock(
`import * as dets from "otp:dets";
import * as interop from "otp:interop";

const tableName = interop.atom("sessions_dets");
const [openTag] = dets.open_file(tableName, [
  interop.tuple(interop.atom("file"), interop.charlist("/tmp/sessions.dets")),
  interop.tuple(interop.atom("type"), interop.atom("set")),
]);

if (String(openTag) !== "ok") {
  throw new Error(\`Failed to open dets table: \${openTag}\`);
}

dets.insert(tableName, interop.tuple("sess_101", { userId: 42, role: "admin" }));
const rows = dets.lookup(tableName, "sess_101");
const [_key, record] = rows[0];
console.log("loaded from dets:", record);

dets.sync(tableName);
dets.close(tableName);`,
  "ts"
)}

${h3("Transactional tables with otp:mnesia")}
<p>
  OTP's distributed database <code>mnesia</code> is also directly callable via
  <code>"otp:mnesia"</code> and <code>"otp:interop"</code>:
</p>

${codeBlock(
`import * as mnesia from "otp:mnesia";
import * as interop from "otp:interop";

mnesia.start();

const table = interop.atom("kv_store");
mnesia.create_table(table, [
  interop.tuple(interop.atom("attributes"), [
    interop.atom("key"),
    interop.atom("value"),
  ]),
]);

// Run an ACID transaction using a TypeScript closure
const [txStatus, value] = mnesia.transaction(() => {
  mnesia.write(interop.tuple(table, "theme", "dark"));
  const [row] = mnesia.read(table, "theme");
  const [_tbl, _k, val] = row;
  return val;
});

console.log(String(txStatus), value); // atomic dark
mnesia.stop();`,
  "ts"
)}

${h2("5. Generate OTP TypeScript declarations with sb gen-otp-types")}
<p>
  To get autocomplete and type checking for all 1,300+ modules in your installed OTP release, run
  <code>sb gen-otp-types</code>:
</p>

${codeBlock(
`sb gen-otp-types -o types/otp`,
  "bash"
)}

<p>
  Then include <code>types/otp/**/*</code> in <code>tsconfig.json</code>:
</p>

${codeBlock(
`{
  "include": ["src/**/*", "sunbeam.d.ts", "types/otp/**/*"]
}`,
  "json"
)}

${h2("6. Organize shared Erlang sources with --extern-dir")}
<p>
  If you keep a directory of Erlang modules that call each other (for example, an internal helper
  module not imported directly from TypeScript), pass <code>--extern-dir</code> to
  <code>sb run</code>, <code>sb build</code>, <code>sb bundle</code>, <code>sb test</code>, or
  <code>sb reload</code>:
</p>

${codeBlock(
`sb run --extern-dir erl/ src/index.ts
sb bundle --extern-dir erl/ src/index.ts -o dist --name my_app
sb test --extern-dir erl/`,
  "bash"
)}

<p>
  Every <code>.erl</code> file under <code>erl/</code> is compiled with <code>erlc</code> and placed
  on the BEAM code path (and inside <code>dist/ebin/</code> when bundling), so both your TypeScript
  files and other Erlang modules can call them immediately.
</p>

${admonition(
  "warning",
  "Common interop pitfalls",
  `<p>Three things cause most FFI errors: (1) forgetting <code>interop.atom(...)</code> when an OTP function matches an atom instead of a binary string; (2) calling a function with the wrong arity (<code>undef</code> error—check the Erlang module's <code>-export([...])</code> list); and (3) returning an improper list or raw binary containing invalid UTF-8 without converting or wrapping it.</p>`
)}
`,
};
