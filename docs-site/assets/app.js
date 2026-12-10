(function () {
  "use strict";

  // 1. Theme toggle (light default, Light / Dark persisted in localStorage)
  const STORAGE_KEY = "sunbeam-docs-theme";
  const NAV_STORAGE_KEY = "sunbeam-docs-nav-collapsed";
  const root = document.documentElement;

  function getTheme() {
    const saved = localStorage.getItem(STORAGE_KEY);
    return saved === "dark" ? "dark" : "light";
  }

  function applyTheme(theme) {
    root.setAttribute("data-theme", theme);
    document.querySelectorAll("[data-theme-toggle]").forEach((btn) => {
      btn.textContent = theme === "dark" ? "Light theme" : "Dark theme";
      btn.setAttribute(
        "aria-label",
        theme === "dark" ? "Switch to light theme" : "Switch to dark theme"
      );
    });
  }

  applyTheme(getTheme());

  document.querySelectorAll("[data-theme-toggle]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const next =
        root.getAttribute("data-theme") === "dark" ? "light" : "dark";
      localStorage.setItem(STORAGE_KEY, next);
      applyTheme(next);
    });
  });

  // 2. Collapsible sidebar groups (state remembered; active page group always opens)
  function loadCollapsed() {
    try {
      const raw = JSON.parse(localStorage.getItem(NAV_STORAGE_KEY) || "[]");
      return new Set(Array.isArray(raw) ? raw : []);
    } catch {
      return new Set();
    }
  }

  function saveCollapsed(set) {
    try {
      localStorage.setItem(NAV_STORAGE_KEY, JSON.stringify([...set]));
    } catch {}
  }

  const collapsed = loadCollapsed();
  document.querySelectorAll(".nav-group[data-nav-group]").forEach((group) => {
    const id = group.getAttribute("data-nav-group");
    const btn = group.querySelector(".nav-group-toggle");
    const hasActive = group.classList.contains("has-active");
    if (collapsed.has(id) && !hasActive) {
      group.classList.add("collapsed");
      if (btn) btn.setAttribute("aria-expanded", "false");
    }
    if (btn) {
      btn.addEventListener("click", () => {
        const isNowCollapsed = group.classList.toggle("collapsed");
        btn.setAttribute("aria-expanded", String(!isNowCollapsed));
        if (isNowCollapsed) collapsed.add(id);
        else collapsed.delete(id);
        saveCollapsed(collapsed);
      });
    }
  });

  // 3. Mobile sidebar drawer
  const sidebar = document.getElementById("sidebar");
  const backdrop = document.getElementById("sidebar-backdrop");
  const menuBtn = document.getElementById("mobile-menu-btn");

  function setSidebarOpen(open) {
    if (!sidebar || !backdrop) return;
    sidebar.classList.toggle("open", open);
    backdrop.classList.toggle("open", open);
    if (menuBtn) menuBtn.setAttribute("aria-expanded", String(open));
  }

  if (menuBtn) {
    menuBtn.addEventListener("click", () => {
      setSidebarOpen(!sidebar.classList.contains("open"));
    });
  }
  if (backdrop) {
    backdrop.addEventListener("click", () => setSidebarOpen(false));
  }

  // 4. Copy buttons on code blocks
  document.querySelectorAll(".copy-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const wrap = btn.closest(".code-wrap");
      const code = wrap ? wrap.querySelector("pre code") : null;
      if (!code) return;
      const text = code.textContent || "";
      try {
        await navigator.clipboard.writeText(text);
      } catch {
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        document.execCommand("copy");
        document.body.removeChild(ta);
      }
      btn.classList.add("copied");
      btn.textContent = "Copied";
      setTimeout(() => {
        btn.classList.remove("copied");
        btn.textContent = "Copy";
      }, 1400);
    });
  });

  // 5. Client-side search across all pages + headings with category badges
  const searchInput = document.getElementById("search-input");
  const searchResults = document.getElementById("search-results");
  let searchIndex = null;
  let searchPromise = null;
  let selectedIdx = -1;

  function loadIndex() {
    if (searchIndex) return Promise.resolve(searchIndex);
    if (searchPromise) return searchPromise;
    searchPromise = fetch("assets/search-index.json")
      .then((r) => (r.ok ? r.json() : []))
      .then((data) => {
        searchIndex = Array.isArray(data) ? data : [];
        return searchIndex;
      })
      .catch(() => {
        searchIndex = [];
        return searchIndex;
      });
    return searchPromise;
  }

  function escapeHtml(s) {
    return s
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function highlight(text, terms) {
    let out = escapeHtml(text);
    for (const term of terms) {
      if (!term) continue;
      const re = new RegExp(
        `(${term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")})`,
        "gi"
      );
      out = out.replace(re, "<mark>$1</mark>");
    }
    return out;
  }

  function runSearch(query) {
    if (!searchResults) return;
    const q = query.trim().toLowerCase();
    if (!q) {
      searchResults.classList.remove("open");
      searchResults.innerHTML = "";
      selectedIdx = -1;
      return;
    }

    const terms = q.split(/\s+/).filter(Boolean);
    const matches = [];

    for (const page of searchIndex || []) {
      const titleLow = page.title.toLowerCase();
      const textLow = page.text.toLowerCase();
      const badge = page.badge || "Guide";

      if (terms.every((t) => titleLow.includes(t) || textLow.includes(t))) {
        let score = 0;
        for (const t of terms) {
          if (titleLow.includes(t)) score += 22;
          if (textLow.includes(t)) score += 4;
        }
        const idx = textLow.indexOf(terms[0]);
        const start = Math.max(0, idx - 40);
        const snippet =
          (start > 0 ? "..." : "") +
          page.text.slice(start, start + 115).trim() +
          (start + 115 < page.text.length ? "..." : "");
        matches.push({
          href: page.href,
          title: page.title,
          badge,
          meta: page.group,
          snippet,
          score,
        });
      }

      for (const h of page.headings || []) {
        const hLow = h.text.toLowerCase();
        if (terms.every((t) => hLow.includes(t) || titleLow.includes(t))) {
          let score = 10;
          for (const t of terms) {
            if (hLow.includes(t)) score += 15;
          }
          matches.push({
            href: `${page.href}#${h.id}`,
            title: h.text,
            badge,
            meta: page.title,
            snippet: "",
            score,
          });
        }
      }
    }

    matches.sort((a, b) => b.score - a.score);
    const top = matches.slice(0, 12);
    selectedIdx = -1;

    if (!top.length) {
      searchResults.innerHTML = `<div class="search-empty">No results for "${escapeHtml(query)}"</div>`;
      searchResults.classList.add("open");
      return;
    }

    searchResults.innerHTML = top
      .map(
        (m) => `
      <a class="search-result-item" href="${escapeHtml(m.href)}">
        <div class="search-result-head">
          <div class="search-result-title">${highlight(m.title, terms)}</div>
          <span class="search-result-badge">${escapeHtml(m.badge)}</span>
        </div>
        <div class="search-result-meta">${escapeHtml(m.meta)}</div>
        ${m.snippet ? `<div class="search-result-snippet">${highlight(m.snippet, terms)}</div>` : ""}
      </a>`
      )
      .join("");
    searchResults.classList.add("open");
  }

  if (searchInput && searchResults) {
    searchInput.addEventListener("focus", () => {
      loadIndex().then(() => {
        if (searchInput.value.trim()) runSearch(searchInput.value);
      });
    });

    searchInput.addEventListener("input", () => {
      loadIndex().then(() => runSearch(searchInput.value));
    });

    searchInput.addEventListener("keydown", (e) => {
      const links = searchResults.querySelectorAll(".search-result-item");
      if (e.key === "Escape") {
        searchResults.classList.remove("open");
        searchInput.blur();
        return;
      }
      if (!links.length) return;
      if (e.key === "ArrowDown") {
        e.preventDefault();
        selectedIdx = (selectedIdx + 1) % links.length;
        links.forEach((el, i) =>
          el.classList.toggle("selected", i === selectedIdx)
        );
        links[selectedIdx].scrollIntoView({ block: "nearest" });
      } else if (e.key === "ArrowUp") {
        e.preventDefault();
        selectedIdx = (selectedIdx - 1 + links.length) % links.length;
        links.forEach((el, i) =>
          el.classList.toggle("selected", i === selectedIdx)
        );
        links[selectedIdx].scrollIntoView({ block: "nearest" });
      } else if (e.key === "Enter" && selectedIdx >= 0) {
        e.preventDefault();
        window.location.href = links[selectedIdx].getAttribute("href");
      }
    });

    document.addEventListener("click", (e) => {
      if (!searchResults.contains(e.target) && e.target !== searchInput) {
        searchResults.classList.remove("open");
      }
    });
  }

  // "/" focuses search; Escape closes mobile drawer
  document.addEventListener("keydown", (e) => {
    if (
      e.key === "/" &&
      !e.ctrlKey &&
      !e.metaKey &&
      !e.altKey &&
      document.activeElement &&
      !["INPUT", "TEXTAREA"].includes(document.activeElement.tagName)
    ) {
      e.preventDefault();
      if (searchInput) {
        setSidebarOpen(true);
        searchInput.focus();
      }
    } else if (e.key === "Escape") {
      setSidebarOpen(false);
    }
  });
})();
