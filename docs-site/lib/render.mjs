// Zero-dependency HTML renderer, syntax highlighter & layout engine for tsbeam docs.

export const REPO_URL = "https://github.com/ifharry/tsbeam";
export const DOCS_VERSION = "v0.1.0 · OTP 29";

export const NAV_GROUPS = [
  {
    title: "Getting Started",
    items: [
      { slug: "introduction", num: "01", title: "Introduction" },
      { slug: "basic-types", num: "02", title: "TypeScript on the BEAM" },
      { slug: "packages-and-express", num: "03", title: "npm Packages & Express" },
    ],
  },
  {
    title: "BEAM & OTP Concurrency",
    items: [
      { slug: "processes", num: "04", title: "Processes, Agents & Tasks" },
      { slug: "gen-server", num: "05", title: "GenServer" },
      { slug: "supervisors", num: "06", title: "Supervisors & Fault Tolerance" },
      { slug: "ets-and-registry", num: "07", title: "ETS & Process Registry" },
    ],
  },
  {
    title: "Distributed & Production",
    items: [
      { slug: "clustering", num: "08", title: "Distributed Erlang & Cluster" },
      { slug: "hot-code-reloading", num: "09", title: "Bundling & Hot Upgrades" },
      { slug: "ffi-and-otp", num: "10", title: "Erlang FFI, .erl & otp:*" },
    ],
  },
  {
    title: "Reference",
    items: [
      { slug: "cli-reference", num: "11", title: "CLI Reference" },
      { slug: "nodejs-compatibility", num: "12", title: "Node.js Compat & Benchmarks" },
    ],
  },
];

export const ALL_CHAPTERS = NAV_GROUPS.flatMap((g) =>
  g.items.map((item) => ({ ...item, group: g.title }))
);

export function escapeHtml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

