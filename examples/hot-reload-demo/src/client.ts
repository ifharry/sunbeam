import process from "node:process";
import strictAssert from "node:assert/strict";
import { GenServer, Cluster } from "sunbeam";

function main() {
  const phase = process.argv[2];
  const targetNode = process.argv[3];
  const expectedPid = process.argv[4];

  strictAssert.ok(phase === "v1" || phase === "v2", "Usage: client.ts <v1|v2> <node> [expectedPid]");
  strictAssert.ok(targetNode, "Expected target node name");
  strictAssert.strictEqual(Cluster.connect(targetNode), true, `Cluster.connect(${targetNode}) failed`);

  const remote = { name: "live_counter", node: targetNode };

  if (phase === "v1") {
    const info = GenServer.call(remote, { type: "info" });
    strictAssert.strictEqual(info.version, "v1");
    strictAssert.strictEqual(info.count, 0);
    strictAssert.strictEqual(info.migrations, 0);

    const incRes = GenServer.call(remote, { type: "inc", by: 42 });
    strictAssert.strictEqual(incRes.count, 42);
    strictAssert.strictEqual(incRes.version, "v1");

    console.log(`V1_PID ${info.pid}`);
    return;
  }

  // Phase v2: verify ZERO-DOWNTIME upgrade preserved the exact PID & live state (count=42),
  // ran codeChange (migrations=1), and executes v2's 10x increment multiplier!
  strictAssert.ok(expectedPid, "Expected v1 PID as argv[4]");
  const afterInfo = GenServer.call(remote, { type: "info" });
  strictAssert.strictEqual(afterInfo.pid, expectedPid, "Live GenServer PID must be UNCHANGED across hot reload!");
  strictAssert.strictEqual(afterInfo.version, "v2", "Version must now be v2 after hot reload");
  strictAssert.strictEqual(afterInfo.count, 42, "Live state (count=42) must be preserved across hot reload");
  strictAssert.strictEqual(afterInfo.migrations, 1, "codeChange must have run once");

  const v2Inc = GenServer.call(remote, { type: "inc", by: 3 });
  strictAssert.strictEqual(v2Inc.version, "v2");
  strictAssert.strictEqual(v2Inc.count, 72, "v2 inc(3) must add 3*10 -> 42 + 30 = 72");

  // Shut down bundled node cleanly
  strictAssert.strictEqual(GenServer.call(remote, { type: "shutdown" }), "bye");
  console.log(`PROOF 8 PASSED: hot-reload-demo (zero-downtime v1 -> v2, PID=${afterInfo.pid}, state=42 -> 72)`);
}

main();
