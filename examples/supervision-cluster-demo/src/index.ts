import process from "node:process";
import strictAssert from "node:assert/strict";
import {
  GenServer,
  Supervisor,
  DynamicSupervisor,
  Agent,
  Task,
  ETS,
  Registry,
  Process,
  Cluster,
} from "sunbeam";
import { Counter, AuditLog } from "./servers.ts";

function main() {
  const clusterPrefix = process.argv[2] || "sup_demo_";

  // 1. Supervisor (one_for_one) with BOTH class GenServer & plain-object GenServer
  const sup = Supervisor.startLink({
    strategy: "one_for_one",
    maxRestarts: 5,
    maxSeconds: 10,
    children: [
      GenServer.childSpec(Counter, 10, { name: "counter" }),
      GenServer.childSpec(AuditLog, ["boot"], { name: "audit_log" }),
    ],
  });

  strictAssert.strictEqual(sup.alive(), true);
  strictAssert.strictEqual(sup.countChildren().active, 2);

  strictAssert.strictEqual(GenServer.call("counter", { type: "inc", by: 5 }), 15);
  strictAssert.strictEqual(GenServer.call("audit_log", { type: "record", entry: "inc:5" }), 2);

  // Crash the supervised `counter` child intentionally and verify OTP Supervisor restarts it!
  const beforeCounter = GenServer.whereis("counter");
  const beforeAudit = GenServer.whereis("audit_log");
  strictAssert.ok(beforeCounter && beforeAudit, "named supervised children must resolve");
  const crashedPid = beforeCounter.pid;
  const auditPid = beforeAudit.pid;

  Process.exit(crashedPid, "boom");

  // Wait for Supervisor to restart `counter` with a brand-new PID
  let restartedRef = null;
  for (let i = 0; i < 50; i++) {
    Process.sleep(15);
    const cur = GenServer.whereis("counter");
    if (cur && cur.alive() && cur.pid !== crashedPid) {
      restartedRef = cur;
      break;
    }
  }
  strictAssert.ok(restartedRef, "Supervisor must restart crashed counter with a new PID");
  strictAssert.notStrictEqual(restartedRef.pid, crashedPid);

  // Restarted counter resets to init(10); sibling audit_log was NOT restarted (one_for_one!)
  strictAssert.strictEqual(GenServer.call("counter", { type: "get" }), 10);
  strictAssert.strictEqual(GenServer.call("counter", { type: "inc", by: 3 }), 13);
  strictAssert.strictEqual(GenServer.whereis("audit_log")?.pid, auditPid);
  strictAssert.deepStrictEqual(GenServer.call("audit_log", { type: "list" }), ["boot", "inc:5"]);

  sup.stop();

  // 2. DynamicSupervisor
  const dynSup = DynamicSupervisor.startLink();
  const w1 = dynSup.startChild(GenServer.childSpec(Counter, 50, { id: "dyn1" }));
  const w2 = dynSup.startChild(GenServer.childSpec(Counter, 70, { id: "dyn2" }));
  strictAssert.strictEqual(dynSup.countChildren().active, 2);
  strictAssert.strictEqual(GenServer.call(w1, { type: "inc", by: 1 }), 51);
  strictAssert.strictEqual(GenServer.call(w2, { type: "inc", by: 2 }), 72);
  dynSup.terminateChild(w1);
  strictAssert.strictEqual(dynSup.countChildren().active, 1);
  dynSup.stop();

  // 3. Agent
  const agent = Agent.startLink(() => ({ hits: 0, tags: [] as string[] }));
  agent.update((s) => ({ hits: s.hits + 1, tags: [...s.tags, "first"] }));
  const prevHits = agent.getAndUpdate((s) => [s.hits, { hits: s.hits + 9, tags: [...s.tags, "second"] }]);
  strictAssert.strictEqual(prevHits, 1);
  const finalAgent = agent.get((s) => s);
  strictAssert.strictEqual(finalAgent.hits, 10);
  strictAssert.deepStrictEqual(finalAgent.tags, ["first", "second"]);
  agent.stop();

  // 4. Task.async / Task.awaitMany / Task.asyncStream
  const t1 = Task.async(() => 6 * 7);
  const t2 = Task.async(() => 100 + 23);
  strictAssert.deepStrictEqual(Task.awaitMany([t1, t2]), [42, 123]);

  const squared = Task.asyncStream([1, 2, 3, 4, 5, 6, 7, 8], (n) => n * n, {
    maxConcurrency: 4,
  });
  strictAssert.deepStrictEqual(squared, [1, 4, 9, 16, 25, 36, 49, 64]);

  // 5. ETS
  const tbl = ETS.new<string, number>({ type: "set", access: "public" });
  tbl.set("alpha", 10);
  tbl.set("beta", 20);
  strictAssert.strictEqual(tbl.has("alpha"), true);
  strictAssert.strictEqual(tbl.get("alpha"), 10);
  strictAssert.strictEqual(tbl.size, 2);
  strictAssert.strictEqual(tbl.updateCounter("hits", 5, 0), 5);
  strictAssert.strictEqual(tbl.updateCounter("hits", 7, 0), 12);
  strictAssert.strictEqual(tbl.delete("beta"), true);
  strictAssert.strictEqual(tbl.has("beta"), false);
  tbl.drop();

  // 6. Registry (duplicate keys + dispatch)
  const reg = Registry.startLink<string, { role: string }>({
    name: "demo_registry",
    keys: "duplicate",
  });
  reg.register("room:lobby", { role: "host" });
  const entries = reg.lookup("room:lobby");
  strictAssert.strictEqual(entries.length, 1);
  strictAssert.strictEqual(entries[0].value.role, "host");
  let dispatchedCount = 0;
  reg.dispatch("room:lobby", (list) => {
    dispatchedCount = list.length;
  });
  strictAssert.strictEqual(dispatchedCount, 1);
  reg.unregister("room:lobby");
  strictAssert.strictEqual(reg.lookup("room:lobby").length, 0);
  reg.stop();

  // 7. libcluster-style Cluster (LocalEpmd auto-discovery + cross-node GenServer + pg)
  if (Cluster.isDistributed()) {
    const cluster = Cluster.startLink({
      topologies: {
        local: Cluster.Strategy.LocalEpmd({ prefix: clusterPrefix, pollingInterval: 100 }),
      },
    });

    // Wait for LocalEpmd to auto-discover & mesh with peer node (zero manual Cluster.connect!)
    let peerNode: string | undefined;
    for (let i = 0; i < 60; i++) {
      const peers = Cluster.nodes();
      peerNode = peers.find((n) => n.startsWith(clusterPrefix));
      if (peerNode) break;
      Process.sleep(50);
    }
    strictAssert.ok(peerNode, `LocalEpmd must auto-discover peer with prefix '${clusterPrefix}'`);

    // Cross-node GenServer.call against the peer's supervised GenServer
    const remoteCount = GenServer.call(
      { name: "peer_counter", node: peerNode },
      { type: "inc", by: 23 },
    );
    strictAssert.strictEqual(remoteCount, 123);

    // Distributed pg process groups across both nodes!
    Cluster.pgJoin("demo_workers");
    let memberCount = 0;
    for (let i = 0; i < 40; i++) {
      memberCount = Cluster.pgMembers("demo_workers").length;
      if (memberCount >= 2) break;
      Process.sleep(50);
    }
    strictAssert.ok(memberCount >= 2, `Expected >=2 pg members across cluster, got ${memberCount}`);
    Cluster.pgLeave("demo_workers");

    // Cleanly stop peer node
    strictAssert.strictEqual(
      GenServer.call({ name: "peer_counter", node: peerNode }, { type: "shutdown" }),
      "bye",
    );
    cluster.stop();
  }

  console.log("PROOF 7 PASSED: supervision-cluster-demo");
}

main();
