(function () {
  "use strict";

  // 1. Theme Toggle (persisted in localStorage, respects prefers-color-scheme)
  const STORAGE_KEY = "tsbeam-docs-theme";
  const root = document.documentElement;

  function getPreferredTheme() {
    const saved = localStorage.getItem(STORAGE_KEY);
    if (saved === "dark" || saved === "light") return saved;
    return window.matchMedia("(prefers-color-scheme: dark)").matches
      ? "dark"
      : "light";
  }

  function applyTheme(theme) {
    root.setAttribute("data-theme", theme);
    document.querySelectorAll("[data-theme-toggle]").forEach((btn) => {
      btn.setAttribute(
        "aria-label",
        theme === "dark" ? "Switch to light theme" : "Switch to dark theme"
      );
      btn.setAttribute(
        "title",
        theme === "dark" ? "Switch to light theme" : "Switch to dark theme"
      );
      btn.innerHTML =
        theme === "dark"
          ? '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>'
          : '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>';
    });
  }

  applyTheme(getPreferredTheme());

  document.querySelectorAll("[data-theme-toggle]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const next =
        root.getAttribute("data-theme") === "dark" ? "light" : "dark";
      localStorage.setItem(STORAGE_KEY, next);
      applyTheme(next);
    });
  });

  // 2. Mobile Sidebar Drawer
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

  // 3. One-Click Copy Code Buttons
  document.querySelectorAll(".copy-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const block = btn.closest(".code-block");
      const code = block ? block.querySelector("pre code") : null;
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
      const prev = btn.innerHTML;
      btn.classList.add("copied");
      btn.textContent = "Copied!";
      setTimeout(() => {
        btn.classList.remove("copied");
        btn.innerHTML = prev;
      }, 1500);
    });
  });

  // 4. Instant Client-Side Search
  const searchInput = document.getElementById("search-input");
  const searchResults = document.getElementById("search-results");
  let searchIndex = null;
  let searchLoading = null;
  let selectedIdx = -1;

  function loadSearchIndex() {
    if (searchIndex) return Promise.resolve(searchIndex);
    if (searchLoading) return searchLoading;
    searchLoading = fetch("assets/search-index.json")
      .then((r) => (r.ok ? r.json() : []))
      .then((data) => {
        searchIndex = Array.isArray(data) ? data : [];
        return searchIndex;
      })
      .catch(() => {
        searchIndex = [];
        return searchIndex;
      });
    return searchLoading;
  }

  function escapeHtml(s) {
    return s
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function highlightMatch(text, terms) {
    let out = escapeHtml(text);
    for (const term of terms) {
      if (!term) continue;
      const escaped = term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
      out = out.replace(new RegExp(`(${escaped})`, "gi"), "<mark>$1</mark>");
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
    const items = searchIndex || [];
    const scored = [];

    for (const page of items) {
      const titleLow = page.title.toLowerCase();
      const textLow = page.text.toLowerCase();

      // Score page-level match
      let score = 0;
      if (terms.every((t) => titleLow.includes(t) || textLow.includes(t))) {
        for (const t of terms) {
          if (titleLow.includes(t)) score += 20;
          if (textLow.includes(t)) score += 4;
        }
        // Build snippet around first matching term
        const idx = textLow.indexOf(terms[0]);
        const start = Math.max(0, idx - 45);
        const snippet =
          (start > 0 ? "…" : "") +
          page.text.slice(start, start + 130).trim() +
          (start + 130 < page.text.length ? "…" : "");

        scored.push({
          href: page.href,
          title: page.title,
          group: page.group,
          snippet,
          score,
        });
      }

      // Score heading-level matches
      for (const h of page.headings || []) {
        const hLow = h.text.toLowerCase();
        if (terms.every((t) => hLow.includes(t) || titleLow.includes(t))) {
          let hScore = 10;
          for (const t of terms) {
            if (hLow.includes(t)) hScore += 14;
          }
          scored.push({
            href: `${page.href}#${h.id}`,
            title: h.text,
            group: page.title,
            snippet: page.description || "",
            score: hScore,
          });
        }
      }
    }

    scored.sort((a, b) => b.score - a.score);
    const top = scored.slice(0, 10);
    selectedIdx = -1;

    if (top.length === 0) {
      searchResults.innerHTML = `<div class="search-empty">No results for "${escapeHtml(query)}"</div>`;
      searchResults.classList.add("open");
      return;
    }

    searchResults.innerHTML = top
      .map(
        (item) => `
      <a class="search-result-item" href="${escapeHtml(item.href)}">
        <div class="search-result-title">
          <span>${highlightMatch(item.title, terms)}</span>
          <span class="search-result-group">${escapeHtml(item.group)}</span>
        </div>
        ${item.snippet ? `<div class="search-result-snippet">${highlightMatch(item.snippet, terms)}</div>` : ""}
      </a>`
      )
      .join("");
    searchResults.classList.add("open");
  }

  if (searchInput && searchResults) {
    searchInput.addEventListener("focus", () => {
      loadSearchIndex().then(() => {
        if (searchInput.value.trim()) runSearch(searchInput.value);
      });
    });

    searchInput.addEventListener("input", () => {
      loadSearchIndex().then(() => runSearch(searchInput.value));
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
        links.forEach((el, i) => el.classList.toggle("selected", i === selectedIdx));
        links[selectedIdx].scrollIntoView({ block: "nearest" });
      } else if (e.key === "ArrowUp") {
        e.preventDefault();
        selectedIdx = (selectedIdx - 1 + links.length) % links.length;
        links.forEach((el, i) => el.classList.toggle("selected", i === selectedIdx));
        links[selectedIdx].scrollIntoView({ block: "nearest" });
      } else if (e.key === "Enter" && selectedIdx >= 0) {
        e.preventDefault();
        window.location.href = links[selectedIdx].getAttribute("href");
      }
    });

    document.addEventListener("click", (e) => {
      if (
        !searchResults.contains(e.target) &&
        e.target !== searchInput
      ) {
        searchResults.classList.remove("open");
      }
    });
  }

  // Global "/" hotkey focuses search; Escape closes mobile drawer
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

  // 5. ScrollSpy for Right "On This Page" TOC
  const tocLinks = Array.from(document.querySelectorAll(".toc-link"));
  if (tocLinks.length > 0) {
    const headings = tocLinks
      .map((link) => {
        const id = (link.getAttribute("href") || "").replace(/^#/, "");
        return { link, el: document.getElementById(id) };
      })
      .filter((x) => x.el);

    let ticking = false;
    function updateToc() {
      const y = window.scrollY + 90;
      let active = headings[0];
      for (const h of headings) {
        if (h.el.offsetTop <= y) active = h;
      }
      for (const h of headings) {
        h.link.classList.toggle("active", h === active);
      }
      ticking = false;
    }

    window.addEventListener(
      "scroll",
      () => {
        if (!ticking) {
          requestAnimationFrame(updateToc);
          ticking = true;
        }
      },
      { passive: true }
    );
    updateToc();
  }
})();
