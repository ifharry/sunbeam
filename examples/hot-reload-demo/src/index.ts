import { GenServer, Cluster, Process } from "sunbeam";
import { StatefulCounter } from "./counter_server.ts";

const server = GenServer.startLink(StatefulCounter, 0, { name: "live_counter" });

// Poll server liveness so the bundled node exits cleanly once "shutdown" stops `live_counter`.
const keepalive = setInterval(() => {
  if (!Process.alive(server.pid)) {
    clearInterval(keepalive);
  }
}, 50);

console.log(`HOT_READY ${Cluster.self()}`);
