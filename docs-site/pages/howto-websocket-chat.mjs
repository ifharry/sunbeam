import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-websocket-chat",
  title: "Multi-Node WebSocket Chat",
  group: "How-To Guides",
  description:
    "Build a clustered WebSocket chat server with ws, http.createServer upgrade handling, PubSub topic fan-out, ETS/Cache room state, and LocalEpmd clustering.",
  body: `
<p>
  In a traditional Node.js stack, broadcasting WebSocket messages across multiple server instances
  requires an external pub/sub broker such as Redis. On the BEAM, OTP's distributed process groups
  (<code>pg</code>) already replicate topic subscriptions across every connected node.
</p>
<p>
  This guide combines the npm <code>ws</code> package with <code>node:http</code>,
  <code>PubSub</code>, <code>Cache</code>, <code>ETS</code>, and
  <code>Cluster.Strategy.LocalEpmd</code> to run a multi-node chat server on your laptop with zero
  external infrastructure.
</p>

${h2("1. Set up the project and install ws")}
${codeBlock(
`sb init beam-chat
cd beam-chat
sb add ws
sb add -D @types/ws`,
  "bash"
)}

${h2("2. Track room history and local presence")}
<p>
  Create <code>src/rooms.ts</code> to hold two pieces of fast in-memory state:
</p>
<ul>
  <li>An <code>ETS</code> table for atomic per-room connection counters on the local node.</li>
  <li>A supervised <code>Cache</code> (configured in <code>Application.start</code>) for recent room message history with a TTL so idle rooms expire automatically.</li>
</ul>

${codeBlock(
`import { Cache, ETS } from "sunbeam";

export interface ChatEvent {
  type: "message" | "join" | "leave";
  room: string;
  user: string;
  text?: string;
  node: string;
  ts: number;
}

export const HISTORY_CACHE = "chat_history";
const MAX_HISTORY = 50;

// Public ETS table for atomic local presence counts
const presenceTable = ETS.create<string, number>({
  name: "room_presence",
  type: "set",
  access: "public",
  readConcurrency: true,
  writeConcurrency: true,
});

export function incrementPresence(room: string): number {
  return presenceTable.updateCounter(room, 1, 0);
}

export function decrementPresence(room: string): number {
  const next = presenceTable.updateCounter(room, -1, 0);
  if (next < 0) {
    presenceTable.set(room, 0);
    return 0;
  }
  return next;
}

export function localPresence(room: string): number {
  return presenceTable.get(room) ?? 0;
}

export function appendHistory(room: string, event: ChatEvent): void {
  const current = Cache.get<string, ChatEvent[]>(HISTORY_CACHE, room) ?? [];
  const next = [...current.slice(-(MAX_HISTORY - 1)), event];
  Cache.set(HISTORY_CACHE, room, next, 15 * 60_000);
}

export function getHistory(room: string): ChatEvent[] {
  return Cache.get<string, ChatEvent[]>(HISTORY_CACHE, room) ?? [];
}`,
  "ts"
)}

${h2("3. Create a per-connection PubSub relay actor")}
<p>
  <code>PubSub.subscribe(topic)</code> delivers published messages directly to a BEAM process
  mailbox (for both local and remote nodes). The cleanest way to bridge a WebSocket connection to
  <code>PubSub</code> is a lightweight <code>defineServer</code> relay process started when the
  socket opens and stopped when it closes:
</p>

${codeBlock(
`import { WebSocket } from "ws";
import { defineServer, PubSub } from "sunbeam";
import type { ChatEvent } from "./rooms.ts";

interface RelayInit {
  room: string;
  ws: WebSocket;
}

interface RelayState {
  topic: string;
  ws: WebSocket;
}

