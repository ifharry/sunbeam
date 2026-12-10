import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "api-nodejs-stdlib",
  title: "Node.js Standard Library",
  group: "API Reference",
  description:
    "Reference for all Node.js standard library modules and globals implemented in sunbeam on Erlang/OTP 29.",
  body: `
<p>
  <code>sunbeam</code> implements the Node.js v24.22.3 standard library in <code>runtime/erl/node/</code>
  (backed by native C NIFs in <code>runtime/nif/</code> where available). Every module can be imported
  using either the <code>"node:&lt;name&gt;"</code> prefix or the bare name (both ESM <code>import</code>
  and CommonJS <code>require</code>).
</p>

${h2("Globals")}
<p>Installed on <code>globalThis</code> before module execution:</p>
<ul>
  <li><code>console</code>, <code>process</code>, <code>Buffer</code>, <code>URL</code>, <code>URLSearchParams</code></li>
  <li><code>TextEncoder</code>, <code>TextDecoder</code>, <code>atob</code>, <code>btoa</code>, <code>structuredClone</code></li>
  <li><code>fetch</code>, <code>Headers</code>, <code>Request</code>, <code>Response</code>, <code>FormData</code>, <code>Blob</code>, <code>File</code></li>
  <li><code>AbortController</code>, <code>AbortSignal</code>, <code>Event</code>, <code>EventTarget</code>, <code>CustomEvent</code></li>
  <li><code>setTimeout</code>, <code>clearTimeout</code>, <code>setInterval</code>, <code>clearInterval</code>, <code>setImmediate</code>, <code>clearImmediate</code>, <code>queueMicrotask</code></li>
  <li><code>performance</code>, <code>crypto</code> (WebCrypto), <code>ReadableStream</code>, <code>WritableStream</code>, <code>TransformStream</code></li>
</ul>

${h2("Files, Paths, and OS")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:fs</code>, <code>node:fs/promises</code>", "<code>readFileSync</code>, <code>writeFileSync</code>, <code>appendFileSync</code>, <code>statSync</code>, <code>lstatSync</code>, <code>readdirSync</code>, <code>mkdirSync</code>, <code>rmSync</code>, <code>unlinkSync</code>, <code>renameSync</code>, <code>copyFileSync</code>, <code>existsSync</code>, <code>accessSync</code>, <code>realpathSync</code>, <code>symlinkSync</code>, <code>createReadStream</code>, <code>createWriteStream</code>, <code>watch</code>, plus Promise equivalents. Uses direct POSIX NIF syscalls."],
    ["<code>node:path</code>, <code>path/posix</code>, <code>path/win32</code>", "<code>join</code>, <code>resolve</code>, <code>normalize</code>, <code>dirname</code>, <code>basename</code>, <code>extname</code>, <code>parse</code>, <code>format</code>, <code>relative</code>, <code>isAbsolute</code>, <code>sep</code>, <code>delimiter</code>."],
    ["<code>node:os</code>", "<code>platform</code>, <code>arch</code>, <code>cpus</code>, <code>hostname</code>, <code>homedir</code>, <code>tmpdir</code>, <code>endianness</code>, <code>freemem</code>, <code>totalmem</code>, <code>uptime</code>, <code>networkInterfaces</code>, <code>EOL</code>, <code>constants</code>."],
    ["<code>node:process</code>", "<code>argv</code>, <code>env</code>, <code>cwd</code>, <code>chdir</code>, <code>exit</code>, <code>pid</code>, <code>ppid</code>, <code>platform</code>, <code>arch</code>, <code>version</code>, <code>versions</code>, <code>hrtime.bigint</code>, <code>nextTick</code>, <code>stdout</code>, <code>stderr</code>, <code>stdin</code>, <code>memoryUsage</code>, <code>on</code>."],
  ]
)}

${h2("Networking and HTTP")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:http</code>", "<code>createServer</code>, <code>Server</code>, <code>IncomingMessage</code>, <code>ServerResponse</code>, <code>request</code>, <code>get</code>, <code>Agent</code>, <code>STATUS_CODES</code>, <code>METHODS</code>. Multi-acceptor supervised under <code>sunbeam_node_sup</code> with parallel per-connection BEAM processes and <code>'upgrade'</code> socket handoff."],
    ["<code>node:https</code>, <code>node:http2</code>", "<code>https.createServer({ key, cert }, handler)</code>, <code>https.request</code>, <code>https.get</code>. TLS 1.3 backed by OpenSSL 3.5.5."],
    ["<code>node:net</code>", "<code>createServer</code>, <code>createConnection</code> / <code>connect</code>, <code>Server</code>, <code>Socket</code>, <code>isIP</code>, <code>isIPv4</code>, <code>isIPv6</code>. Supervised multi-acceptor TCP with per-socket crash isolation."],
    ["<code>node:tls</code>", "<code>createServer</code>, <code>connect</code>, <code>TLSSocket</code>, <code>createSecureContext</code>."],
    ["<code>node:dgram</code>", "<code>createSocket(\"udp4\" | \"udp6\")</code>, <code>bind</code>, <code>send</code>, <code>address</code>, <code>close</code>."],
    ["<code>node:dns</code>, <code>dns/promises</code>", "<code>lookup</code>, <code>resolve</code>, <code>resolve4</code>, <code>resolve6</code>, <code>resolveTxt</code>, <code>resolveSrv</code>, <code>reverse</code>."],
    ["<code>node:url</code>, <code>node:querystring</code>", "<code>URL</code>, <code>URLSearchParams</code>, <code>fileURLToPath</code>, <code>pathToFileURL</code>, <code>parse</code>, <code>format</code>; <code>querystring.parse</code> and <code>stringify</code> (single-pass C NIF)."],
  ]
)}

${h2("Buffers, Streams, Events, and Compression")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:buffer</code>", "<code>Buffer.from</code>, <code>alloc</code>, <code>allocUnsafe</code>, <code>concat</code>, <code>compare</code>, <code>isBuffer</code>, <code>byteLength</code>, scalar <code>read*</code>/<code>write*</code>, <code>subarray</code>, <code>slice</code>, <code>fill</code>, <code>swap16/32/64</code>, <code>indexOf</code>, <code>toString(\"utf8\" | \"hex\" | \"base64\" | \"base64url\" | \"latin1\")</code>. Backed by native C <code>mutbuf</code> + AVX2 NIFs."],
    ["<code>node:events</code>", "<code>EventEmitter</code> (<code>on</code>, <code>once</code>, <code>off</code>, <code>emit</code>, <code>removeAllListeners</code>, <code>listeners</code>, <code>setMaxListeners</code>), <code>events.once</code>, <code>EventTarget</code>."],
    ["<code>node:stream</code>, <code>stream/promises</code>, <code>stream/web</code>, <code>stream/consumers</code>", "<code>Readable</code>, <code>Writable</code>, <code>Duplex</code>, <code>Transform</code>, <code>PassThrough</code>, <code>pipeline</code>, <code>finished</code>, Web Streams, and stream consumers (<code>text</code>, <code>json</code>, <code>buffer</code>, <code>arrayBuffer</code>)."],
    ["<code>node:string_decoder</code>", "<code>StringDecoder</code> handling multi-byte UTF-8 and UTF-16 chunk boundaries."],
    ["<code>node:zlib</code>", "<code>gzip</code>, <code>gzipSync</code>, <code>gunzip</code>, <code>gunzipSync</code>, <code>deflate</code>, <code>deflateSync</code>, <code>inflate</code>, <code>inflateSync</code>, <code>deflateRaw</code>, <code>inflateRaw</code>, <code>brotliCompress</code>, <code>createGzip</code>, <code>createGunzip</code>. Backed by dirty-CPU <code>libdeflate</code>/zlib NIFs."],
  ]
)}

${h2("Crypto and SQLite")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:crypto</code>", "<code>createHash</code>, <code>createHmac</code>, <code>createCipheriv</code>, <code>createDecipheriv</code>, <code>pbkdf2</code>, <code>pbkdf2Sync</code>, <code>scrypt</code>, <code>scryptSync</code>, <code>randomBytes</code>, <code>randomUUID</code>, <code>randomInt</code>, <code>timingSafeEqual</code>, <code>generateKeyPairSync</code>, <code>sign</code>, <code>verify</code>, <code>webcrypto</code>. Backed by OpenSSL 3.5.5 NIFs."],
    ["<code>node:sqlite</code>", "<code>DatabaseSync</code> (<code>new DatabaseSync(\":memory:\" | path)</code>, <code>exec</code>, <code>prepare</code>, <code>StatementSync</code> <code>run</code>/<code>get</code>/<code>all</code>, <code>close</code>). Supports SQLite3 NIF with prepared statement caching and ETS fallback."],
  ]
)}

${codeBlock(
`import { DatabaseSync } from "node:sqlite";

