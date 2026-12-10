import { Cluster } from "sunbeam";
import { startCounterServer } from "./counter_server.ts";

// Keepalive timer keeps Node A's event loop running until a remote node sends "shutdown".
const keepalive = setInterval(() => {}, 1000);

const server = startCounterServer("counter_srv", 10, () => {
  clearInterval(keepalive);
});

if (!server.alive()) {
  console.error("Failed to start counter_srv GenServer");
  process.exit(1);
}

console.log(`READY ${Cluster.self()}`);
