import * as erlang from "otp:erlang";
import * as interop from "otp:interop";
import { startCounterServer } from "./counter_server.ts";

// Keepalive timer keeps Node A's event loop alive while serving remote disterl calls
// until a remote client sends the "shutdown" call.
const keepalive = setInterval(() => {}, 1000);

const startRes = startCounterServer("counter_srv", 10, () => {
  clearInterval(keepalive);
});

const [tag, pid] = startRes;
if (String(tag) !== "ok" || !interop.isPid(pid)) {
  console.error("Failed to start counter_srv gen_server:", startRes);
  process.exit(1);
}

const nodeName = String(erlang.node());
console.log(`READY ${nodeName}`);
