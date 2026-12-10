// Official Bun bench/express/express.mjs reproduction (express@5.2.1 over HTTP)
import express from "express";

const app = express();
const port = Number(process.env.PORT || 3000);
let i = 0;

app.get("/", (req, res) => {
  res.send("Hello World! (request number: " + i++ + ")");
});

const server = app.listen(port, "127.0.0.1", () => {
  console.log(`Express server listening on port ${server.address().port}`);
});
