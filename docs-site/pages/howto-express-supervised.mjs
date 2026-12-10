import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-express-supervised",
  title: "Supervised Hot-Reloadable Express API",
  group: "How-To Guides",
  description:
    "Step-by-step guide to building an Express API backed by a supervised defineServer actor and Cache, bundling a release, and upgrading live state with codeChange and sb reload.",
  body: `
<p>
  This guide walks through building a small HTTP API with Express where request handlers delegate
  writes to a supervised <code>defineServer</code> actor and serve hot reads from an in-memory
  <code>Cache</code>. At the end, you will package the service with <code>sb bundle</code>, change
  the business logic and state shape, and push the new version into the running BEAM node with
  <code>sb reload</code> without dropping connections or losing state.
</p>

${h2("1. Scaffold the project and install Express")}
<p>
  Start from a fresh project directory and install <code>express</code> along with its TypeScript
  definitions:
</p>

${codeBlock(
`sb init catalog-api
cd catalog-api
sb add express
sb add -D @types/express`,
  "bash"
)}

<p>
  <code>sb init</code> creates <code>package.json</code>, <code>tsconfig.json</code>,
  <code>sunbeam.d.ts</code>, and <code>src/index.ts</code>. We will split the code into two source
  files so the stateful actor lives in its own module and can be hot-upgraded cleanly:
</p>

${codeBlock(
`catalog-api/
├── package.json
├── tsconfig.json
├── sunbeam.d.ts
└── src/
    ├── inventory.ts   # Supervised defineServer actor
    └── index.ts       # Application tree + Express routes`,
  "text"
)}

${h2("2. Build the inventory actor")}
<p>
  Create <code>src/inventory.ts</code>. Keeping mutable domain state inside a
  <code>defineServer</code> actor serializes writes in a single BEAM process mailbox while Express
  handles HTTP connections in parallel across all CPU cores:
</p>

${codeBlock(
`import { defineServer, Cache } from "sunbeam";

export interface Product {
  sku: string;
  name: string;
  priceCents: number;
  stock: number;
}

export interface InventoryState {
  items: Record<string, Product>;
  revision: number;
}

export const CACHE_NAME = "product_cache";

export const Inventory = defineServer({
  init: (seed: Product[]): InventoryState => {
    const items: Record<string, Product> = {};
    for (const p of seed) {
      items[p.sku] = p;
    }
    return { items, revision: 1 };
  },

  calls: {
    list: (state) => [Object.values(state.items), state],

    get: (state, sku: string) => [state.items[sku] ?? null, state],

    upsert: (state, product: Product) => {
      const next: InventoryState = {
        items: { ...state.items, [product.sku]: product },
        revision: state.revision + 1,
      };
      // Invalidate the cached product entry on write
      Cache.delete(CACHE_NAME, product.sku);
      return [product, next];
    },

    reserve: (state, sku: string, qty: number) => {
      const current = state.items[sku];
      if (!current) {
        return [{ ok: false as const, error: "not_found" }, state];
      }
      if (qty <= 0 || current.stock < qty) {
        return [{ ok: false as const, error: "insufficient_stock" }, state];
      }
      const updated: Product = { ...current, stock: current.stock - qty };
      const next: InventoryState = {
        items: { ...state.items, [sku]: updated },
        revision: state.revision + 1,
      };
      Cache.delete(CACHE_NAME, sku);
      return [{ ok: true as const, product: updated }, next];
    },

    meta: (state) => [
      { version: "v1", revision: state.revision, count: Object.keys(state.items).length },
      state,
    ],
  },
});`,
  "ts"
)}

${h2("3. Wire Application.start, Cache, and Express")}
<p>
  Replace <code>src/index.ts</code>. Start the <code>Cache</code> and <code>Inventory</code> server
  under <code>Application.start</code> with a <code>"one_for_one"</code> supervisor before binding
  Express to port <code>3000</code>. If either child crashes, OTP restarts it automatically without
  taking down the HTTP listener.
</p>

