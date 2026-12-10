#!/usr/bin/env node
// Static documentation site generator for sunbeam (ExDoc-style, 31 chapters).
// Outputs standalone HTML pages and assets/search-index.json into docs-site/.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ALL_CHAPTERS, renderPage } from "./lib/render.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const PAGES = [];
for (const ch of ALL_CHAPTERS) {
  const modPath = path.join(__dirname, "pages", `${ch.slug}.mjs`);
  const mod = await import(modPath);
  PAGES.push(mod.default);
}

const searchIndex = [];

// index.html lands directly on Introduction (just like hexdocs.pm/elixir/)
const introPage = PAGES.find((p) => p.slug === "introduction");
const indexRender = renderPage(introPage, "index");
const indexOut = path.join(__dirname, "index.html");
fs.writeFileSync(indexOut, indexRender.html, "utf8");
console.log(`Built ${path.relative(process.cwd(), indexOut)} (${indexRender.html.length} bytes)`);

for (const page of PAGES) {
  const { html, searchEntry } = renderPage(page);
  const outPath = path.join(__dirname, `${page.slug}.html`);
  fs.writeFileSync(outPath, html, "utf8");
  searchIndex.push(searchEntry);
  console.log(`Built ${path.relative(process.cwd(), outPath)} (${html.length} bytes)`);
}

const searchOut = path.join(__dirname, "assets", "search-index.json");
fs.writeFileSync(searchOut, JSON.stringify(searchIndex, null, 2) + "\n", "utf8");
console.log(
  `Built ${path.relative(process.cwd(), searchOut)} (${searchIndex.length} pages indexed)`
);