const db = new DatabaseSync(":memory:");
db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)");
const insert = db.prepare("INSERT INTO items (name) VALUES (?)");
insert.run("alpha");
insert.run("beta");

const rows = db.prepare("SELECT id, name FROM items ORDER BY id").all();
console.log(rows); // [ { id: 1, name: 'alpha' }, { id: 2, name: 'beta' } ]
db.close();`,
  "ts"
)}

${h2("Concurrency, Processes, Timers, and Async Context")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:worker_threads</code>", "<code>Worker</code>, <code>isMainThread</code>, <code>parentPort</code>, <code>workerData</code>, <code>threadId</code>, <code>MessageChannel</code>, <code>MessagePort</code>. Each <code>Worker</code> runs as a lightweight BEAM process."],
    ["<code>node:child_process</code>", "<code>spawn</code>, <code>spawnSync</code>, <code>exec</code>, <code>execSync</code>, <code>execFile</code>, <code>execFileSync</code>, <code>fork</code>."],
    ["<code>node:timers</code>, <code>timers/promises</code>", "<code>setTimeout</code>, <code>setInterval</code>, <code>setImmediate</code>, plus Promise-based <code>timers/promises.setTimeout</code> and <code>setImmediate</code>."],
    ["<code>node:async_hooks</code>", "<code>AsyncLocalStorage</code> (<code>run</code>, <code>enterWith</code>, <code>getStore</code>, <code>exit</code>), <code>AsyncResource</code>."],
    ["<code>node:perf_hooks</code>", "<code>performance.now</code>, <code>mark</code>, <code>measure</code>, <code>PerformanceObserver</code>."],
    ["<code>node:cluster</code>", "<code>isPrimary</code>, <code>isMaster</code>, <code>isWorker</code>, <code>fork</code>, <code>workers</code>."],
  ]
)}

${h2("Testing, Utilities, and Runtime Introspection")}
${table(
  ["Module", "Key exports and behavior"],
  [
    ["<code>node:test</code>, <code>test/reporters</code>", "<code>test</code>, <code>describe</code>, <code>it</code>, <code>before</code>, <code>after</code>, <code>beforeEach</code>, <code>afterEach</code>, <code>mock</code> (<code>mock.fn</code>, <code>mock.method</code>), subtests."],
    ["<code>node:assert</code>, <code>assert/strict</code>", "<code>ok</code>, <code>strictEqual</code>, <code>notStrictEqual</code>, <code>deepStrictEqual</code>, <code>notDeepStrictEqual</code>, <code>throws</code>, <code>rejects</code>, <code>match</code>, <code>fail</code>, <code>AssertionError</code>."],
    ["<code>node:util</code>, <code>util/types</code>", "<code>format</code>, <code>inspect</code>, <code>promisify</code>, <code>callbackify</code>, <code>inherits</code>, <code>deprecate</code>, <code>parseArgs</code>, <code>stripVTControlCharacters</code>, <code>types.is*</code>."],
    ["<code>node:vm</code>, <code>node:module</code>, <code>node:v8</code>", "<code>vm.runInNewContext</code> / <code>Script</code>; <code>module.createRequire</code>, <code>builtinModules</code>, <code>isBuiltin</code>; <code>v8.serialize</code>, <code>deserialize</code>, <code>getHeapStatistics</code>."],
    ["<code>node:readline</code>, <code>readline/promises</code>, <code>node:tty</code>", "<code>createInterface</code>, <code>isatty</code>, <code>ReadStream</code>, <code>WriteStream</code>."],
    ["<code>node:diagnostics_channel</code>, <code>node:constants</code>, <code>node:punycode</code>, <code>node:console</code>", "Pub/sub diagnostic channels, OS/errno/fs constants, Punycode encoding, <code>Console</code> class."],
  ]
)}

${admonition(
  "note",
  "Compatibility details",
  `<p>See <a href="nodejs-compatibility.html">Compatibility and Benchmarks</a> for upstream test counts (122/122 unmodified official <code>nodejs/node</code> v24.22.3 tests and 20/20 differential tests) and measured performance against Bun and Node.js.</p>`
)}
`,
};
