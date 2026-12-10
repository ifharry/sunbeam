// ExDoc-style static HTML renderer & syntax highlighter for sunbeam docs.

export const REPO_URL = "https://github.com/ifharry/sunbeam";
export const DOCS_VERSION = "v0.2.0";

export const NAV_GROUPS = [
  {
    title: "Getting Started",
    items: [
      { slug: "introduction", title: "Introduction" },
      { slug: "basic-types", title: "TypeScript on the BEAM" },
      { slug: "packages-and-express", title: "Packages and HTTP" },
      { slug: "processes", title: "Processes" },
      { slug: "gen-server", title: "GenServer" },
      { slug: "supervisors", title: "Supervisors" },
      { slug: "ets-and-registry", title: "ETS and Registry" },
      { slug: "clustering", title: "Clustering" },
      { slug: "hot-code-reloading", title: "Bundling and Hot Upgrades" },
    ],
  },
  {
    title: "Interop and Reference",
    items: [
      { slug: "ffi-and-otp", title: "Erlang FFI and OTP" },
      { slug: "cli-reference", title: "CLI Reference" },
      { slug: "nodejs-compatibility", title: "Node.js Compatibility" },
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

export function decodeHtml(str) {
  return String(str)
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, "&");
}

export function slugify(text) {
  return String(text)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

const TS_KEYWORDS = new Set([
  "import", "export", "from", "default", "as", "type", "interface", "class",
  "implements", "extends", "constructor", "public", "private", "protected",
  "readonly", "static", "const", "let", "var", "function", "return", "if",
  "else", "for", "of", "in", "while", "do", "switch", "case", "break",
  "continue", "try", "catch", "finally", "throw", "new", "typeof",
  "instanceof", "void", "delete", "async", "await", "yield", "true", "false",
  "null", "undefined", "this", "super", "enum", "namespace", "satisfies",
  "unknown", "never", "any", "string", "number", "boolean", "bigint",
]);

const ERL_KEYWORDS = new Set([
  "after", "and", "andalso", "begin", "case", "catch", "end", "fun", "if",
  "not", "of", "or", "orelse", "receive", "rem", "try", "when", "true",
  "false", "ok", "error", "undefined",
]);

const BASH_KEYWORDS = new Set([
  "cd", "export", "bash", "cargo", "npm", "node", "erl", "erlc", "epmd",
  "curl", "sb", "sunbeam", "brew", "git",
]);

export function highlightCode(rawCode, lang = "text") {
  const code = rawCode.replace(/^\n+|\n+$/g, "");
  const l = lang.toLowerCase();

  if (l === "ts" || l === "typescript" || l === "js" || l === "javascript") {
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
    return code
      .split("\n")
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

  return escapeHtml(code);
}

// Flat ExDoc code block — no title bar, no dots, subtle copy button on hover
export function codeBlock(code, lang = "ts") {
  return `<div class="code-wrap"><button class="copy-btn" type="button" aria-label="Copy code">Copy</button><pre><code>${highlightCode(code, lang)}</code></pre></div>`;
}

export function admonition(kind, title, htmlBody) {
  return `<div class="admonition ${escapeHtml(kind)}"><div class="admonition-title">${escapeHtml(title)}</div>${htmlBody}</div>`;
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
    .replace(/<button[\s\S]*?<\/button>/g, " ")
    .replace(/<[^>]+>/g, " ")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/\s+/g, " ")
    .trim();
}

export function renderPage(page, outputSlug = page.slug) {
  const { slug, title, group, description, body } = page;
  const headings = extractHeadings(body);
  const idx = ALL_CHAPTERS.findIndex((c) => c.slug === slug);
  const prev = idx > 0 ? ALL_CHAPTERS[idx - 1] : null;
  const next = idx >= 0 && idx < ALL_CHAPTERS.length - 1 ? ALL_CHAPTERS[idx + 1] : null;

  const sidebarHtml = NAV_GROUPS.map(
    (g) => `
    <div class="nav-group">
      <div class="nav-group-title">${escapeHtml(g.title)}</div>
      <ul class="nav-list">
        ${g.items
          .map(
            (item) =>
              `<li><a class="nav-link${
                item.slug === slug ? " active" : ""
              }" href="${item.slug}.html">${escapeHtml(item.title)}</a></li>`
          )
          .join("\n")}
      </ul>
    </div>`
  ).join("\n");

  const pagerHtml =
    prev || next
      ? `<nav class="pager" aria-label="Chapter navigation">
      ${
        prev
          ? `<div class="pager-prev"><span class="pager-label">Previous Page</span><a href="${prev.slug}.html">&larr; ${escapeHtml(prev.title)}</a></div>`
          : `<div></div>`
      }
      ${
        next
          ? `<div class="pager-next"><span class="pager-label">Next Page</span><a href="${next.slug}.html">${escapeHtml(next.title)} &rarr;</a></div>`
          : `<div></div>`
      }
    </nav>`
      : "";

  const canonical =
    outputSlug === "index"
      ? `\n  <link rel="canonical" href="introduction.html">`
      : "";

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(title)} — sunbeam ${escapeHtml(DOCS_VERSION)}</title>
  <meta name="description" content="${escapeHtml(description)}">${canonical}
  <link rel="stylesheet" href="assets/style.css">
  <script>
    (function(){
      if (localStorage.getItem("sunbeam-docs-theme") === "dark") {
        document.documentElement.setAttribute("data-theme", "dark");
      }
    })();
  </script>
</head>
<body>
  <header class="mobile-header">
    <div class="mobile-header-left">
      <button id="mobile-menu-btn" class="menu-btn" type="button" aria-label="Toggle navigation" aria-expanded="false">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
      </button>
      <a class="mobile-brand" href="introduction.html">sunbeam</a>
    </div>
    <button class="theme-btn" type="button" data-theme-toggle>Dark theme</button>
  </header>

  <div class="sidebar-backdrop" id="sidebar-backdrop"></div>

  <div class="layout">
    <aside class="sidebar" id="sidebar" aria-label="Documentation navigation">
      <div class="sidebar-header">
        <a class="sidebar-title" href="introduction.html">sunbeam</a>
        <div class="sidebar-version">${escapeHtml(DOCS_VERSION)}</div>
      </div>

      <div class="sidebar-search">
        <input id="search-input" class="search-input" type="search" placeholder="Press / to search" autocomplete="off" aria-label="Search documentation">
        <div id="search-results" class="search-results" role="listbox" aria-label="Search results"></div>
      </div>

      <nav class="sidebar-nav">
        ${sidebarHtml}
      </nav>

      <div class="sidebar-footer">
        <button class="theme-btn" type="button" data-theme-toggle>Dark theme</button>
        <a href="${REPO_URL}" target="_blank" rel="noopener noreferrer">GitHub</a>
      </div>
    </aside>

    <div class="main-wrap">
      <main class="content">
        <div class="page-header">
          <h1>${escapeHtml(title)}</h1>
          <a class="source-link" href="${REPO_URL}/blob/main/docs-site/pages/${slug}.mjs" target="_blank" rel="noopener noreferrer">View Source</a>
        </div>

        ${body}

        ${pagerHtml}

        <footer class="site-footer">
          <span>sunbeam ${escapeHtml(DOCS_VERSION)}</span>
          <a href="${REPO_URL}" target="_blank" rel="noopener noreferrer">ifharry/sunbeam</a>
        </footer>
      </main>
    </div>
  </div>

  <script src="assets/app.js"></script>
</body>
</html>
`;

  const searchEntry = {
    href: `${slug}.html`,
    title,
    group,
    description,
    headings: headings.map((h) => ({ id: h.id, text: h.text })),
    text: stripHtml(body).slice(0, 6000),
  };

  return { html, searchEntry };
}
