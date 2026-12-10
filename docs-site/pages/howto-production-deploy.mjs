import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "howto-production-deploy",
  title: "Bundle and Deploy to Production",
  group: "How-To Guides",
  description:
    "Package a sunbeam release with sb bundle and deploy it via multi-stage Docker, systemd, Kubernetes headless Services with Cluster.Strategy.Dns, Fly.io .internal DNS, firewall rules, and live sb reload.",
  body: `
<p>
  Production deployments do not need the Rust <code>sb</code> compiler, <code>node_modules</code>,
  or TypeScript source files on the runtime host. <code>sb bundle</code> compiles everything into
  <code>.beam</code> bytecode and writes a self-contained release directory that runs directly on
  Erlang/OTP 29.
</p>

${h2("1. Build and inspect an sb bundle release")}
<p>
  Generate a release directory with an explicit application name and version:
</p>

${codeBlock(
`sb bundle src/index.ts -o dist --name orders-api --version 1.2.0`,
  "bash"
)}

<p>The output directory contains everything needed to start the node:</p>

${codeBlock(
`dist/
├── orders-api      # Executable POSIX launcher script (chmod +x)
├── manifest.json   # Release metadata, entry module atom, module & extern list
├── ebin/           # Compiled .beam files for your app, npm deps, and .erl externs
└── rt/             # sunbeam runtime .beam files and sunbeam_nif.so`,
  "text"
)}

<p>
  The generated launcher automatically passes <code>-noshell +P 1048576 +SDio 32</code> to
  <code>erl</code>, starts <code>epmd -daemon</code> when distribution is enabled, and accepts the
  following runtime flags:
</p>

${table(
  ["Launcher flag", "Effect"],
  [
    ["<code>--name &lt;node@host&gt;</code>", "Start a long-name distributed BEAM node (required across hosts/containers)."],
    ["<code>--sname &lt;short&gt;</code>", "Start a short-name distributed BEAM node (single host / local LAN)."],
    ["<code>--cookie &lt;secret&gt;</code>", "Set the Distributed Erlang cluster cookie (<code>-setcookie</code>)."],
    ["<code>--erl-arg &lt;arg&gt;</code>", "Append raw Erlang VM flags (repeatable), such as kernel port ranges or IPv6 distribution."],
    ["<code>-- &lt;args...&gt;</code>", "Forward remaining arguments to your application's <code>process.argv</code>."],
  ]
)}

${h2("2. Multi-stage Dockerfile")}
<p>
  Use a multi-stage build so the final container only ships Erlang/OTP 29, OpenSSL/zlib runtime
  libraries, and your <code>dist/</code> bundle—no Rust toolchain, C compiler, or source code:
</p>

${codeBlock(
`# Stage 1: build sunbeam bundle with OTP 29 + Rust/sb
FROM erlang:29-slim AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \\
    ca-certificates curl build-essential pkg-config libssl-dev zlib1g-dev \\
    && rm -rf /var/lib/apt/lists/*

# Install sb (replace with pinned release binary or cargo install in your CI)
COPY --from=ghcr.io/ifharry/sunbeam:latest /usr/local/bin/sb /usr/local/bin/sb

WORKDIR /app
COPY package.json package-lock.json* tsconfig.json sunbeam.d.ts ./
RUN sb install
COPY src ./src
RUN sb bundle src/index.ts -o /app/dist --name orders-api --version 1.2.0

# Stage 2: minimal OTP 29 runtime image
FROM erlang:29-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \\
    ca-certificates libssl3 zlib1g tini \\
    && rm -rf /var/lib/apt/lists/* \\
    && useradd --system --create-home appuser

WORKDIR /srv/orders-api
COPY --from=builder --chown=appuser:appuser /app/dist ./

USER appuser
EXPOSE 3000 4369 9100-9155

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["./orders-api", "--erl-arg", "-kernel", "--erl-arg", "inet_dist_listen_min", "--erl-arg", "9100", "--erl-arg", "inet_dist_listen_max", "--erl-arg", "9155"]`,
  "dockerfile"
)}