export function slugify(text) {
  return String(text)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

// Single-pass syntax highlighters (no nested-tag corruption)
const TS_KEYWORDS = new Set([
  "import", "export", "from", "default", "as", "type", "interface", "class",
  "implements", "extends", "constructor", "public", "private", "protected",
  "readonly", "static", "abstract", "override", "const", "let", "var",
  "function", "return", "if", "else", "for", "of", "in", "while", "do",
  "switch", "case", "break", "continue", "default", "try", "catch", "finally",
  "throw", "new", "typeof", "instanceof", "void", "delete", "async", "await",
  "yield", "true", "false", "null", "undefined", "this", "super", "enum",
  "namespace", "satisfies", "keyof", "infer", "unknown", "never", "any",
  "string", "number", "boolean", "bigint", "symbol", "object",
]);

const ERL_KEYWORDS = new Set([
  "after", "and", "andalso", "band", "begin", "bnot", "bor", "bsl", "bsr",
  "bxor", "case", "catch", "cond", "div", "end", "fun", "if", "let", "not",
  "of", "or", "orelse", "receive", "rem", "try", "when", "xor", "true",
  "false", "ok", "error", "undefined",
]);

const BASH_KEYWORDS = new Set([
  "if", "then", "else", "fi", "for", "in", "do", "done", "export", "cd",
  "echo", "cat", "rm", "mkdir", "bash", "cargo", "npm", "npx", "node", "erl",
  "erlc", "epmd", "curl", "tsbeam", "git",
]);

export function highlightCode(rawCode, lang = "text") {
  const code = rawCode.replace(/^\n+|\n+$/g, "");
  const l = lang.toLowerCase();

  if (l === "ts" || l === "typescript" || l === "js" || l === "javascript" || l === "tsx") {
    const tokenRe =
      /(\/\/[^\n]*|\/\*[\s\S]*?\*\/|`(?:\\[\s\S]|[^`\\])*`|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\b0[xX][0-9a-fA-F_]+\b|\b\d+(?:\.\d+)?n?\b|\b[A-Za-z_$][A-Za-z0-9_$]*\b)/g;
    let out = "";
    let last = 0;
    for (const m of code.matchAll(tokenRe)) {
      if (m.index > last) out += escapeHtml(code.slice(last, m.index));
      const tok = m[0];
      const nextChar = code[m.index + tok.length] || "";
      if (tok.startsWith("//") || tok.startsWith("/*")) {
        out += `<span class="tok-comment">${escapeHtml(tok)}</span>`;
      } else if (tok.startsWith('"') || tok.startsWith("'") || tok.startsWith("`")) {
        out += `<span class="tok-str">${escapeHtml(tok)}</span>`;
      } else if (/^\d/.test(tok)) {
        out += `<span class="tok-num">${escapeHtml(tok)}</span>`;
      } else if (TS_KEYWORDS.has(tok)) {
        out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
      } else if (/^[A-Z][A-Za-z0-9_]*$/.test(tok)) {
        out += `<span class="tok-type">${escapeHtml(tok)}</span>`;
      } else if (nextChar === "(") {
        out += `<span class="tok-fn">${escapeHtml(tok)}</span>`;
      } else {
        out += escapeHtml(tok);
      }
      last = m.index + tok.length;
    }
    if (last < code.length) out += escapeHtml(code.slice(last));
    return out;
  }

  if (l === "erl" || l === "erlang") {
    const tokenRe =
      /(%[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|-[a-z_][a-zA-Z0-9_]*|\?[A-Z_][A-Z0-9_]*|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z0-9_@]*\b)/g;
    let out = "";
    let last = 0;
    for (const m of code.matchAll(tokenRe)) {
      if (m.index > last) out += escapeHtml(code.slice(last, m.index));
      const tok = m[0];
      const nextChar = code[m.index + tok.length] || "";
      if (tok.startsWith("%")) {
        out += `<span class="tok-comment">${escapeHtml(tok)}</span>`;
      } else if (tok.startsWith('"')) {
        out += `<span class="tok-str">${escapeHtml(tok)}</span>`;
      } else if (tok.startsWith("'") || tok.startsWith("?")) {
        out += `<span class="tok-atom">${escapeHtml(tok)}</span>`;
      } else if (tok.startsWith("-")) {
        out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
      } else if (/^\d/.test(tok)) {
        out += `<span class="tok-num">${escapeHtml(tok)}</span>`;
      } else if (ERL_KEYWORDS.has(tok)) {
        out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
      } else if (/^[A-Z_]/.test(tok)) {
        out += `<span class="tok-type">${escapeHtml(tok)}</span>`;
      } else if (nextChar === "(" || nextChar === ":") {
        out += `<span class="tok-fn">${escapeHtml(tok)}</span>`;
      } else {
        out += escapeHtml(tok);
      }
      last = m.index + tok.length;
    }
    if (last < code.length) out += escapeHtml(code.slice(last));
    return out;
  }

  if (l === "bash" || l === "sh" || l === "shell") {
    const lines = code.split("\n");
    return lines
      .map((line) => {
        if (/^\s*#/.test(line)) {
          return `<span class="tok-comment">${escapeHtml(line)}</span>`;
        }
        const tokenRe =
          /(#[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|--?[a-zA-Z0-9_-]+|\$[A-Za-z0-9_{}()@.-]+|\b[a-zA-Z0-9_./:-]+\b)/g;
        let out = "";
        let last = 0;
        let firstWord = true;
        for (const m of line.matchAll(tokenRe)) {
          if (m.index > last) out += escapeHtml(line.slice(last, m.index));
          const tok = m[0];
          if (tok.startsWith("#")) {
            out += `<span class="tok-comment">${escapeHtml(tok)}</span>`;
          } else if (tok.startsWith('"') || tok.startsWith("'")) {
            out += `<span class="tok-str">${escapeHtml(tok)}</span>`;
          } else if (tok.startsWith("-")) {
            out += `<span class="tok-atom">${escapeHtml(tok)}</span>`;
          } else if (tok.startsWith("$")) {
            out += `<span class="tok-type">${escapeHtml(tok)}</span>`;
          } else if (firstWord && BASH_KEYWORDS.has(tok)) {
            out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
            firstWord = false;
          } else {
            out += escapeHtml(tok);
            if (tok !== "&&" && tok !== "|") firstWord = false;
          }
          last = m.index + tok.length;
        }
        if (last < line.length) out += escapeHtml(line.slice(last));
        return out;
      })
      .join("\n");
  }

  if (l === "json") {
    const tokenRe =
      /("(?:\\.|[^"\\])*"\s*:|"(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\d+(?:\.\d+)?)/g;
    let out = "";
    let last = 0;
    for (const m of code.matchAll(tokenRe)) {
      if (m.index > last) out += escapeHtml(code.slice(last, m.index));
      const tok = m[0];
      if (tok.endsWith(":")) {
        const key = tok.slice(0, -1);
        out += `<span class="tok-type">${escapeHtml(key)}</span>:`;
      } else if (tok.startsWith('"')) {
        out += `<span class="tok-str">${escapeHtml(tok)}</span>`;
      } else if (tok === "true" || tok === "false" || tok === "null") {
        out += `<span class="tok-kw">${escapeHtml(tok)}</span>`;
      } else {
        out += `<span class="tok-num">${escapeHtml(tok)}</span>`;
      }
      last = m.index + tok.length;
    }
    if (last < code.length) out += escapeHtml(code.slice(last));
    return out;
  }

  return escapeHtml(code);
}

