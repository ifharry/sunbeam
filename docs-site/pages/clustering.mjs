import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "clustering",
  title: "Clustering",
  group: "Getting Started",
  description:
    "Connect multiple BEAM nodes with Cluster discovery strategies, call remote GenServers, and broadcast with distributed process groups.",
  body: `
<p>
  BEAM nodes can connect to each other over a network using Distributed Erlang. Once connected, processes
  on one node can send messages to processes on another node, call remote <code>GenServer</code>s, and
  join cluster-wide process groups.
</p>

${h2("Starting two named nodes")}
<p>
  To run a distributed node, pass <code>--sname</code> (short name for local networks) or
  <code>--name</code> (fully qualified host or IP) together with a shared <code>--cookie</code>:
</p>

${codeBlock(
`# Terminal 1
tsbeam run --sname node_a --cookie my_secret src/node.ts

# Terminal 2
tsbeam run --sname node_b --cookie my_secret src/node.ts`,
  "bash"
)}

<p>
  Nodes with different cookies cannot connect to each other. <code>tsbeam</code> starts <code>epmd</code>
  automatically when you pass <code>--sname</code> or <code>--name</code>.
</p>

${h2("Automatic discovery with Cluster")}
<p>
  Rather than connecting nodes manually, add <code>Cluster.childSpec</code> to your supervisor with a
  discovery strategy. On a single machine during development, <code>Cluster.Strategy.LocalEpmd</code>
  queries the local EPMD daemon and connects to sibling nodes matching a prefix:
</p>

${codeBlock(
`import { Cluster, GenServer, Supervisor, Process } from "tsbeam";

class Counter implements GenServer<number, { type: "inc" }> {
  init() {
    return { ok: 0 };
  }

  handleCall(_msg: { type: "inc" }, _from: unknown, n: number) {
    return { reply: n + 1, state: n + 1 };
  }
}

Supervisor.startLink({
  strategy: "one_for_one",
  children: [
    Cluster.childSpec({
      topologies: {
        local: Cluster.Strategy.LocalEpmd({ prefix: "node_", pollingInterval: 1000 }),
      },
    }),
    GenServer.childSpec(Counter, undefined, { name: "counter" }),
  ],
});

Cluster.onNodeUp((peer) => {
  console.log("Connected to:", peer);
  const reply = GenServer.call({ name: "counter", node: peer }, { type: "inc" });
  console.log("Remote counter on", peer, "is now", reply);
});

console.log("Running as:", Cluster.self());
Process.sleep(60_000);`,
  "ts"
)}

<p>When both terminals are running, each node prints:</p>

${codeBlock(
`Running as: node_b@myhost
Connected to: node_a@myhost
Remote counter on node_a@myhost is now 1`,
  "text"
)}

${h2("Discovery strategies")}
<p>
  <code>Cluster.Strategy</code> provides four strategies depending on where your nodes run:
</p>

${table(
  ["Strategy", "Options", "When to use"],
  [
    ["<code>Cluster.Strategy.LocalEpmd</code>", "<code>{ prefix?, pollingInterval? }</code>", "Local development on one machine."],
    ["<code>Cluster.Strategy.Epmd</code>", "<code>{ hosts: string[], pollingInterval? }</code>", "Known static list of node addresses."],
    ["<code>Cluster.Strategy.Gossip</code>", "<code>{ port?, multicastAddr?, secret?, broadcastOnly?, pollingInterval? }</code>", "LAN or VPC discovery using UDP gossip."],
    ["<code>Cluster.Strategy.Dns</code>", "<code>{ query, nodeBasename, pollingInterval? }</code>", "Kubernetes headless services, Fly.io, or DNS-based service discovery."],
  ]
)}

${h3("DNS and Gossip examples")}
${codeBlock(
`import { Cluster } from "tsbeam";

// Kubernetes headless service or Fly.io internal DNS
const dns = Cluster.Strategy.Dns({
  query: "my-app.internal",
  nodeBasename: "app",
  pollingInterval: 5000,
});

// UDP gossip with a shared secret
const gossip = Cluster.Strategy.Gossip({
  port: 45892,
  secret: process.env.GOSSIP_SECRET ?? "dev-secret",
});`,
  "ts"
)}

${h2("Global servers and distributed process groups")}
<p>
  If you start a server with <code>{ global: "billing" }</code>, OTP registers it across the entire
  cluster. Any node can then call it without knowing which machine hosts it:
</p>

${codeBlock(
`import { Cluster } from "tsbeam";

const res = Cluster.callGlobal("billing", { type: "status" });
Cluster.castGlobal("billing", { type: "refresh" });`,
  "ts"
)}

<p>
  For cluster-wide pubsub or worker pools, use OTP's built-in process groups (<code>pg</code>).
  Membership syncs across all connected nodes and cleans up automatically when a process or node exits:
</p>

${codeBlock(
`import { Cluster, GenServer } from "tsbeam";

class Listener implements GenServer<null> {
  init() {
    Cluster.pgJoin("orders");
    return { ok: null };
  }

  handleInfo(event: unknown, state: null) {
    console.log(\`[\${Cluster.self()}] received:\`, event);
    return { noreply: state };
  }
}

GenServer.startLink(Listener);

// Broadcast to every member in "orders" across all connected nodes
Cluster.pgBroadcast("orders", { orderId: 1042, paid: true });`,
  "ts"
)}

${admonition(
  "note",
  "Note",
  `<p>You can inspect connected peers with <code>Cluster.nodes()</code>, subscribe to disconnects with <code>Cluster.onNodeDown(cb)</code>, or invoke a remote module function directly with <code>Cluster.rpc(node, mod, fun, args)</code>.</p>`
)}

<p>
  Now that we can run distributed nodes, let's look at bundling an application and upgrading running code
  without restarting the node.
</p>
`,
};