${admonition(
  "note",
  "Match the OTP and libc ABI between builder and runtime",
  `<p>Because <code>dist/rt/sunbeam_nif.so</code> is a native shared library linked against OpenSSL and zlib, always use the same base Linux distribution and OTP major version in both Docker stages (for example, <code>erlang:29-slim</code> for both).</p>`
)}

${h2("3. Deploy with systemd on a Linux VM")}
<p>
  Copy <code>dist/</code> to <code>/opt/orders-api</code>, store secrets in an environment file
  readable only by the service user (<code>chmod 600 /etc/orders-api.env</code>), and configure a
  <code>systemd</code> unit:
</p>

${codeBlock(
`# /etc/orders-api.env
PORT=3000
RELEASE_NODE=orders@10.0.1.12
RELEASE_COOKIE=replace_with_long_random_secret`,
  "ini"
)}

${codeBlock(
`# /etc/systemd/system/orders-api.service
[Unit]
Description=orders-api (sunbeam BEAM service)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=orders
Group=orders
WorkingDirectory=/opt/orders-api
EnvironmentFile=/etc/orders-api.env
LimitNOFILE=1048576
Restart=on-failure
RestartSec=3

ExecStart=/opt/orders-api/orders-api \\
  --name \${RELEASE_NODE} \\
  --cookie \${RELEASE_COOKIE} \\
  --erl-arg +P --erl-arg 1048576 \\
  --erl-arg +SDio --erl-arg 32 \\
  --erl-arg -kernel --erl-arg inet_dist_listen_min --erl-arg 9100 \\
  --erl-arg -kernel --erl-arg inet_dist_listen_max --erl-arg 9155

[Install]
WantedBy=multi-user.target`,
  "ini"
)}

<p>Enable and start the service:</p>

${codeBlock(
`sudo systemctl daemon-reload
sudo systemctl enable --now orders-api
sudo journalctl -u orders-api -f`,
  "bash"
)}

${h2("4. Kubernetes clustering with Cluster.Strategy.Dns")}
<p>
  In Kubernetes, a <strong>headless Service</strong> (<code>clusterIP: None</code>) publishes A/AAAA
  DNS records for every Ready pod IP. Point <code>Cluster.Strategy.Dns</code> at the headless
  Service DNS name in your application:
</p>

${codeBlock(
`import { Application, Cluster } from "sunbeam";

const dnsQuery = process.env.CLUSTER_DNS_QUERY;

Application.start({
  name: "orders_app",
  strategy: "one_for_one",
  cluster: dnsQuery
    ? {
        k8s: Cluster.Strategy.Dns({
          query: dnsQuery,
          nodeBasename: process.env.CLUSTER_NODE_BASENAME ?? "orders",
          pollingInterval: 5_000,
        }),
      }
    : undefined,
  children: [
    // your supervised servers and caches
  ],
});`,
  "ts"
)}

<p>
  Deploy a headless Service alongside a Deployment or StatefulSet that sets each pod's
  <code>--name</code> from its own pod IP (via the Downward API):
</p>

${codeBlock(
`apiVersion: v1
kind: Service
metadata:
  name: orders-headless
spec:
  clusterIP: None
  publishNotReadyAddresses: false
  selector:
    app: orders-api
  ports:
    - name: epmd
      port: 4369
    - name: http
      port: 3000
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders-api
spec:
  replicas: 3
  selector:
    matchLabels:
      app: orders-api
  template:
    metadata:
      labels:
        app: orders-api
    spec:
      containers:
        - name: orders-api
          image: ghcr.io/acme/orders-api:1.2.0
          env:
            - name: POD_IP
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
            - name: RELEASE_COOKIE
              valueFrom:
                secretKeyRef:
                  name: beam-cluster
                  key: cookie
            - name: CLUSTER_DNS_QUERY
              value: "orders-headless.default.svc.cluster.local"
            - name: CLUSTER_NODE_BASENAME
              value: "orders"
          command: ["/usr/bin/tini", "--", "/bin/sh", "-c"]
          args:
            - >
              exec ./orders-api
              --name "orders@\${POD_IP}"
              --cookie "\${RELEASE_COOKIE}"
              --erl-arg -kernel --erl-arg inet_dist_listen_min --erl-arg 9100
              --erl-arg -kernel --erl-arg inet_dist_listen_max --erl-arg 9155
          ports:
            - containerPort: 3000
            - containerPort: 4369
            - containerPort: 9100
          readinessProbe:
            httpGet:
              path: /health
              port: 3000
            periodSeconds: 5`,
  "yaml"
)}

