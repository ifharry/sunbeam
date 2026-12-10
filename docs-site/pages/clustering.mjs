import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "clustering",
  title: "Clustering",
  group: "Getting Started",
  description:
    "Connect multiple BEAM nodes with Cluster discovery strategies, call remote servers, broadcast across nodes, and share PubSub topics.",
  body: `
<p>
  BEAM nodes can connect to each other over a network using Distributed Erlang. Once connected, processes
  on one node can call remote servers, broadcast to every node in the cluster, and share
  <code>PubSub</code> topics without an external message broker.
</p>

${h2("Starting two named nodes")}
<p>
  To run a distributed node, pass <code>--sname</code> (short name for local networks) or
  <code>--name</code> (fully qualified host or IP) together with a shared <code>--cookie</code>:
</p>

${codeBlock(
`# Terminal 1
sb run --sname node_a --cookie my_secret src/node.ts

# Terminal 2
sb run --sname node_b --cookie my_secret src/node.ts`,
  "bash"
)}

<p>
  Nodes with different cookies cannot connect to each other. <code>sb</code> starts <code>epmd</code>
  automatically when you pass <code>--sname</code> or <code>--name</code>.
</p>

${h2("Automatic discovery with Application and Cluster")}
<p>
  Pass a <code>cluster</code> topology directly to <code>Application.start</code> (or add
  <code>Cluster.childSpec</code> to a <code>Supervisor</code>). On a single machine during development,
  <code>Cluster.Strategy.LocalEpmd</code> queries the local EPMD daemon and connects to sibling nodes
  matching a prefix:
</p>

${codeBlock(
`import { Application, Cluster, defineServer, Process } from "sunbeam";

const Counter = defineServer({
  init: (start: number) => start,
  calls: {
    inc: (n, by: number) => [n + by, n + by],
    get: (n) => [n, n],
  },
});

Application.start({
  cluster: {
    local: Cluster.Strategy.LocalEpmd({ prefix: "node_", pollingInterval: 1000 }),
  },
  children: [
    Counter.childSpec(0, { name: "counter" }),
  ],
});

Cluster.onNodeUp((peer) => {
  console.log("Connected to:", peer);
  const remote = Counter.remote("counter", peer);
  console.log("Remote counter on", peer, "is now", remote.inc(1));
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
`import { Cluster } from "sunbeam";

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

${h2("Cluster-wide calls and PubSub")}
<p>
  To call a locally registered <code>GenServer</code> on <em>every</em> node in the cluster at once and
  gather all replies, use <code>Cluster.broadcastCall</code>:
</p>

${codeBlock(
`import { Cluster } from "sunbeam";

const { replies, badNodes } = Cluster.broadcastCall("metrics", { type: "snapshot" });
console.log("Replies by node:", replies);
console.log("Unreachable nodes:", badNodes);`,
  "ts"
)}

<p>
  If you start a server with <code>{ global: "billing" }</code>, OTP registers it once across the entire
  cluster so any node can reach it with <code>Cluster.callGlobal("billing", msg)</code> or
  <code>Cluster.castGlobal("billing", msg)</code>.
</p>
<p>
  For cluster-wide event fan-out, use <code>PubSub.subscribe</code> and <code>PubSub.broadcast</code>
  (backed by OTP <code>pg</code>, which syncs membership automatically across all connected nodes):
</p>

${codeBlock(
`import { Cluster, PubSub, defineServer } from "sunbeam";

const OrderWatcher = defineServer({
  init: () => {
    PubSub.subscribe("orders");
    return null;
  },
  info: (event, state) => {
    console.log(\`[\${Cluster.self()}] order event:\`, event);
    return state;
  },
});

OrderWatcher.startLink(undefined);
PubSub.broadcast("orders", { orderId: 1042, paid: true });`,
  "ts"
)}

${admonition(
  "note",
  "Note",
  `<p>You can inspect connected peers with <code>Cluster.nodes()</code>, subscribe to disconnects with <code>Cluster.onNodeDown(cb)</code>, or call any remote Erlang function directly with <code>Cluster.rpc(node, mod, fun, args)</code>.</p>`
)}

<p>
  Now that we can run distributed nodes, let's look at bundling an application and upgrading running code
  without restarting the node.
</p>
`,
};
