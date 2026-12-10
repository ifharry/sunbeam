import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-testing",
  title: "Testing with sb test and node:test",
  group: "How-To Guides",
  description:
    "Discover and run TypeScript tests with sb test, use node:test suites, hooks, subtests, mocks, and node:assert/strict, and test defineServer actors, Supervisor crash recovery, and HTTP servers.",
  body: `
<p>
  <code>sb test</code> is a built-in test runner compatible with Node.js's <code>node:test</code>
  and <code>node:assert/strict</code> modules. Each discovered test file compiles and executes in
  its own isolated OTP 29 BEAM VM instance, so registered actor names, ETS tables, and timers from
  one test file never leak into another.
</p>

${h2("1. File discovery and CLI options")}
<p>
  Run <code>sb test</code> from your project root to discover and execute tests automatically:
</p>

${codeBlock(
`# Run all discovered test files
sb test

# Run specific directories or files
sb test tests/ src/counter.test.ts

# Filter by substring in the file path and stop on first failure
sb test --filter "inventory" --bail

# Include external Erlang sources used by your tests
sb test --extern-dir erl/`,
  "bash"
)}

<p><code>sb test</code> automatically discovers files matching any of these patterns:</p>
<ul>
  <li>Filenames ending in <code>*.test.*</code>, <code>*_test.*</code>, or <code>*.spec.*</code> (for example <code>cart.test.ts</code>, <code>auth.spec.mts</code>).</li>
  <li>Filenames starting with <code>test-*</code> or named <code>test.*</code>.</li>
  <li>Any TypeScript or JavaScript file inside a <code>test/</code>, <code>tests/</code>, <code>__tests__/</code>, or <code>test-*/</code> directory.</li>
</ul>
<p>
  Declaration files (<code>*.d.ts</code>) and directories such as <code>node_modules</code>,
  <code>.git</code>, <code>dist</code>, <code>dist-beam</code>, <code>target</code>,
  <code>otp-types</code>, and <code>fixtures</code> are skipped automatically.
</p>

${table(
  ["Flag", "Description"],
  [
    ["<code>-f, --filter &lt;pattern&gt;</code>", "Only run test files whose path contains <code>pattern</code>."],
    ["<code>--bail</code>", "Stop immediately after the first failing test file."],
    ["<code>--tsconfig &lt;path&gt;</code>", "Use a specific <code>tsconfig.json</code> during compilation."],
    ["<code>--extern-dir &lt;dir&gt;</code>", "Compile extra <code>.erl</code> modules from <code>dir</code> for the test run."],
  ]
)}

${h2("2. Writing suites, hooks, subtests, and mocks with node:test")}
<p>
  <code>node:test</code> exports <code>test</code>, <code>describe</code>, <code>it</code>,
  lifecycle hooks (<code>before</code>, <code>after</code>, <code>beforeEach</code>,
  <code>afterEach</code>), test context subtests (<code>t.test</code> and <code>t.after</code>),
  and function/method mocking (<code>mock.fn</code>, <code>mock.method</code>,
  <code>mock.reset</code>):
</p>

${codeBlock(
`import {
  test,
  describe,
  it,
  before,
  after,
  beforeEach,
  afterEach,
  mock,
} from "node:test";
import assert from "node:assert/strict";