${h2("5. Fly.io .internal DNS clustering")}
<p>
  Fly.io assigns every machine a private IPv6 address (<code>FLY_PRIVATE_IP</code>) and publishes
  AAAA records for all machines in the app at <code>&lt;FLY_APP_NAME&gt;.internal</code>. Because
  Fly's private network uses IPv6, pass <code>-proto_dist inet6_tcp</code> to the BEAM VM:
</p>

${codeBlock(
`# In your Fly entrypoint script (or CMD):
exec ./orders-api \\
  --name "\${FLY_APP_NAME}@\${FLY_PRIVATE_IP}" \\
  --cookie "\${RELEASE_COOKIE}" \\
  --erl-arg -proto_dist --erl-arg inet6_tcp \\
  --erl-arg -kernel --erl-arg inet_dist_listen_min --erl-arg 9100 \\
  --erl-arg -kernel --erl-arg inet_dist_listen_max --erl-arg 9155`,
  "bash"
)}

<p>Configure <code>Cluster.Strategy.Dns</code> to poll <code>\${FLY_APP_NAME}.internal</code>:</p>

${codeBlock(
`Cluster.Strategy.Dns({
  query: \`\${process.env.FLY_APP_NAME}.internal\`,
  nodeBasename: process.env.FLY_APP_NAME ?? "orders",
  pollingInterval: 5_000,
})`,
  "ts"
)}

${h2("6. Firewall and EPMD ports")}
<p>
  Distributed Erlang uses two network channels between cluster nodes. Restrict both strictly to your
  private VPC, Kubernetes pod network, or WireGuard mesh—never expose them to the public internet:
</p>

${table(
  ["Port", "Protocol", "Purpose"],
  [
    ["<code>4369</code>", "TCP", "EPMD (Erlang Port Mapper Daemon) — resolves node names to distribution ports."],
    ["<code>9100–9155</code>", "TCP", "Pinned Distributed Erlang range (set via <code>-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9155</code>)."],
  ]
)}

<p>
  Always generate a high-entropy <code>--cookie</code> (at least 32 random bytes) and inject it
  through your secret manager. Any process that can reach port 4369 + the distribution port range
  with a matching cookie has full RPC access to the node.
</p>

${h2("7. Live zero-downtime sb reload in production")}
<p>
  <code>sb reload</code> accepts either a TypeScript entry file <em>or</em> a pre-built
  <code>sb bundle</code> directory (it reads <code>dist/ebin/*.beam</code> directly without needing
  source code or recompilation on the production host).
</p>

${codeBlock(
`# Build the v1.3.0 release bundle in CI
sb bundle src/index.ts -o dist-v1.3.0 --name orders-api --version 1.3.0

# Ship dist-v1.3.0 to the host (or admin pod on the private network) and hot-reload
sb reload --node orders@10.0.1.12 --cookie "$RELEASE_COOKIE" ./dist-v1.3.0`,
  "bash"
)}

<p>
  When upgrading a multi-node cluster, roll through the peer list one node at a time, verifying
  <code>/health</code> after each reload, and remember to replace the on-disk release directory
  (<code>/opt/orders-api</code>) so future restarts boot on the upgraded version too.
</p>

${admonition(
  "warning",
  "When to do a full restart instead of sb reload",
  `<p><code>sb reload</code> upgrades compiled TypeScript and <code>.erl</code> modules in memory while preserving GenServer PIDs and state. Perform a normal rolling restart whenever you upgrade Erlang/OTP itself, change native NIF shared libraries (<code>sunbeam_nif.so</code> or custom C/Rust NIFs), or modify startup VM flags.</p>`
)}
`,
};
