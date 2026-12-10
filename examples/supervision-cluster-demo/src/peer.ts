import process from "node:process";
import { GenServer, Supervisor, Cluster } from "sunbeam";

const prefix = process.argv[2] || "sup_demo_";
let supRef: ReturnType<typeof Supervisor.startLink> | null = null;
const keepalive = setInterval(() => {}, 1000);

const PeerWorker: GenServer<number> = {
  init(start: number) {
    return { ok: typeof start === "number" ? start : 100 };
  },
  handleCall(msg: any, _from: unknown, state: number) {
    if (msg.type === "inc") {
      const next = state + Number(msg.by ?? 1);
      return { reply: next, state: next };
    }
    if (msg.type === "get") {
      return { reply: state, state };
    }
    if (msg.type === "shutdown") {
      clearInterval(keepalive);
      setTimeout(() => {
        if (supRef && supRef.alive()) {
          supRef.stop();
        }
      }, 20);
      return { stop: "normal", reply: "bye", state };
    }
    return { reply: { error: "unknown" }, state };
  },
};

const sup = Supervisor.startLink({
  strategy: "one_for_one",
  children: [
    Cluster.childSpec({
      topologies: {
        local: Cluster.Strategy.LocalEpmd({ prefix, pollingInterval: 100 }),
      },
    }),
    GenServer.childSpec(PeerWorker, 100, {
      name: "peer_counter",
      restart: "transient",
    }),
  ],
});
supRef = sup;

const peerRef = GenServer.whereis("peer_counter");
if (!sup.alive() || !peerRef) {
  console.error("Failed to start supervised peer_counter");
  process.exit(1);
}

Cluster.pgJoin("demo_workers", peerRef);
console.log(`PEER_READY ${Cluster.self()}`);
