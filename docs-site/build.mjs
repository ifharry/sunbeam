#!/usr/bin/env node
// Zero-dependency static documentation site generator for tsbeam.
// Outputs standalone HTML pages and assets/search-index.json directly into docs-site/.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { renderPage } from "./lib/render.mjs";

import indexPage from "./pages/index.mjs";
import introductionPage from "./pages/introduction.mjs";
import basicTypesPage from "./pages/basic-types.mjs";
import packagesAndExpressPage from "./pages/packages-and-express.mjs";
import processesPage from "./pages/processes.mjs";
import genServerPage from "./pages/gen-server.mjs";
import supervisorsPage from "./pages/supervisors.mjs";
import etsAndRegistryPage from "./pages/ets-and-registry.mjs";
import clusteringPage from "./pages/clustering.mjs";
import hotCodeReloadingPage from "./pages/hot-code-reloading.mjs";
import ffiAndOtpPage from "./pages/ffi-and-otp.mjs";
import cliReferencePage from "./pages/cli-reference.mjs";
import nodejsCompatibilityPage from "./pages/nodejs-compatibility.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const PAGES = [
  indexPage,
  introductionPage,
  basicTypesPage,
  packagesAndExpressPage,
  processesPage,
  genServerPage,
  supervisorsPage,
  etsAndRegistryPage,
  clusteringPage,
  hotCodeReloadingPage,
  ffiAndOtpPage,
  cliReferencePage,
  nodejsCompatibilityPage,
];

const searchIndex = [];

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
