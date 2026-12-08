import { codeBlock, admonition, h2 } from "../lib/render.mjs";

export default {
  slug: "packages-and-express",
  title: "Packages and HTTP",
  group: "Getting Started",
  description:
    "Install npm packages with tsbeam add and run an Express HTTP API compiled to BEAM bytecode.",
  body: `
<p>
  <code>tsbeam</code> resolves packages from <code>node_modules</code> using <code>oxc_resolver</code>,
  handling both ES modules and CommonJS, <code>package.json</code> <code>exports</code> maps, JSON imports,
  and circular <code>require()</code> calls. Every imported file in <code>node_modules</code> is compiled
  to <code>.beam</code> bytecode alongside your source files.
</p>

${h2("Installing npm packages")}
<p>
  Create a project and install <code>express</code>:
</p>

${codeBlock(
`tsbeam init web_demo
cd web_demo
tsbeam add express
tsbeam add -D @types/express`,
  "bash"
)}

<p>
  Other package commands follow the same pattern: <code>tsbeam install</code> (or <code>tsbeam i</code>)
  installs dependencies listed in <code>package.json</code>, and <code>tsbeam remove &lt;pkg&gt;</code>
  removes them.
</p>

${h2("Writing an Express server")}
<p>
  Replace <code>src/index.ts</code> with a small JSON API:
</p>

${codeBlock(
`import express from "express";

interface Todo {
  id: number;
  title: string;
}

const todos: Todo[] = [{ id: 1, title: "Read the getting started guide" }];

const app = express();
app.use(express.json());

app.get("/health", (_req, res) => {
  res.json({ status: "ok" });
});

app.get("/todos", (_req, res) => {
  res.json(todos);
});

app.post("/todos", (req, res) => {
  const title = String(req.body?.title ?? "").trim();
  if (!title) {
    res.status(400).json({ error: "title is required" });
    return;
  }
  const item = { id: todos.length + 1, title };
  todos.push(item);
  res.status(201).json(item);
});

// 4-argument error handler
app.use((err: Error, _req: any, res: any, _next: any) => {
  res.status(500).json({ error: err.message });
});

app.listen(3000, () => {
  console.log("Listening on http://127.0.0.1:3000");
});`,
  "ts"
)}

<p>Start the server:</p>

${codeBlock(
`tsbeam src/index.ts`,
  "bash"
)}

<p>In another terminal, test the endpoints with <code>curl</code>:</p>

${codeBlock(
`curl -s http://127.0.0.1:3000/health
# {"status":"ok"}

curl -s -X POST http://127.0.0.1:3000/todos \\
  -H "content-type: application/json" \\
  -d '{"title":"Try BEAM processes"}'
# {"id":2,"title":"Try BEAM processes"}`,
  "bash"
)}

<p>
  While developing, you can run <code>tsbeam dev src/index.ts</code> to watch your source files and
  restart the server automatically when you save.
</p>

${h2("Mixing ESM and CommonJS")}
<p>
  Many npm packages still ship CommonJS. Inside a <code>tsbeam</code> project you can import CommonJS
  packages using standard <code>import</code> syntax or call <code>require()</code> directly. Standard
  CommonJS globals (<code>__filename</code>, <code>__dirname</code>, <code>require.resolve</code>, and
  <code>require.cache</code>) are supported, and compiled functions preserve their formal
  <code>fn.length</code> arity so Express recognizes 4-argument error middleware.
</p>

${admonition(
  "tip",
  "Tip",
  `<p>You can combine Express routes with the BEAM primitives from the next chapters — for example, storing request counters in an <code>ETS</code> table or forwarding writes to a supervised <code>GenServer</code>.</p>`
)}

<p>
  So far we have only used standard TypeScript and Node.js APIs. In the next chapter, we start working
  directly with BEAM processes.
</p>
`,
};
