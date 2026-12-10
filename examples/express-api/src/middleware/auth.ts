let reqSeq = 0;

export function requestIdMiddleware(req: any, res: any, next: any): void {
  reqSeq += 1;
  const id = `req-${reqSeq}`;
  req.requestId = id;
  res.setHeader("x-request-id", id);
  next();
}

export function requireApiKey(req: any, res: any, next: any): void {
  const key = req.headers["x-api-key"];
  if (key !== "sunbeam-secret") {
    res.status(401).json({ error: "unauthorized", requestId: req.requestId });
    return;
  }
  next();
}
