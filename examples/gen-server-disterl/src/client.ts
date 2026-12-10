import process from "node:process";
import strictAssert from "node:assert/strict";
import { GenServer, Cluster, Process } from "sunbeam";

function main() {
  const targetNode = process.argv[2] || process.env.SUNBEAM_SERVER_NODE;
  strictAssert.ok(targetNode, "Expected server node name as argv[2] or SUNBEAM_SERVER_NODE");

  const clientNode = Cluster.self();
  strictAssert.strictEqual(Cluster.isDistributed(), true, "Client must run as a distributed BEAM node");

  // 1. Connect to Node A over distributed Erlang (zero otp:interop!)
  strictAssert.strictEqual(Cluster.connect(targetNode), true, `Cluster.connect(${targetNode}) must succeed`);
  const peers = Cluster.nodes();
  strictAssert.ok(
    peers.includes(targetNode),
    `Cluster.nodes() (${JSON.stringify(peers)}) must include ${targetNode}`,
  );

  // 2. Call & cast Node A's TypeScript GenServer with plain JS objects!
  const remote = { name: "counter_srv", node: targetNode };

  strictAssert.strictEqual(GenServer.call(remote, { type: "get" }), 10);
  strictAssert.strictEqual(GenServer.call(remote, { type: "increment", by: 5 }), 15);

  strictAssert.strictEqual(
    GenServer.call(remote, { type: "put", key: "cluster", value: "sunbeam-disterl" }),
    "ok",
  );
  strictAssert.strictEqual(
    GenServer.call(remote, { type: "get_kv", key: "cluster" }),
    "sunbeam-disterl",
  );

  GenServer.cast(remote, { type: "add", by: 27 });
  Process.sleep(20);

  const stats = GenServer.call(remote, { type: "stats" });
  strictAssert.strictEqual(stats.count, 42);
  strictAssert.strictEqual(stats.casts, 1);
  strictAssert.strictEqual(stats.node, targetNode);
  strictAssert.deepStrictEqual(stats.keys, ["cluster"]);

  GenServer.cast(remote, { type: "reset" });
  strictAssert.strictEqual(GenServer.call(remote, { type: "get" }), 0);

  // 3. Remote RPC over disterl via Cluster.rpc
  const rpcNode = Cluster.rpc(targetNode, "erlang", "node", []);
  strictAssert.strictEqual(String(rpcNode), targetNode);

  // 4. Cleanly shut down Node A's GenServer
  strictAssert.strictEqual(GenServer.call(remote, { type: "shutdown" }), "bye");

  console.log(`PROOF 6 PASSED: gen-server-disterl (${clientNode} <-> ${targetNode})`);
}

main();
