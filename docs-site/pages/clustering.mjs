import { codeBlock, callout, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "clustering",
  title: "Distributed Erlang & Cluster",
  group: "Distributed & Production",
  description:
    "Automatically discover and mesh BEAM nodes with libcluster-style Cluster strategies (LocalEpmd, Epmd, Gossip, Dns), cross-node GenServer calls, global servers, and OTP pg process groups.",
  lead:
    "Distribution is built into the BEAM VM itself. <code>tsbeam</code> provides a first-class <code>libcluster</code>-inspired <code>Cluster</code> module that automatically discovers peer nodes, monitors topology changes, and lets you call <code>GenServer</code>s or broadcast across process groups seamlessly across machines.",
  body: `
${h2("Starting Distributed BEAM Nodes")}
<p>
  To participate in a BEAM cluster, start each instance with a node name (<code>--sname</code> for short
  local names or <code>--name</code> for FQDN/IP long names) and a shared secret <code>--cookie</code>:
</p>

${codeBlock(
`# Ensure the Erlang Port Mapper Daemon is running (usually started automatically)
epmd -daemon

# Terminal 1 — Node A
tsbeam run --sname app_a --cookie my_cluster_secret src/node.ts

# Terminal 2 — Node B
tsbeam run --sname app_b --cookie my_cluster_secret src/node.ts`,
  "bash"
)}

${h2("libcluster-Style Automatic Clustering")}
<p>
  Instead of manually pinging every peer, add <code>Cluster.childSpec</code> to your application's
  <code>Supervisor</code> with one or more discovery strategies:
</p>

${codeBlock(
`import { Cluster, GenServer, Supervisor } from "tsbeam";

Supervisor.startLink({
  strategy: "one_for_one",
  children: [
    Cluster.childSpec({
      topologies: {
        // Zero-config local dev: auto-discovers all sibling nodes whose name starts with "app_"
        local: Cluster.Strategy.LocalEpmd({ prefix: "app_", pollingInterval: 1000 }),
      },
    }),
    GenServer.childSpec(Counter, 0, { name: "counter" }),
  ],
});

// React whenever nodes join or leave the cluster
const unsubUp = Cluster.onNodeUp((node) => {
  console.log(\`[+] Node joined: \${node} (peers: \${Cluster.nodes().join(", ")})\`);
});

const unsubDown = Cluster.onNodeDown((node) => {
  console.log(\`[-] Node left: \${node}\`);
});

console.log("Self node:", Cluster.self(), "Distributed?", Cluster.isDistributed());`,
  "ts",
  "src/cluster_node.ts"
)}

${h2("Built-in Discovery Strategies")}
<p>
  <code>Cluster.Strategy</code> ships with four production-ready strategies built on OTP <code>net_adm</code>,
  <code>gen_udp</code>, and <code>inet_res</code>:
</p>

${table(
  ["Strategy", "Options", "Best Environment"],
  [
    ["<code>Cluster.Strategy.LocalEpmd</code>", "<code>{ prefix?, pollingInterval? }</code>", "Zero-config local development — queries local EPMD via <code>net_adm:names()</code> and connects to all matching sibling nodes."],
    ["<code>Cluster.Strategy.Epmd</code>", "<code>{ hosts: string[], pollingInterval? }</code>", "Static node lists (bare metal, VMs, Docker Compose)."],
    ["<code>Cluster.Strategy.Gossip</code>", "<code>{ port?, multicastAddr?, secret?, broadcastOnly?, pollingInterval? }</code>", "LAN / VPC auto-discovery via UDP gossip heartbeats with optional shared-secret authentication."],
    ["<code>Cluster.Strategy.Dns</code>", "<code>{ query, nodeBasename, pollingInterval? }</code>", "Kubernetes headless services, Fly.io (<code>&lt;app&gt;.internal</code>), Nomad, and ECS DNS service discovery."],
  ]
)}

${h3("Production Kubernetes / Fly.io & UDP Gossip Examples")}
${codeBlock(
`import { Cluster } from "tsbeam";

// Kubernetes headless service or Fly.io private DNS
const k8sTopology = Cluster.Strategy.Dns({
  query: "my-app-headless.default.svc.cluster.local",
  nodeBasename: "my_app",
  pollingInterval: 5000,
});

// UDP Gossip with shared secret
const gossipTopology = Cluster.Strategy.Gossip({
  port: 45892,
  multicastAddr: "230.1.1.251",
  secret: process.env.CLUSTER_SECRET ?? "dev-gossip-secret",
  pollingInterval: 2000,
});

// Static EPMD hosts
const staticTopology = Cluster.Strategy.Epmd({
  hosts: ["app@10.0.1.10", "app@10.0.1.11", "app@10.0.1.12"],
});`,
  "ts",
  "src/strategies.ts"
)}

${h2("Cross-Node GenServer Calls & Global Services")}
<p>
  Once nodes are connected, calling a <code>GenServer</code> on a remote machine is identical to calling a
  local one — pass <code>{ name, node }</code> or register a cluster-wide singleton with
  <code>{ global: "..." }</code>:
</p>

${codeBlock(
`import { Cluster, GenServer } from "tsbeam";

// Call a named GenServer running on a specific remote node
for (const peer of Cluster.nodes()) {
  const remoteCount = GenServer.call(
    { name: "counter", node: peer },
    { type: "inc", by: 1 },
    5000
  );
  console.log(\`Counter on \${peer}:\`, remoteCount);
}

// Or call a globally registered cluster singleton from ANY node
GenServer.startLink(Counter, 0, { global: "global_counter" });
const total = Cluster.callGlobal<number>("global_counter", { type: "get" });
Cluster.castGlobal("global_counter", { type: "add", by: 5 });`,
  "ts",
  "src/remote_calls.ts"
)}

${h2("Distributed Process Groups (pg)")}
<p>
  Need cluster-wide PubSub, worker pools, or presence tracking without Redis or Kafka?
  <code>Cluster</code> exposes Erlang/OTP 29's built-in <code>pg</code> (process groups), which automatically
  synchronizes membership across every connected node and removes crashed processes immediately:
</p>

${codeBlock(
`import { Cluster, GenServer } from "tsbeam";

class EventListener implements GenServer<string[]> {
  init() {
    // Join the cluster-wide "order_events" process group
    Cluster.pgJoin("order_events");
    return { ok: [] };
  }

  handleInfo(msg: { event: string; orderId: number }, events: string[]) {
    console.log(\`[\${Cluster.self()}] Order event:\`, msg);
    return { noreply: [...events, \`\${msg.event}:\${msg.orderId}\`] };
  }
}

const listener = GenServer.startLink(EventListener);

// Inspect cluster-wide vs local members
console.log("Cluster members:", Cluster.pgMembers("order_events").length);
console.log("Local members:", Cluster.pgLocalMembers("order_events").length);

// Broadcast an event to EVERY member across EVERY node in the cluster!
Cluster.pgBroadcast("order_events", { event: "order.paid", orderId: 9001 });

// Leave cleanly when done
Cluster.pgLeave("order_events", listener);`,
  "ts",
  "src/pg_pubsub.ts"
)}

${callout(
  "note",
  "Direct Erlang RPC",
  `<p>You can also execute any Erlang or compiled module function on a remote node with <code>Cluster.rpc(peerNode, "erlang", "node", [])</code>, or manually connect/disconnect peers with <code>Cluster.connect(node)</code> and <code>Cluster.disconnect(node)</code>.</p>`
)}
`,
};
