// Raw node:https TLS 1.3 hello-world (isolates TLS 1.3 NIF + HTTP/1.1 speed)
import fs from "node:fs";
import https from "node:https";

const port = Number(process.env.PORT || 3443);
const cert = fs.readFileSync(process.env.TLS_CERT || "cert.pem");
const key = fs.readFileSync(process.env.TLS_KEY || "key.pem");
let i = 0;

const server = https.createServer({ cert, key }, (req, res) => {
  const body = "Hello World! (request number: " + i++ + ")";
  res.writeHead(200, {
    "Content-Type": "text/plain",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
});

server.listen(port, "127.0.0.1", () => {
  console.log(`Raw HTTPS server listening on port ${server.address().port}`);
});