${codeBlock(
`import express from "express";
import { Application, Cache } from "sunbeam";
import { Inventory, CACHE_NAME, type Product } from "./inventory.ts";

const SEED_PRODUCTS: Product[] = [
  { sku: "beam-mug", name: "BEAM Ceramic Mug", priceCents: 1800, stock: 25 },
  { sku: "otp-shirt", name: "OTP 29 T-Shirt", priceCents: 2800, stock: 40 },
];

Application.start({
  name: "catalog_app",
  strategy: "one_for_one",
  children: [
    Cache.childSpec({ name: CACHE_NAME, ttlMs: 30_000, sweepIntervalMs: 5_000 }),
    Inventory.childSpec(SEED_PRODUCTS, { name: "inventory" }),
  ],
});

// Connect via registered name so lookups continue working after restarts or reloads
const inventory = Inventory.connect("inventory");

const app = express();
app.use(express.json());

app.get("/health", (_req, res) => {
  res.json({
    status: "ok",
    inventory: inventory.meta(),
    cache: Cache.stats(CACHE_NAME),
  });
});

app.get("/products", (_req, res) => {
  res.json(inventory.list());
});

app.get("/products/:sku", (req, res) => {
  const { sku } = req.params;
  const cached = Cache.get<string, Product>(CACHE_NAME, sku);
  if (cached) {
    res.setHeader("x-cache", "hit");
    res.json(cached);
    return;
  }

  const product = inventory.get(sku);
  if (!product) {
    res.status(404).json({ error: "Product not found" });
    return;
  }

  Cache.set(CACHE_NAME, sku, product, 30_000);
  res.setHeader("x-cache", "miss");
  res.json(product);
});

app.post("/products/:sku/reserve", (req, res) => {
  const qty = Number(req.body?.qty ?? 1);
  const result = inventory.reserve(req.params.sku, qty);
  if (!result.ok) {
    const status = result.error === "not_found" ? 404 : 409;
    res.status(status).json({ error: result.error });
    return;
  }
  res.json(result.product);
});

app.use((err: Error, _req: any, res: any, _next: any) => {
  res.status(500).json({ error: err.message });
});

const port = Number(process.env.PORT ?? 3000);
app.listen(port, "127.0.0.1", () => {
  console.log(\`catalog-api listening on http://127.0.0.1:\${port}\`);
});`,
  "ts"
)}

${admonition(
  "tip",
  "Why connect by registered name",
  `<p>Calling <code>Inventory.connect("inventory")</code> resolves the actor by its registered OTP name on every request rather than pinning a single PID. If the supervisor restarts <code>inventory</code> after a fault, your Express routes immediately talk to the new process.</p>`
)}

<p>
  During local development, run <code>sb watch src/index.ts</code> to automatically hot-reload changed
  modules on save while keeping the Express server and live actor state running. For production releases,
  bundle and reload explicitly as shown below.
</p>

${h2("4. Bundle and run as a named BEAM node")}
<p>
  Package the application into a release directory with <code>sb bundle</code>, then start the
  launcher with <code>--sname</code> and <code>--cookie</code> so it can accept hot code upgrades:
</p>

${codeBlock(
`sb bundle src/index.ts -o dist --name catalog-api --version 1.0.0
./dist/catalog-api --sname catalog --cookie deploy_secret`,
  "bash"
)}

<p>In a second terminal, mutate the live inventory state and inspect the health endpoint:</p>

${codeBlock(
`curl -s -X POST http://127.0.0.1:3000/products/beam-mug/reserve \\
  -H "content-type: application/json" \\
  -d '{"qty": 3}'
# {"sku":"beam-mug","name":"BEAM Ceramic Mug","priceCents":1800,"stock":22}

curl -s http://127.0.0.1:3000/health
# {"status":"ok","inventory":{"version":"v1","revision":2,"count":2},"cache":{"size":0,"hits":0,"misses":0,"evictions":0}}`,
  "bash"
)}

<p>
  Leave the bundled node running. The live <code>inventory</code> process now holds
  <code>stock: 22</code> for <code>beam-mug</code> and <code>revision: 2</code>.
</p>

${h2("5. Add codeChange and upgrade without downtime")}
<p>
  Suppose version 2 introduces a <code>reservedTotal</code> counter in <code>InventoryState</code>
  and updates <code>meta()</code> to report <code>version: "v2"</code>. Add a
  <code>codeChange</code> callback to <code>src/inventory.ts</code> so OTP migrates the live v1
  state in place instead of resetting it:
</p>

