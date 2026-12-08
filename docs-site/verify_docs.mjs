#!/usr/bin/env node
// Static site verifier for tsbeam docs-site/ & .github/workflows/pages.yml.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");

const EXPECTED_CHAPTERS = [
  "introduction.html",
  "basic-types.html",
  "packages-and-express.html",
  "processes.html",
  "gen-server.html",
  "supervisors.html",
  "ets-and-registry.html",
  "clustering.html",
  "hot-code-reloading.html",
  "ffi-and-otp.html",
  "cli-reference.html",
  "nodejs-compatibility.html",
];

const ALL_EXPECTED_HTML = ["index.html", ...EXPECTED_CHAPTERS];

const BANNED_PHRASES = [
  "blazing-fast",
  "supercharge",
  "unlock",
  "seamless",
  "production-grade",
  "comprehensive",
  "first-class",
  "effortlessly",
  "under the hood",
  "out of the box",
  "cutting-edge",
];

const errors = [];
function fail(msg) {
  errors.push(msg);
}

// 1. Check all expected HTML files exist and parse cleanly
const idsByFile = new Map();
const htmlByFile = new Map();

for (const file of ALL_EXPECTED_HTML) {
  const full = path.join(__dirname, file);
  if (!fs.existsSync(full)) {
    fail(`Missing expected HTML file: ${file}`);
    continue;
  }
  const content = fs.readFileSync(full, "utf8");
  htmlByFile.set(file, content);

  if (!content.startsWith("<!DOCTYPE html>")) {
    fail(`${file}: missing <!DOCTYPE html> declaration`);
  }
  for (const tag of ["html", "head", "body", "main", "aside", "nav"]) {
    const opens = (content.match(new RegExp(`<${tag}(?:\\s|>)`, "g")) || []).length;
    const closes = (content.match(new RegExp(`</${tag}>`, "g")) || []).length;
    if (opens === 0) fail(`${file}: missing <${tag}>`);
    if (opens !== closes) fail(`${file}: unbalanced <${tag}> (${opens} open vs ${closes} close)`);
  }
  if (!/<title>[^<]+<\/title>/.test(content)) {
    fail(`${file}: missing non-empty <title>`);
  }

  // Check for banned buzzwords in rendered prose
  const low = content.toLowerCase();
  for (const phrase of BANNED_PHRASES) {
    if (low.includes(phrase)) {
      fail(`${file}: contains banned hype phrase "${phrase}"`);
    }
  }

  // Collect all id="..." attributes in this file
  const ids = new Set();
  for (const m of content.matchAll(/\bid="([^"]+)"/g)) {
    ids.add(m[1]);
  }
  idsByFile.set(file, ids);
}

// 2. Verify every internal href and src resolves (including #fragment anchors)
let checkedLinks = 0;
for (const [file, content] of htmlByFile.entries()) {
  for (const m of content.matchAll(/\b(?:href|src)="([^"]+)"/g)) {
    const raw = m[1];
    if (
      raw.startsWith("http://") ||
      raw.startsWith("https://") ||
      raw.startsWith("mailto:") ||
      raw.startsWith("data:")
    ) {
      continue;
    }
    checkedLinks++;

    if (raw.startsWith("#")) {
      const frag = raw.slice(1);
      if (!idsByFile.get(file)?.has(frag)) {
        fail(`${file}: broken local anchor link "${raw}"`);
      }
      continue;
    }

    const [targetPath, frag] = raw.split("#");
    const resolved = path.resolve(__dirname, targetPath);
    if (!fs.existsSync(resolved)) {
      fail(`${file}: broken internal link "${raw}" -> ${resolved} not found`);
      continue;
    }
    if (frag && targetPath.endsWith(".html")) {
      const targetIds = idsByFile.get(path.basename(targetPath));
      if (!targetIds || !targetIds.has(frag)) {
        fail(`${file}: broken cross-page anchor "${raw}" (id "${frag}" not found in ${targetPath})`);
      }
    }
  }
}

// 3. Verify search-index.json covers all 12 chapters
const searchPath = path.join(__dirname, "assets", "search-index.json");
if (!fs.existsSync(searchPath)) {
  fail("Missing assets/search-index.json");
} else {
  try {
    const idx = JSON.parse(fs.readFileSync(searchPath, "utf8"));
    if (!Array.isArray(idx)) {
      fail("assets/search-index.json must be a JSON array");
    } else {
      const indexedHrefs = new Set(idx.map((e) => e.href));
      for (const ch of EXPECTED_CHAPTERS) {
        if (!indexedHrefs.has(ch)) {
          fail(`assets/search-index.json missing chapter: ${ch}`);
        }
      }
      for (const entry of idx) {
        if (!entry.title || !entry.text || entry.text.length < 50) {
          fail(`assets/search-index.json entry "${entry.href}" has empty/short text`);
        }
        if (!Array.isArray(entry.headings) || entry.headings.length === 0) {
          fail(`assets/search-index.json entry "${entry.href}" has no indexed headings`);
        }
      }
    }
  } catch (err) {
    fail(`Invalid JSON in assets/search-index.json: ${err.message}`);
  }
}

// 4. Verify ZERO references to the removed legacy GenServer wrapper anywhere in docs-site/
function walkFiles(dir) {
  const out = [];
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, ent.name);
    if (ent.isDirectory()) out.push(...walkFiles(p));
    else out.push(p);
  }
  return out;
}

const FORBIDDEN = ["tsbeam", "gen", "server"].join("_");
for (const f of walkFiles(__dirname)) {
  if (path.basename(f) === "verify_docs.mjs") continue;
  const text = fs.readFileSync(f, "utf8");
  if (text.toLowerCase().includes(FORBIDDEN)) {
    fail(`Forbidden legacy reference "${FORBIDDEN}" found in ${path.relative(REPO_ROOT, f)}`);
  }
}

// 5. Verify .github/workflows/pages.yml exists and uses official GitHub Pages actions
const pagesYml = path.join(REPO_ROOT, ".github", "workflows", "pages.yml");
if (!fs.existsSync(pagesYml)) {
  fail("Missing .github/workflows/pages.yml");
} else {
  const yml = fs.readFileSync(pagesYml, "utf8");
  for (const required of [
    "actions/checkout@v4",
    "actions/configure-pages@v5",
    "actions/upload-pages-artifact@v3",
    "actions/deploy-pages@v4",
    "pages: write",
    "id-token: write",
    "concurrency:",
  ]) {
    if (!yml.includes(required)) {
      fail(`.github/workflows/pages.yml missing required directive: ${required}`);
    }
  }
}

// 6. Verify .nojekyll exists
if (!fs.existsSync(path.join(__dirname, ".nojekyll"))) {
  fail("Missing docs-site/.nojekyll");
}

if (errors.length > 0) {
  console.error(`DOCS VERIFICATION FAILED (${errors.length} errors):`);
  for (const e of errors) console.error(`  - ${e}`);
  process.exit(1);
}

console.log(
  `DOCS VERIFICATION PASSED: ${ALL_EXPECTED_HTML.length} HTML pages, ${checkedLinks} internal links/anchors verified (0 broken), ${EXPECTED_CHAPTERS.length}/12 chapters indexed in search-index.json, 0 legacy references, 0 hype buzzwords, pages.yml valid.`
);
