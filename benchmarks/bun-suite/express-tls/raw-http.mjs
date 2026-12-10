// Raw node:http hello-world (apples-to-apples bombardier -c 50 -d 5s comparison)
import http from "node:http";

const port = Number(process.env.PORT || 3000);
let i = 0;

const server = http.createServer((req, res) => {
  const body = "Hello World! (request number: " + i++ + ")";
  res.writeHead(200, {
    "Content-Type": "text/plain",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
});

server.listen(port, "127.0.0.1", () => {
  console.log(`Raw HTTP server listening on port ${server.address().port}`);
});