// Content helper blocks
export function codeBlock(code, lang = "ts", filename = "") {
  const displayLang = lang === "ts" ? "TypeScript" : lang === "erl" ? "Erlang" : lang === "bash" ? "Shell" : lang === "json" ? "JSON" : lang;
  return `<div class="code-block">
  <div class="code-header">
    <div class="code-header-left">
      <span class="code-lang">${escapeHtml(displayLang)}</span>
      ${filename ? `<span class="code-filename">${escapeHtml(filename)}</span>` : ""}
    </div>
    <button class="copy-btn" type="button" aria-label="Copy code">Copy</button>
  </div>
  <pre><code>${highlightCode(code, lang)}</code></pre>
</div>`;
}

export function callout(kind, title, htmlBody) {
  return `<div class="callout ${escapeHtml(kind)}">
  <div class="callout-title">${escapeHtml(title)}</div>
  ${htmlBody}
</div>`;
}

export function h2(text, id) {
  const hid = id || slugify(text);
  return `<h2 id="${escapeHtml(hid)}">${escapeHtml(text)}<a class="heading-anchor" href="#${escapeHtml(hid)}" aria-label="Link to ${escapeHtml(text)}">#</a></h2>`;
}

export function h3(text, id) {
  const hid = id || slugify(text);
  return `<h3 id="${escapeHtml(hid)}">${escapeHtml(text)}<a class="heading-anchor" href="#${escapeHtml(hid)}" aria-label="Link to ${escapeHtml(text)}">#</a></h3>`;
}

export function table(headers, rows, numericCols = []) {
  const numSet = new Set(numericCols);
  const thead = headers
    .map((h, i) => `<th${numSet.has(i) ? ' class="num"' : ""}>${h}</th>`)
    .join("");
  const tbody = rows
    .map(
      (r) =>
        `<tr>${r
          .map((cell, i) => `<td${numSet.has(i) ? ' class="num"' : ""}>${cell}</td>`)
          .join("")}</tr>`
    )
    .join("\n");
  return `<div class="table-wrap"><table><thead><tr>${thead}</tr></thead><tbody>${tbody}</tbody></table></div>`;
}

export function decodeHtml(str) {
  return String(str)
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, "&");
}

export function extractHeadings(html) {
  const headings = [];
  const re = /<(h[23])\s+id="([^"]+)">([\s\S]*?)<a class="heading-anchor"/g;
  for (const m of html.matchAll(re)) {
    headings.push({
      level: m[1] === "h2" ? 2 : 3,
      id: m[2],
      text: decodeHtml(m[3].replace(/<[^>]+>/g, "").trim()),
    });
  }
  return headings;
}

export function stripHtml(html) {
  return html
    .replace(/<div class="code-header">[\s\S]*?<\/div>/g, " ")
    .replace(/<[^>]+>/g, " ")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/\s+/g, " ")
    .trim();
}

