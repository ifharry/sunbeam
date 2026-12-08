import process from "node:process";
import strictAssert from "node:assert/strict";
import * as erlang from "otp:erlang";
import * as netAdm from "otp:net_adm";
import * as genServer from "otp:gen_server";
import * as rpc from "otp:rpc";
import * as interop from "otp:interop";
import * as otpTimer from "otp:timer";

function main() {
  const targetArg = process.argv[2] || process.env.TSBEAM_SERVER_NODE;
  strictAssert.ok(targetArg, "Expected server node name as argv[2] or TSBEAM_SERVER_NODE");

  const clientNode = String(erlang.node());
  strictAssert.notStrictEqual(clientNode, "nonode@nohost", "Client must be running as a distributed BEAM node");

  const serverNodeAtom = interop.atom(targetArg);

  // 1. Connect to Node A over distributed Erlang (disterl)
  const pong = netAdm.ping(serverNodeAtom);
  strictAssert.strictEqual(String(pong), "pong", `net_adm:ping(${targetArg}) must return pong`);

  const connectedNodes = erlang.nodes().map((n: any) => String(n));
  strictAssert.ok(
    connectedNodes.includes(targetArg),
    `erlang.nodes() (${JSON.stringify(connectedNodes)}) must include ${targetArg}`
  );

  // 2. Remote OTP gen_server target: {counter_srv, ServerNode}
  const remoteSrv = interop.tuple(interop.atom("counter_srv"), serverNodeAtom);

  // Initial count = 10
  strictAssert.strictEqual(genServer.call(remoteSrv, interop.tuple(interop.atom("get"))), 10);

  // Synchronous cross-node gen_server:call -> increment by 5 -> 15
  strictAssert.strictEqual(genServer.call(remoteSrv, interop.tuple(interop.atom("increment"), 5)), 15);

  // Store KV metadata on remote TypeScript gen_server
  const putRes = genServer.call(
    remoteSrv,
    interop.tuple(interop.atom("put"), "cluster", "tsbeam-disterl")
  );
  strictAssert.strictEqual(String(putRes), "ok");
  strictAssert.strictEqual(
    genServer.call(remoteSrv, interop.tuple(interop.atom("get_kv"), "cluster")),
    "tsbeam-disterl"
  );

  // Asynchronous cross-node gen_server:cast -> add 27 -> 42
  const castRes = genServer.cast(remoteSrv, interop.tuple(interop.atom("add"), 27));
  strictAssert.strictEqual(String(castRes), "ok");
  otpTimer.sleep(20);

  // Verify stats returned across disterl (clean marshaled JS object, no ETS refs!)
  const stats = genServer.call(remoteSrv, interop.tuple(interop.atom("stats")));
  strictAssert.strictEqual(stats.count, 42);
  strictAssert.strictEqual(stats.casts, 1);
  strictAssert.strictEqual(stats.node, targetArg);
  strictAssert.deepStrictEqual(stats.keys, ["cluster"]);

  // Cast reset -> 0
  genServer.cast(remoteSrv, interop.tuple(interop.atom("reset")));
  strictAssert.strictEqual(genServer.call(remoteSrv, interop.tuple(interop.atom("get"))), 0);

  // 3. Remote RPC call over disterl (otp:rpc)
  const rpcNode = rpc.call(serverNodeAtom, interop.atom("erlang"), interop.atom("node"), []);
  strictAssert.strictEqual(String(rpcNode), targetArg);

  // 4. Cleanly shut down Node A's TypeScript gen_server
  const bye = genServer.call(remoteSrv, interop.tuple(interop.atom("shutdown")));
  strictAssert.strictEqual(String(bye), "bye");

  console.log(`PROOF 6 PASSED: gen-server-disterl (${clientNode} <-> ${targetArg})`);
}

main();
