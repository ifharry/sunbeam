import express from "express";

export interface Item {
  id: number;
  name: string;
  category: string;
  price: number;
}

export function createItemsRouter() {
  const router = express.Router();
  let nextId = 3;
  const items: Item[] = [
    { id: 1, name: "BEAM Compiler", category: "tools", price: 0 },
    { id: 2, name: "OTP Handbook", category: "books", price: 42 },
  ];

  // GET /api/items?category=...
  router.get("/", (req: any, res: any) => {
    const category = req.query.category;
    const filtered = category
      ? items.filter((item) => item.category === category)
      : items;
    res.json({ count: filtered.length, items: filtered });
  });

  // GET /api/items/:id
  router.get("/:id", (req: any, res: any) => {
    const id = Number(req.params.id);
    const found = items.find((item) => item.id === id);
    if (!found) {
      res.status(404).json({ error: "not_found", id });
      return;
    }
    res.json(found);
  });

  // POST /api/items
  router.post("/", (req: any, res: any) => {
    const { name, category, price } = req.body ?? {};
    if (!name || !category) {
      res.status(400).json({ error: "name and category are required" });
      return;
    }
    const created: Item = {
      id: nextId++,
      name: String(name),
      category: String(category),
      price: Number(price ?? 0),
    };
    items.push(created);
    res.status(201).json(created);
  });

  // PUT /api/items/:id
  router.put("/:id", (req: any, res: any) => {
    const id = Number(req.params.id);
    const found = items.find((item) => item.id === id);
    if (!found) {
      res.status(404).json({ error: "not_found", id });
      return;
    }
    if (req.body.name !== undefined) found.name = String(req.body.name);
    if (req.body.category !== undefined) found.category = String(req.body.category);
    if (req.body.price !== undefined) found.price = Number(req.body.price);
    res.json(found);
  });

  // DELETE /api/items/:id
  router.delete("/:id", (req: any, res: any) => {
    const id = Number(req.params.id);
    const idx = items.findIndex((item) => item.id === id);
    if (idx === -1) {
      res.status(404).json({ error: "not_found", id });
      return;
    }
    items.splice(idx, 1);
    res.status(204).end();
  });

  return router;
}