export const SocketRelay = defineServer({
  init: ({ room, ws }: RelayInit): RelayState => {
    const topic = \`room:\${room}\`;
    PubSub.subscribe(topic);
    return { topic, ws };
  },

  // Triggered whenever any node broadcasts to \`room:<room>\`
  info: (event: ChatEvent, state: RelayState) => {
    if (state.ws.readyState === WebSocket.OPEN) {
      state.ws.send(JSON.stringify(event));
    }
    return state;
  },

  terminate: (_reason, state) => {
    PubSub.unsubscribe(state.topic);
  },
});`,
  "ts"
)}

<p>
  Because OTP <code>pg</code> monitors every subscribed process, even if a connection process exits
  abnormally without running <code>terminate</code>, OTP removes its PID from the topic group
  automatically.
</p>

${h2("4. Attach WebSocketServer to http.createServer and cluster nodes")}
<p>
  Now write <code>src/index.ts</code>. Start the <code>Cache</code> and local EPMD discovery under
  <code>Application.start</code>, handle HTTP <code>upgrade</code> events explicitly so you can
  validate the room path and username, and use <code>PubSub.broadcastFrom</code> so senders do not
  receive duplicate echoes of their own messages:
</p>

${codeBlock(
`import http from "node:http";
import { WebSocketServer, type WebSocket } from "ws";
import { Application, Cache, Cluster, PubSub } from "sunbeam";
import {
  HISTORY_CACHE,
  appendHistory,
  decrementPresence,
  getHistory,
  incrementPresence,
  localPresence,
  type ChatEvent,
} from "./rooms.ts";
import { SocketRelay } from "./relay.ts";

// Start cluster discovery and history cache under supervision
Application.start({
  name: "beam_chat",
  strategy: "one_for_one",
  cluster: {
    local: Cluster.Strategy.LocalEpmd({ prefix: "chat_", pollingInterval: 1000 }),
  },
  children: [
    Cache.childSpec({ name: HISTORY_CACHE, ttlMs: 15 * 60_000, sweepIntervalMs: 30_000 }),
  ],
});

Cluster.onNodeUp((peer) => console.log(\`[cluster] joined \${peer}\`));
Cluster.onNodeDown((peer) => console.log(\`[cluster] lost \${peer}\`));

const wss = new WebSocketServer({ noServer: true });

const server = http.createServer((req, res) => {
  const url = new URL(req.url ?? "/", "http://127.0.0.1");

  if (url.pathname === "/status") {
    const room = url.searchParams.get("room") ?? "lobby";
    res.writeHead(200, { "content-type": "application/json" });
    res.end(
      JSON.stringify({
        node: Cluster.self(),
        peers: Cluster.nodes(),
        room,
        localConnections: localPresence(room),
        clusterSubscribers: PubSub.subscribers(\`room:\${room}\`).length,
      }),
    );
    return;
  }

  res.writeHead(200, { "content-type": "text/plain" });
  res.end("Connect via ws://<host>:<port>/rooms/<room>?user=<name>\\n");
});

server.on("upgrade", (req, socket, head) => {
  const url = new URL(req.url ?? "/", "http://127.0.0.1");
  const match = url.pathname.match(/^\\/rooms\\/([a-zA-Z0-9_-]+)$/);
  if (!match) {
    socket.write("HTTP/1.1 404 Not Found\\r\\n\\r\\n");
    socket.destroy();
    return;
  }

  const room = match[1];
  const user = url.searchParams.get("user")?.trim() || "anon";

  wss.handleUpgrade(req, socket, head, (ws) => {
    wss.emit("connection", ws, req, { room, user });
  });
});

wss.on("connection", (ws: WebSocket, _req: http.IncomingMessage, meta: { room: string; user: string }) => {
  const { room, user } = meta;
  const topic = \`room:\${room}\`;
  const relay = SocketRelay.start({ room, ws });

  incrementPresence(room);

  // Send local recent history to the newly joined client
  const recent = getHistory(room);
  if (recent.length > 0) {
    ws.send(JSON.stringify({ type: "history", room, events: recent }));
  }

  const joinEvent: ChatEvent = {
    type: "join",
    room,
    user,
    node: Cluster.self(),
    ts: Date.now(),
  };
  PubSub.broadcast(topic, joinEvent);

  ws.on("message", (raw) => {
    const text = String(raw).trim();
    if (!text) return;

    const event: ChatEvent = {
      type: "message",
      room,
      user,
      text,
      node: Cluster.self(),
      ts: Date.now(),
    };
    appendHistory(room, event);
    // Deliver to every subscriber in the cluster except this sender's relay
    PubSub.broadcastFrom(relay, topic, event);
  });

  ws.on("close", () => {
    decrementPresence(room);
    relay.stop();
    PubSub.broadcast(topic, {
      type: "leave",
      room,
      user,
      node: Cluster.self(),
      ts: Date.now(),
    } satisfies ChatEvent);
  });
});

const port = Number(process.env.PORT ?? 4001);
server.listen(port, "127.0.0.1", () => {
  console.log(\`[\${Cluster.self()}] chat node listening on ws://127.0.0.1:\${port}\`);
});`,
  "ts"
)}

${h2("5. Run two clustered nodes locally")}
<p>
  Open two terminals and launch two nodes with matching <code>chat_</code> prefixes and the same
  <code>--cookie</code>, bound to different HTTP ports:
</p>

${codeBlock(
`# Terminal 1
PORT=4001 sb run --sname chat_1 --cookie chat_secret src/index.ts

# Terminal 2
PORT=4002 sb run --sname chat_2 --cookie chat_secret src/index.ts`,
  "bash"
)}

<p>
  Within one second, <code>LocalEpmd</code> discovers the sibling node and prints:
</p>

${codeBlock(
`[chat_1@myhost] chat node listening on ws://127.0.0.1:4001
[cluster] joined chat_2@myhost`,
  "text"
)}

<p>
  Connect one WebSocket client to port <code>4001</code> and another to port <code>4002</code>
  (using <code>websocat</code>, <code>wscat</code>, or a small script):
</p>

${codeBlock(
`# Client A on node 1
websocat "ws://127.0.0.1:4001/rooms/general?user=alice"

# Client B on node 2
websocat "ws://127.0.0.1:4002/rooms/general?user=bob"`,
  "bash"
)}

<p>
  Typing <code>hello from node 1</code> in Client A's terminal immediately delivers this JSON frame
  to Client B on node 2:
</p>

${codeBlock(
`{"type":"message","room":"general","user":"alice","text":"hello from node 1","node":"chat_1@myhost","ts":1765390000000}`,
  "text"
)}

<p>
  Check cluster-wide subscriber count via <code>/status</code> on either node:
</p>

${codeBlock(
`curl -s "http://127.0.0.1:4001/status?room=general"
# {"node":"chat_1@myhost","peers":["chat_2@myhost"],"room":"general","localConnections":1,"clusterSubscribers":2}`,
  "bash"
)}

${h2("Edge cases and production notes")}
${table(
  ["Topic", "Recommendation"],
  [
    ["Serializable payloads", "<code>PubSub.broadcast</code> sends plain data across Distributed Erlang. Keep broadcasted messages to plain JSON-like objects, strings, numbers, arrays, and booleans—do not include open sockets or class instances."],
    ["Keepalive pings", "Reverse proxies often drop idle WebSockets after 60 seconds. Run a periodic <code>setInterval</code> ping on <code>wss.clients</code> and terminate sockets that miss a pong."],
    ["History consistency", `<code>Cache</code> is local to each node. If every node needs identical scrollback history, either have a single cluster-wide history actor (<code>{ global: "history" }</code>) or persist messages to a database.`],
    ["Multi-host discovery", "Swap <code>Cluster.Strategy.LocalEpmd</code> for <code>Cluster.Strategy.Dns</code> on Kubernetes or Fly.io, or <code>Cluster.Strategy.Gossip</code> on a private VPC. See <a href=\"clustering.html\">Clustering</a>."],
  ]
)}
`,
};