describe("pricing calculator", () => {
  let taxRate = 0;

  before(() => {
    taxRate = 0.1;
  });

  after(() => {
    mock.reset();
  });

  beforeEach(() => {
    // Runs before every \`it\` in this \`describe\` block
  });

  afterEach(() => {
    mock.restoreAll();
  });

  it("applies percentage discounts and tax", () => {
    const subtotal = 100 * (1 - 0.2);
    const total = Math.round(subtotal * (1 + taxRate));
    assert.equal(total, 88);
  });

  it("records calls with mock.fn and mock.method", () => {
    const logger = {
      log(msg: string) {
        return \`live:\${msg}\`;
      },
    };

    const spy = mock.method(logger, "log", (msg: string) => \`stub:\${msg}\`);
    const notify = mock.fn((n: number) => n * 2);

    assert.equal(logger.log("ready"), "stub:ready");
    assert.equal(notify(21), 42);
    assert.equal(spy.mock.callCount(), 1);
    assert.deepEqual(spy.mock.calls[0].arguments, ["ready"]);
    assert.equal(notify.mock.calls[0].result, 42);

    // Restores the original \`logger.log\` method
    spy.mock.restore();
    assert.equal(logger.log("back"), "live:back");
  });
});

test("subtests and per-test cleanup", async (t) => {
  const events: string[] = [];
  t.after(() => {
    events.push("cleaned");
  });

  await t.test("parses positive integers", () => {
    assert.equal(Number.parseInt("42", 10), 42);
  });

  await t.test("rejects invalid JSON", () => {
    assert.throws(() => JSON.parse("{bad"), SyntaxError);
  });
});`,
  "ts"
)}

${h2("3. Testing defineServer actors")}
<p>
  Test <code>defineServer</code> actors directly by starting a fresh instance in each test (without
  registering a shared global name, or by stopping it inside <code>t.after</code> /
  <code>afterEach</code>). Synchronous calls return immediately, while asynchronous casts can be
  verified with a subsequent call because BEAM processes handle mailbox messages strictly in FIFO
  order:
</p>

${codeBlock(
`import { describe, it, afterEach } from "node:test";
import assert from "node:assert/strict";
import { defineServer, type DefinedServerHandle } from "sunbeam";

const Cart = defineServer({
  init: (initial: string[]) => [...initial],
  calls: {
    items: (state) => [state, state],
    add: (state, sku: string) => {
      const next = [...state, sku];
      return [next.length, next];
    },
  },
  casts: {
    clear: () => [],
  },
});

describe("Cart server", () => {
  let cart: ReturnType<typeof Cart.startLink> | null = null;

  afterEach(() => {
    if (cart && cart.alive()) {
      cart.stop();
    }
    cart = null;
  });

  it("tracks items across calls and casts", () => {
    cart = Cart.startLink(["mug"]);

    assert.equal(cart.add("shirt"), 2);
    assert.deepEqual(cart.items(), ["mug", "shirt"]);

    // Casts are processed before the next synchronous call
    cart.clear();
    assert.deepEqual(cart.items(), []);
  });
});`,
  "ts"
)}

${h2("4. Testing Supervisor crash recovery with Process.exit")}
<p>
  To verify that your supervision tree actually recovers from faults, kill a child process using
  <code>Process.exit(pid, "kill")</code>, wait briefly for OTP to restart it, and assert that the
  registered actor has a brand-new PID and clean initial state:
</p>

${codeBlock(
`import { test } from "node:test";
import assert from "node:assert/strict";
import { defineServer, Supervisor, Process, GenServer } from "sunbeam";

const Counter = defineServer({
  init: (start: number) => start,
  calls: {
    get: (n) => [n, n],
    inc: (n, by: number) => [n + by, n + by],
  },
});

test("Supervisor restarts a killed child with fresh state", (t) => {
  const sup = Supervisor.startLink({
    strategy: "one_for_one",
    maxRestarts: 5,
    maxSeconds: 5,
    children: [Counter.childSpec(10, { name: "test_counter" })],
  });
  t.after(() => sup.stop());

  const counter = Counter.connect("test_counter");
  assert.equal(counter.inc(7), 17);

  const beforeRef = GenServer.whereis("test_counter");
  assert.ok(beforeRef, "expected counter to be registered");
  const oldPid = beforeRef.pid;

  // Force an untrappable kill signal to simulate a hard crash
  Process.exit(oldPid, "kill");

  // Poll until OTP restarts the child under the same registered name
  let restartedPid = oldPid;
  for (let i = 0; i < 40; i++) {
    const current = GenServer.whereis("test_counter");
    if (current && current.pid !== oldPid) {
      restartedPid = current.pid;
      break;
    }
    Process.sleep(10);
  }

  assert.notEqual(restartedPid, oldPid, "supervisor should start a new process");
  assert.equal(counter.get(), 10, "restarted worker should reset to init arg");
});`,
  "ts"
)}

${h2("5. Testing HTTP APIs with server.listen(0) and fetch")}
<p>
  Bind test HTTP servers to port <code>0</code> on <code>127.0.0.1</code> so the OS assigns an
  ephemeral free port and tests never collide in CI. Read the bound port from
  <code>server.address()</code>, send real HTTP requests with <code>fetch</code>, and close the
  server in <code>t.after</code>:
</p>

${codeBlock(
`import http from "node:http";
import type { AddressInfo } from "node:net";
import { test } from "node:test";
import assert from "node:assert/strict";

function createApiServer() {
  return http.createServer((req, res) => {
    if (req.method === "GET" && req.url === "/ping") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true }));
      return;
    }
    res.writeHead(404, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "not_found" }));
  });
}

test("GET /ping returns 200 JSON and unknown routes return 404", async (t) => {
  const server = createApiServer();

  await new Promise<void>((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve());
  });
  t.after(() => new Promise<void>((resolve) => server.close(() => resolve())));

  const { port } = server.address() as AddressInfo;
  const baseUrl = \`http://127.0.0.1:\${port}\`;

  const okRes = await fetch(\`\${baseUrl}/ping\`);
  assert.equal(okRes.status, 200);
  assert.deepEqual(await okRes.json(), { ok: true });

  const missRes = await fetch(\`\${baseUrl}/missing\`);
  assert.equal(missRes.status, 404);
});`,
  "ts"
)}

<p>Running <code>sb test</code> prints per-file timings and a summary:</p>

${codeBlock(
`PASS tests/pricing.test.ts (184ms)
PASS tests/cart.test.ts (162ms)
PASS tests/supervisor.test.ts (215ms)
PASS tests/http.test.ts (198ms)

Tests: 4 passed, 0 failed, 4 total (0.76s)`,
  "text"
)}

${admonition(
  "tip",
  "Avoid hanging test files",
  `<p>Always stop long-lived servers, supervisors, HTTP listeners, and <code>setInterval</code> timers in <code>after</code>, <code>afterEach</code>, or <code>t.after</code>. Leaving an open HTTP listener or active interval running can keep the test file's BEAM process alive longer than expected.</p>`
)}
`,
};