${codeBlock(
`export interface InventoryStateV2 {
  items: Record<string, Product>;
  revision: number;
  reservedTotal: number;
}

export const Inventory = defineServer({
  init: (seed: Product[]): InventoryStateV2 => {
    const items: Record<string, Product> = {};
    for (const p of seed) {
      items[p.sku] = p;
    }
    return { items, revision: 1, reservedTotal: 0 };
  },

  calls: {
    list: (state) => [Object.values(state.items), state],
    get: (state, sku: string) => [state.items[sku] ?? null, state],

    upsert: (state, product: Product) => {
      const next: InventoryStateV2 = {
        ...state,
        items: { ...state.items, [product.sku]: product },
        revision: state.revision + 1,
      };
      Cache.delete(CACHE_NAME, product.sku);
      return [product, next];
    },

    reserve: (state, sku: string, qty: number) => {
      const current = state.items[sku];
      if (!current) {
        return [{ ok: false as const, error: "not_found" }, state];
      }
      if (qty <= 0 || current.stock < qty) {
        return [{ ok: false as const, error: "insufficient_stock" }, state];
      }
      const updated: Product = { ...current, stock: current.stock - qty };
      const next: InventoryStateV2 = {
        items: { ...state.items, [sku]: updated },
        revision: state.revision + 1,
        reservedTotal: state.reservedTotal + qty,
      };
      Cache.delete(CACHE_NAME, sku);
      return [{ ok: true as const, product: updated }, next];
    },

    meta: (state) => [
      {
        version: "v2",
        revision: state.revision,
        reservedTotal: state.reservedTotal,
        count: Object.keys(state.items).length,
      },
      state,
    ],
  },

  codeChange: (_oldVsn, oldState: any, _extra) => ({
    ok: {
      items: oldState.items,
      revision: oldState.revision,
      reservedTotal: oldState.reservedTotal ?? 0,
    },
  }),
});`,
  "ts"
)}

<p>
  Now push the updated module directly into the running node with <code>sb reload</code>:
</p>

${codeBlock(
`sb reload --node catalog@$(hostname -s) --cookie deploy_secret src/index.ts`,
  "bash"
)}

<p>Expected output:</p>

${codeBlock(
`sunbeam reload catalog@myhost [142ms]
  ✓ upgraded module sunbeam$mod$src_inventory_ts_...
  ✓ upgraded module sunbeam$mod$src_index_ts_...
  ✓ 2 module(s) reloaded, 1 live GenServer(s) upgraded (zero downtime)`,
  "text"
)}

<p>Verify that the live stock count was preserved and the v2 logic is active immediately:</p>

${codeBlock(
`curl -s http://127.0.0.1:3000/products/beam-mug
# {"sku":"beam-mug","name":"BEAM Ceramic Mug","priceCents":1800,"stock":22}

curl -s -X POST http://127.0.0.1:3000/products/beam-mug/reserve \\
  -H "content-type: application/json" \\
  -d '{"qty": 2}'
# {"sku":"beam-mug","name":"BEAM Ceramic Mug","priceCents":1800,"stock":20}

curl -s http://127.0.0.1:3000/health
# {"status":"ok","inventory":{"version":"v2","revision":3,"reservedTotal":2,"count":2},"cache":{"size":0,"hits":0,"misses":1,"evictions":0}}`,
  "bash"
)}

${h2("Troubleshooting")}
${table(
  ["Symptom", "Cause and fix"],
  [
    ["<code>unreachable node catalog@...</code>", "Confirm the target node was started with <code>--sname</code> (or <code>--name</code>) and the exact same <code>--cookie</code>. Check that <code>epmd</code> is running."],
    ["<code>0 live GenServer(s) upgraded</code>", "Compiled BEAM module names are derived from the relative file path. If you moved or renamed <code>src/inventory.ts</code>, the new module will not match the running process's module atom."],
    ["<code>codeChange</code> throws during upgrade", "Make <code>codeChange</code> defensive (for example, <code>oldState.reservedTotal ?? 0</code>) so re-applying the same reload twice stays idempotent."],
    ["Route handler changes did not take effect", "Closures captured at startup inside <code>app.get(...)</code> keep calling the module exports they reference. Put business logic in exported actor methods or helper functions on imported modules so reloads swap the implementation automatically."],
  ]
)}
`,
};
