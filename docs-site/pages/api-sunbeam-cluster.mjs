import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "api-sunbeam-cluster",
  title: "sunbeam: Cluster and HotReload",
  group: "API Reference",
  description:
    "API reference for Cluster, Cluster.Strategy discovery strategies, pg process groups, and HotReload in sunbeam.",
  body: `
<p>
  Exported from <code>"sunbeam"</code>, <code>"sunbeam/cluster"</code>, and
  <code>"sunbeam/hot_reload"</code>.
</p>

${h2("Cluster.Strategy")}
<p>
  Strategy factories passed inside <code>topologies</code> for <code>Cluster.startLink</code>,
  <code>Cluster.childSpec</code>, or <code>Application.start({ cluster })</code>:
</p>

${table(
  ["Factory", "Options", "Discovery mechanism"],
  [
    ["<code>Cluster.Strategy.LocalEpmd(opts?)</code>", "<code>{ prefix?: string, pollingInterval?: number }</code>", "Queries local EPMD via <code>net_adm:names()</code> and connects to sibling nodes whose name matches <code>prefix</code>."],
    ["<code>Cluster.Strategy.Epmd(opts)</code>", "<code>{ hosts: string[], pollingInterval?: number }</code>", "Connects and maintains links to an explicit list of node names (e.g. <code>\"app@10.0.1.10\"</code>)."],
    ["<code>Cluster.Strategy.Gossip(opts?)</code>", "<code>{ port?, multicastAddr?, secret?, broadcastOnly?, pollingInterval? }</code>", "Broadcasts and listens for UDP gossip heartbeats via <code>gen_udp</code> with optional secret verification."],
    ["<code>Cluster.Strategy.Dns(opts)</code>", "<code>{ query: string, nodeBasename: string, pollingInterval?: number }</code>", "Polls DNS A/AAAA records via <code>inet_res</code> and connects to <code>&lt;nodeBasename&gt;@&lt;ip&gt;</code>."],
  ]
)}

${h2("Cluster lifecycle and membership")}
${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Cluster.startLink(opts)</code>", "<code>ClusterRef</code>", "Starts the clustering topology manager: <code>{ topologies, name?, id? }</code>."],
    ["<code>Cluster.childSpec(opts)</code>", "<code>ChildSpec</code>", "Creates a supervisor child spec for the topology manager."],
    ["<code>Cluster.self()</code>", "<code>string</code>", "Returns this node's name (e.g. <code>\"app@host\"</code> or <code>\"nonode@nohost\"</code>)."],
    ["<code>Cluster.nodes()</code>", "<code>string[]</code>", "Returns all currently connected remote node names."],
    ["<code>Cluster.isDistributed()</code>", "<code>boolean</code>", "<code>true</code> when started with <code>--sname</code> or <code>--name</code>."],
    ["<code>Cluster.connect(nodeName)</code>", "<code>boolean</code>", "Attempts to connect to a peer node via <code>net_adm:ping/1</code>."],
    ["<code>Cluster.disconnect(nodeName)</code>", "<code>boolean</code>", "Disconnects from a peer node."],
    ["<code>Cluster.onNodeUp(cb)</code>", "<code>() =&gt; void</code>", "Calls <code>cb(nodeName)</code> whenever a peer joins; returns an unsubscribe function."],
    ["<code>Cluster.onNodeDown(cb)</code>", "<code>() =&gt; void</code>", "Calls <code>cb(nodeName)</code> whenever a peer leaves; returns an unsubscribe function."],
  ]
)}

${h2("Cluster-wide calls, RPC, and pg")}
${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>Cluster.callGlobal(name, msg, timeoutMs?)</code>", "<code>Reply</code>", "Calls a globally registered GenServer from any node."],
    ["<code>Cluster.castGlobal(name, msg)</code>", "<code>void</code>", "Casts to a globally registered GenServer."],
    ["<code>Cluster.broadcastCall(name, msg, timeoutMs?)</code>", "<code>{ replies: Record&lt;string, Reply&gt;, badNodes: string[] }</code>", "Calls local GenServer <code>name</code> across every node in the cluster (including self)."],
    ["<code>Cluster.pgJoin(group, pidOrRef?)</code>", "<code>void</code>", "Joins an OTP <code>pg</code> distributed process group."],
    ["<code>Cluster.pgLeave(group, pidOrRef?)</code>", "<code>void</code>", "Leaves an OTP <code>pg</code> process group."],
    ["<code>Cluster.pgMembers(group)</code>", "<code>Pid[]</code>", "Lists all member PIDs across the entire cluster."],
    ["<code>Cluster.pgLocalMembers(group)</code>", "<code>Pid[]</code>", "Lists only member PIDs on the local node."],
    ["<code>Cluster.pgBroadcast(group, msg)</code>", "<code>void</code>", "Sends <code>msg</code> to every member of <code>group</code> across all nodes."],
    ["<code>Cluster.rpc(node, mod, fun, args?)</code>", "<code>R</code>", "Invokes an Erlang MFA on a remote node via <code>rpc:call/4</code>."],
  ]
)}

${codeBlock(
`import { Cluster } from "sunbeam";

const stopWatching = Cluster.onNodeUp((peer) => {
  const remoteNode = Cluster.rpc<string>(peer, "erlang", "node", []);
  console.log("Verified peer via RPC:", remoteNode);
});

const { replies, badNodes } = Cluster.broadcastCall("health", { type: "check" }, 3000);
console.log("Cluster health:", replies, "Bad nodes:", badNodes);
stopWatching();`,
  "ts"
)}

${h2("HotReload")}
<p>
  Programmatic API for loading compiled <code>.beam</code> bytecode into a live node and running
  <code>codeChange</code> on active <code>GenServer</code> processes without restarting them.
</p>

${table(
  ["Method", "Returns", "Description"],
  [
    ["<code>HotReload.upgradeModule(modName, beamBytes, opts?)</code>", "<code>HotReloadResult</code>", "Suspends servers for <code>modName</code>, purges/loads <code>beamBytes</code>, refreshes exports, calls <code>codeChange</code>, and resumes."],
    ["<code>HotReload.upgradeFromDir(dirPath, opts?)</code>", "<code>HotReloadResult</code>", "Upgrades every updated <code>.beam</code> file found in <code>dirPath</code>."],
  ]
)}

${h3("Options and return type")}
<ul>
  <li><code>HotReloadUpgradeOptions</code>: <code>{ oldVsn?: unknown, extra?: unknown, file?: string }</code></li>
  <li><code>HotReloadResult</code>: <code>{ upgradedModules: string[], upgradedServers: number }</code></li>
</ul>

${admonition(
  "note",
  "Remote upgrades",
  `<p>From outside a running node, use the CLI command <code>sb reload --node &lt;target&gt; --cookie &lt;cookie&gt; &lt;entry-or-bundle&gt;</code>, which calls <code>sunbeam_std_hot_reload:apply_remote_upgrade/1</code> over Distributed Erlang.</p>`
)}
`,
};