export function renderPage(page) {
  const {
    slug,
    title,
    group,
    description,
    lead,
    body,
    isLanding = false,
  } = page;

  const headings = extractHeadings(body);
  const idx = ALL_CHAPTERS.findIndex((c) => c.slug === slug);
  const prev = idx > 0 ? ALL_CHAPTERS[idx - 1] : null;
  const next =
    idx >= 0 && idx < ALL_CHAPTERS.length - 1
      ? ALL_CHAPTERS[idx + 1]
      : isLanding
      ? ALL_CHAPTERS[0]
      : null;

  const sidebarHtml = NAV_GROUPS.map(
    (g) => `
    <div class="nav-group">
      <div class="nav-group-title">${escapeHtml(g.title)}</div>
      <ul class="nav-list">
        ${g.items
          .map(
            (item) => `<li><a class="nav-link${
              item.slug === slug ? " active" : ""
            }" href="${item.slug}.html"><span class="nav-num">${
              item.num
            }</span><span>${escapeHtml(item.title)}</span></a></li>`
          )
          .join("\n")}
      </ul>
    </div>`
  ).join("\n");

  const tocHtml =
    headings.length > 0
      ? `<aside class="toc" aria-label="On this page">
      <div class="toc-title">On This Page</div>
      <ul class="toc-list">
        ${headings
          .map(
            (h) =>
              `<li class="toc-item toc-h${h.level}"><a class="toc-link" href="#${escapeHtml(
                h.id
              )}">${escapeHtml(h.text)}</a></li>`
          )
          .join("\n")}
      </ul>
    </aside>`
      : "";

  const pagerHtml =
    prev || next
      ? `<nav class="pager" aria-label="Chapter navigation">
      ${
        prev
          ? `<a class="pager-link prev" href="${prev.slug}.html"><span class="pager-dir">← Previous</span><span class="pager-title">${escapeHtml(
              prev.title
            )}</span></a>`
          : `<div></div>`
      }
      ${
        next
          ? `<a class="pager-link next" href="${next.slug}.html"><span class="pager-dir">Next →</span><span class="pager-title">${escapeHtml(
              next.title
            )}</span></a>`
          : `<div></div>`
      }
    </nav>`
      : "";

  const editFile = isLanding ? "docs-site/pages/index.mjs" : `docs-site/pages/${slug}.mjs`;
  const pageTitle = isLanding ? "tsbeam — TypeScript on the BEAM" : `${title} — tsbeam Docs`;

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(pageTitle)}</title>
  <meta name="description" content="${escapeHtml(description)}">
  <link rel="stylesheet" href="assets/style.css">
  <script>
    (function(){
      var t = localStorage.getItem("tsbeam-docs-theme");
      if (t !== "dark" && t !== "light") {
        t = window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
      }
      document.documentElement.setAttribute("data-theme", t);
    })();
  </script>
</head>
<body>
  <header class="mobile-header">
    <div class="mobile-header-left">
      <button id="mobile-menu-btn" class="icon-btn" type="button" aria-label="Toggle navigation" aria-expanded="false">
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
      </button>
      <a class="brand" href="index.html">
        <span class="brand-mark">ts</span>
        <span class="brand-name">tsbeam</span>
      </a>
    </div>
    <button class="icon-btn" type="button" data-theme-toggle aria-label="Toggle theme"></button>
  </header>

  <div class="sidebar-backdrop" id="sidebar-backdrop"></div>

  <div class="layout">
    <aside class="sidebar" id="sidebar" aria-label="Documentation navigation">
      <div class="sidebar-header">
        <a class="brand" href="index.html">
          <span class="brand-mark">ts</span>
          <span class="brand-meta">
            <span class="brand-name">tsbeam</span>
            <span class="brand-version">${escapeHtml(DOCS_VERSION)}</span>
          </span>
        </a>
        <button class="icon-btn" type="button" data-theme-toggle aria-label="Toggle theme"></button>
      </div>

      <div class="sidebar-search">
        <div class="search-input-wrap">
          <span class="search-icon" aria-hidden="true">
            <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>
          </span>
          <input id="search-input" class="search-input" type="search" placeholder="Search docs..." autocomplete="off" aria-label="Search documentation">
          <span class="search-kbd">/</span>
        </div>
        <div id="search-results" class="search-results" role="listbox" aria-label="Search results"></div>
      </div>

      <nav class="sidebar-nav">
        ${sidebarHtml}
      </nav>

      <div class="sidebar-footer">
        <a href="${REPO_URL}" target="_blank" rel="noopener noreferrer">
          <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.11.79-.25.79-.56v-2.01c-3.2.7-3.87-1.36-3.87-1.36-.52-1.33-1.28-1.69-1.28-1.69-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.7 1.26 3.36.96.1-.75.4-1.26.73-1.55-2.55-.29-5.24-1.28-5.24-5.69 0-1.26.45-2.28 1.19-3.09-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.18 1.18a11.05 11.05 0 0 1 5.79 0c2.21-1.49 3.18-1.18 3.18-1.18.63 1.59.23 2.76.11 3.05.74.81 1.19 1.83 1.19 3.09 0 4.42-2.69 5.4-5.25 5.68.41.36.78 1.06.78 2.14v3.17c0 .31.21.68.8.56A11.51 11.51 0 0 0 23.5 12C23.5 5.65 18.35.5 12 .5z"/></svg>
          ifharry/tsbeam
        </a>
        <span>OTP 29</span>
      </div>
    </aside>

    <div class="main-wrap">
      <div class="main-container">
        <main class="content">
          ${
            !isLanding
              ? `<div class="page-topbar">
            <div class="breadcrumb">
              <a href="index.html">tsbeam</a>
              <span class="breadcrumb-sep">/</span>
              <span>${escapeHtml(group)}</span>
              <span class="breadcrumb-sep">/</span>
              <span>${escapeHtml(title)}</span>
            </div>
            <a class="edit-link" href="${REPO_URL}/blob/main/${editFile}" target="_blank" rel="noopener noreferrer">Edit on GitHub ↗</a>
          </div>
          <h1>${escapeHtml(title)}</h1>
          ${lead ? `<p class="page-lead">${lead}</p>` : ""}`
              : ""
          }

          ${body}

          ${pagerHtml}

          <footer class="site-footer">
            <span>tsbeam — TypeScript &amp; Node.js compiled to Erlang/OTP 29 BEAM bytecode</span>
            <a href="${REPO_URL}" target="_blank" rel="noopener noreferrer">GitHub Repository</a>
          </footer>
        </main>

        ${tocHtml}
      </div>
    </div>
  </div>

  <script src="assets/app.js"></script>
</body>
</html>
`;

  const searchEntry = {
    href: `${slug}.html`,
    title: isLanding ? "tsbeam Home" : title,
    group: isLanding ? "Overview" : group,
    description,
    headings: headings.map((h) => ({ id: h.id, text: h.text })),
    text: stripHtml(body).slice(0, 6000),
  };

  return { html, searchEntry };
}
