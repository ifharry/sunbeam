import express from "express";
import path from "node:path";
import process from "node:process";
import strictAssert from "node:assert/strict";
import { createItemsRouter } from "./routes/items.ts";
import { requestIdMiddleware, requireApiKey } from "./middleware/auth.ts";

export function createApp(publicDir: string) {
  const app = express();

  app.use(requestIdMiddleware);
  app.use(express.json());
  app.use(express.urlencoded({ extended: true }));
  app.use("/static", express.static(publicDir));

  app.get("/health", (req: any, res: any) => {
    res.json({ status: "ok", runtime: "sunbeam-otp29", requestId: req.requestId });
  });

  app.post("/echo-form", (req: any, res: any) => {
    res.json({ received: req.body });
  });

  app.use("/api/items", requireApiKey, createItemsRouter());

  app.get("/api/boom", (_req: any, _res: any, next: any) => {
    next(new Error("intentional-express-boom"));
  });

  // 4-argument Express error middleware (relies on fn.length === 4!)
  app.use((err: any, req: any, res: any, _next: any) => {
    res.status(500).json({
      error: "internal_error",
      message: err?.message ?? String(err),
      requestId: req.requestId,
    });
  });

  return app;
}

async function runSelfTest(baseUrl: string) {
  const authHeaders = {
    "x-api-key": "sunbeam-secret",
    "content-type": "application/json",
  };

  // 1. Health endpoint + custom request-id middleware header
  const healthRes = await fetch(`${baseUrl}/health`);
  strictAssert.strictEqual(healthRes.status, 200);
  const reqId = healthRes.headers.get("x-request-id");
  strictAssert.ok(reqId && reqId.startsWith("req-"), "x-request-id header present");
  const healthBody = (await healthRes.json()) as any;
  strictAssert.strictEqual(healthBody.status, "ok");
  strictAssert.strictEqual(healthBody.runtime, "sunbeam-otp29");

  // 2. Static file serving (express.static)
  const staticRes = await fetch(`${baseUrl}/static/hello.txt`);
  strictAssert.strictEqual(staticRes.status, 200);
  const staticText = (await staticRes.text()).trim();
  strictAssert.strictEqual(staticText, "Hello from Express static file served on BEAM!");

  // 3. URL-encoded form body (express.urlencoded)
  const formRes = await fetch(`${baseUrl}/echo-form`, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: "framework=express&vm=beam",
  });
  strictAssert.strictEqual(formRes.status, 200);
  const formBody = (await formRes.json()) as any;
  strictAssert.strictEqual(formBody.received.framework, "express");
  strictAssert.strictEqual(formBody.received.vm, "beam");

  // 4. Auth middleware rejects missing API key with 401
  const unauthRes = await fetch(`${baseUrl}/api/items`);
  strictAssert.strictEqual(unauthRes.status, 401);
  const unauthBody = (await unauthRes.json()) as any;
  strictAssert.strictEqual(unauthBody.error, "unauthorized");

  // 5. GET /api/items (list all + query param filtering)
  const listRes = await fetch(`${baseUrl}/api/items`, { headers: authHeaders });
  strictAssert.strictEqual(listRes.status, 200);
  const listBody = (await listRes.json()) as any;
  strictAssert.strictEqual(listBody.count, 2);

  const filteredRes = await fetch(`${baseUrl}/api/items?category=books`, {
    headers: authHeaders,
  });
  strictAssert.strictEqual(filteredRes.status, 200);
  const filteredBody = (await filteredRes.json()) as any;
  strictAssert.strictEqual(filteredBody.count, 1);
  strictAssert.strictEqual(filteredBody.items[0].name, "OTP Handbook");

  // 6. POST /api/items (JSON body -> 201 Created)
  const createRes = await fetch(`${baseUrl}/api/items`, {
    method: "POST",
    headers: authHeaders,
    body: JSON.stringify({ name: "Distributed Erlang", category: "books", price: 55 }),
  });
  strictAssert.strictEqual(createRes.status, 201);
  const created = (await createRes.json()) as any;
  strictAssert.strictEqual(created.id, 3);
  strictAssert.strictEqual(created.name, "Distributed Erlang");

  // 7. GET /api/items/:id (found & 404)
  const getRes = await fetch(`${baseUrl}/api/items/3`, { headers: authHeaders });
  strictAssert.strictEqual(getRes.status, 200);
  const got = (await getRes.json()) as any;
  strictAssert.strictEqual(got.price, 55);

  const missingRes = await fetch(`${baseUrl}/api/items/999`, { headers: authHeaders });
  strictAssert.strictEqual(missingRes.status, 404);

  // 8. PUT /api/items/:id
  const putRes = await fetch(`${baseUrl}/api/items/3`, {
    method: "PUT",
    headers: authHeaders,
    body: JSON.stringify({ price: 60 }),
  });
  strictAssert.strictEqual(putRes.status, 200);
  const updated = (await putRes.json()) as any;
  strictAssert.strictEqual(updated.price, 60);

  // 9. DELETE /api/items/:id -> 204
  const delRes = await fetch(`${baseUrl}/api/items/3`, {
    method: "DELETE",
    headers: authHeaders,
  });
  strictAssert.strictEqual(delRes.status, 204);

  const afterDelRes = await fetch(`${baseUrl}/api/items/3`, { headers: authHeaders });
  strictAssert.strictEqual(afterDelRes.status, 404);

  // 10. 4-arg Express error middleware (GET /api/boom -> 500 JSON)
  const boomRes = await fetch(`${baseUrl}/api/boom`);
  strictAssert.strictEqual(boomRes.status, 500);
  const boomBody = (await boomRes.json()) as any;
  strictAssert.strictEqual(boomBody.error, "internal_error");
  strictAssert.strictEqual(boomBody.message, "intentional-express-boom");
}

async function main() {
  const publicDir = path.resolve(process.cwd(), "examples/express-api/public");
  const fallbackPublic = path.resolve(process.cwd(), "public");
  const staticDir = process.env.SUNBEAM_EXPRESS_PUBLIC || (
    (await import("node:fs")).default.existsSync(publicDir) ? publicDir : fallbackPublic
  );

  const app = createApp(staticDir);
  const serveMode = process.argv.includes("--serve");
  const listenPort = serveMode ? Number(process.env.PORT ?? 3000) : 0;

  const server = await new Promise<any>((resolve) => {
    const s = app.listen(listenPort, "127.0.0.1", () => resolve(s));
  });
  const addr = server.address() as { port: number };
  const baseUrl = `http://127.0.0.1:${addr.port}`;

  if (serveMode) {
    console.log(`Express API listening at ${baseUrl}`);
    return;
  }

  try {
    await runSelfTest(baseUrl);
    console.log(`PROOF 5 PASSED: express-api (real npm express on ${baseUrl})`);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
}

main().catch((e) => {
  console.error("PROOF 5 FAILED:", e);
  process.exit(1);
});
