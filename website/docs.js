const GITHUB_BASE = "https://github.com/sectasy0/zcached";
const GITHUB_BLOB = `${GITHUB_BASE}/blob/master/`;

const documents = [
  { id: "readme", title: "Overview", section: "Start", path: "../README.md" },
  { id: "installation", title: "Installation", section: "Start", path: "../docs/installation.md" },
  { id: "user-guide", title: "User guide", section: "Start", path: "../docs/user_guide.md" },
  { id: "operations", title: "Operations", section: "Operate", path: "../docs/operations.md" },
  { id: "platforms", title: "Platforms", section: "Operate", path: "../docs/platforms.md" },
  { id: "compatibility", title: "Compatibility", section: "Operate", path: "../docs/compatibility.md" },
  { id: "migration", title: "Migration", section: "Operate", path: "../docs/migration.md" },
  { id: "client", title: "Client API", section: "Develop", path: "../docs/internals/client.md" },
  { id: "protocol", title: "Wire protocol", section: "Develop", path: "../docs/internals/protocol.md" },
  { id: "types", title: "Data types", section: "Develop", path: "../docs/internals/types.md" },
  { id: "server-api", title: "Server API", section: "Develop", path: "../docs/server_api.md" },
  { id: "commands", title: "Commands", section: "Develop", path: "../docs/internals/commands.md" },
  { id: "network-architecture", title: "Network architecture", section: "Internals", path: "../docs/internals/network_architecture.md" },
  { id: "persistence-formats", title: "Persistence formats", section: "Internals", path: "../docs/internals/persistence_formats.md" },
  { id: "contributing", title: "Contributing", section: "Project", path: "../docs/contributing.md" },
  { id: "benchmarking", title: "Benchmarking", section: "Project", path: "../docs/benchmarking.md" },
  { id: "roadmap", title: "Roadmap", section: "Project", path: "../docs/roadmap.md" },
  { id: "release-history", title: "Release history", section: "Project", path: "../docs/release_history.md" },
  { id: "changelog", title: "Changelog", section: "Project", path: "../CHANGELOG.md" },
];

const state = {
  sourceCache: new Map(),
  searchIndex: null,
  selectedResult: 0,
  results: [],
  activeDocument: null,
  tocObserver: null,
  mermaidReady: false,
  mermaidRender: 0,
};

const navigation = document.querySelector("#docs-navigation");
const article = document.querySelector("#document-content");
const breadcrumb = document.querySelector("#document-breadcrumb");
const toc = document.querySelector("#document-toc");
const pagination = document.querySelector("#document-pagination");
const sourceLink = document.querySelector("#source-link");
const sidebar = document.querySelector("#docs-sidebar");
const menuButton = document.querySelector(".docs-menu-button");
const backdrop = document.querySelector(".docs-backdrop");
const searchDialog = document.querySelector("#docs-search-dialog");
const searchInput = document.querySelector("#docs-search-input");
const searchResults = document.querySelector("#docs-search-results");
const searchMeta = document.querySelector("#search-meta");
const toast = document.querySelector("#docs-toast");

function escapeHtml(value) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function slugify(value) {
  return value
    .toLowerCase()
    .replace(/<[^>]+>/g, "")
    .replace(/[`*_~]/g, "")
    .replace(/[^\p{L}\p{N}\s-]/gu, "")
    .trim()
    .replace(/\s+/g, "-")
    .replace(/-+/g, "-") || "section";
}

function stripMarkdown(value) {
  return value
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/`([^`]+)`/g, "$1")
    .replace(/!\[([^\]]*)\]\([^)]+\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[*_~>#|]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function repositoryPath(path) {
  const normalized = new URL(path, "https://zcached.invalid/website/docs.html").pathname
    .replace(/^\//, "");
  return normalized;
}

function linkedDocument(path, currentPath) {
  const resolved = new URL(path, `https://zcached.invalid/${repositoryPath(currentPath)}`).pathname;
  return documents.find((document) => {
    const candidate = new URL(document.path, "https://zcached.invalid/website/docs.html").pathname;
    return candidate === resolved;
  });
}

function inlineMarkdown(source, currentPath) {
  const codeTokens = [];
  let value = escapeHtml(source).replace(/`([^`]+)`/g, (_, code) => {
    const index = codeTokens.push(`<code class="docs-inline-code">${code}</code>`) - 1;
    return `\u0000${index}\u0000`;
  });

  value = value.replace(/!\[([^\]]*)\]\(([^)\s]+)(?:\s+&quot;([^&]*)&quot;)?\)/g, (_, alt, href, title) => {
    const sourceUrl = /^https?:\/\//.test(href) ? href : new URL(href, new URL(currentPath, location.href)).href;
    return `<img src="${sourceUrl}" alt="${alt}"${title ? ` title="${title}"` : ""} loading="lazy">`;
  });

  value = value.replace(/\[([^\]]+)\]\(([^)\s]+)(?:\s+&quot;([^&]*)&quot;)?\)/g, (_, label, href, title) => {
    let target = href;
    let attributes = title ? ` title="${title}"` : "";
    if (/^https?:\/\//.test(href)) {
      attributes += ' target="_blank" rel="noreferrer"';
    } else if (href.startsWith("#")) {
      target = href;
    } else {
      const targetDocument = /\.md(?:#.*)?$/i.test(href)
        ? linkedDocument(href.replace(/#.*$/, ""), currentPath)
        : null;
      if (targetDocument) {
        target = `?doc=${targetDocument.id}${href.includes("#") ? href.slice(href.indexOf("#")) : ""}`;
      } else {
        const filePath = repositoryPath(new URL(href, `https://zcached.invalid/${repositoryPath(currentPath)}`).pathname);
        target = `${GITHUB_BLOB}${filePath}`;
        attributes += ' target="_blank" rel="noreferrer"';
      }
    }
    return `<a href="${target}"${attributes}>${label}</a>`;
  });

  value = value
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/__([^_]+)__/g, "<strong>$1</strong>")
    .replace(/~~([^~]+)~~/g, "<del>$1</del>")
    .replace(/(^|[^\w])\*([^*\n]+)\*/g, "$1<em>$2</em>")
    .replace(/(^|[^\w])_([^_\n]+)_/g, "$1<em>$2</em>");

  return value.replace(/\u0000(\d+)\u0000/g, (_, index) => codeTokens[Number(index)]);
}

function renderTable(lines, currentPath) {
  const splitCells = (line) => {
    const value = line.trim().replace(/^\||\|$/g, "");
    const cells = [];
    let cell = "";
    let escaped = false;
    for (const character of value) {
      if (character === "|" && !escaped) {
        cells.push(cell.trim());
        cell = "";
      } else {
        if (character === "\\") escaped = !escaped;
        else escaped = false;
        cell += character;
      }
    }
    cells.push(cell.trim());
    return cells.map((item) => item.replace(/\\\|/g, "|"));
  };
  const cells = (line) => splitCells(line).map((cell) => inlineMarkdown(cell, currentPath));
  const headers = cells(lines[0]);
  const rows = lines.slice(2).map(cells);
  return `<div class="docs-table-wrap"><table><thead><tr>${headers.map((cell) => `<th>${cell}</th>`).join("")}</tr></thead><tbody>${rows.map((row) => `<tr>${row.map((cell) => `<td>${cell}</td>`).join("")}</tr>`).join("")}</tbody></table></div>`;
}

function renderMarkdown(source, currentPath) {
  const lines = source.replace(/\r\n/g, "\n").split("\n");
  const html = [];
  const headings = [];
  const usedSlugs = new Map();
  let paragraph = [];
  let index = 0;

  const flushParagraph = () => {
    if (!paragraph.length) return;
    html.push(`<p>${inlineMarkdown(paragraph.join(" "), currentPath)}</p>`);
    paragraph = [];
  };

  while (index < lines.length) {
    const line = lines[index];

    if (!line.trim()) {
      flushParagraph();
      index += 1;
      continue;
    }

    if (/^<p\b/i.test(line.trim())) {
      flushParagraph();
      index += 1;
      while (index < lines.length && !/<\/p>/i.test(lines[index - 1])) index += 1;
      continue;
    }

    if (/^<img\b/i.test(line.trim())) {
      flushParagraph();
      index += 1;
      continue;
    }

    const fence = line.match(/^```([a-zA-Z0-9_-]*)/);
    if (fence) {
      flushParagraph();
      const language = fence[1] || "text";
      const code = [];
      index += 1;
      while (index < lines.length && !lines[index].startsWith("```")) {
        code.push(lines[index]);
        index += 1;
      }
      index += 1;
      if (language.toLowerCase() === "mermaid") {
        html.push(`<figure class="docs-diagram"><div class="docs-diagram-loading">Rendering diagram…</div><pre class="docs-diagram-source">${escapeHtml(code.join("\n"))}</pre><figcaption>Diagram source · <a href="#" class="docs-diagram-toggle">show code</a></figcaption></figure>`);
      } else {
        html.push(`<div class="docs-code-block"><div class="docs-code-header"><span>${escapeHtml(language)}</span><button class="docs-code-copy" type="button">Copy</button></div><pre><code class="language-${escapeHtml(language)}">${escapeHtml(code.join("\n"))}</code></pre></div>`);
      }
      continue;
    }

    const heading = line.match(/^(#{1,6})\s+(.+)$/);
    if (heading) {
      flushParagraph();
      const level = heading[1].length;
      const text = stripMarkdown(heading[2].replace(/\s+#+$/, ""));
      const baseSlug = slugify(text);
      const count = usedSlugs.get(baseSlug) || 0;
      const slug = count ? `${baseSlug}-${count + 1}` : baseSlug;
      usedSlugs.set(baseSlug, count + 1);
      headings.push({ id: slug, text, level });
      html.push(`<h${level} id="${slug}">${inlineMarkdown(heading[2], currentPath)}</h${level}>`);
      index += 1;
      continue;
    }

    if (/^\s*(-{3,}|\*{3,})\s*$/.test(line)) {
      flushParagraph();
      html.push("<hr>");
      index += 1;
      continue;
    }

    if (index + 1 < lines.length && line.includes("|") && /^\s*\|?[\s:|-]+\|[\s:|-]*\s*$/.test(lines[index + 1])) {
      flushParagraph();
      const table = [line];
      index += 1;
      while (index < lines.length && (lines[index].includes("|") || /^\s*\|/.test(lines[index]))) {
        table.push(lines[index]);
        index += 1;
      }
      html.push(renderTable(table, currentPath));
      continue;
    }

    if (/^\s*>\s?/.test(line)) {
      flushParagraph();
      const quote = [];
      while (index < lines.length && /^\s*>\s?/.test(lines[index])) {
        quote.push(lines[index].replace(/^\s*>\s?/, ""));
        index += 1;
      }
      html.push(`<blockquote><p>${inlineMarkdown(quote.join(" "), currentPath)}</p></blockquote>`);
      continue;
    }

    const unordered = line.match(/^\s*[-+*]\s+(.+)$/);
    const ordered = line.match(/^\s*\d+\.\s+(.+)$/);
    if (unordered || ordered) {
      flushParagraph();
      const tag = ordered ? "ol" : "ul";
      const items = [];
      const pattern = ordered ? /^\s*\d+\.\s+(.+)$/ : /^\s*[-+*]\s+(.+)$/;
      while (index < lines.length) {
        const match = lines[index].match(pattern);
        if (!match) break;
        const itemLines = [match[1]];
        index += 1;
        while (index < lines.length && /^\s{2,}\S/.test(lines[index])) {
          itemLines.push(lines[index].trim());
          index += 1;
        }
        items.push(`<li>${inlineMarkdown(itemLines.join(" "), currentPath)}</li>`);
      }
      html.push(`<${tag}>${items.join("")}</${tag}>`);
      continue;
    }

    paragraph.push(line.trim());
    index += 1;
  }

  flushParagraph();
  return { html: html.join("\n"), headings };
}

function renderNavigation() {
  const sections = [...new Set(documents.map((document) => document.section))];
  navigation.innerHTML = sections.map((section) => {
    const links = documents
      .filter((document) => document.section === section)
      .map((document) => `<a class="docs-nav-link" href="?doc=${document.id}" data-doc="${document.id}">${document.title}</a>`)
      .join("");
    return `<div class="docs-nav-section"><p>${section}</p>${links}</div>`;
  }).join("");
}

function currentDocument() {
  const id = new URLSearchParams(location.search).get("doc") || "readme";
  return documents.find((document) => document.id === id) || documents[0];
}

async function fetchDocument(document) {
  if (state.sourceCache.has(document.id)) return state.sourceCache.get(document.id);
  const urls = [
    document.path,
    `https://raw.githubusercontent.com/sectasy0/zcached/main/${repositoryPath(document.path)}`,
  ];
  let lastError;
  for (const url of urls) {
    try {
      const response = await fetch(url, { cache: "no-cache" });
      if (!response.ok) throw new Error(`Unable to load ${document.title}`);
      const source = await response.text();
      state.sourceCache.set(document.id, source);
      return source;
    } catch (error) {
      lastError = error;
    }
  }
  throw lastError;
}

function setSourceLink(document) {
  const path = repositoryPath(document.path);
  sourceLink.href = `${GITHUB_BLOB}${path}`;
  sourceLink.textContent = "View source ↗";
}

function renderBreadcrumb(document) {
  breadcrumb.innerHTML = `<a href="?doc=readme">Docs</a><svg viewBox="0 0 12 12" aria-hidden="true"><path d="m4 2 4 4-4 4"/></svg><span>${document.section}</span><svg viewBox="0 0 12 12" aria-hidden="true"><path d="m4 2 4 4-4 4"/></svg><span>${document.title}</span>`;
}

function renderToc(headings) {
  toc.innerHTML = headings
    .filter((heading) => heading.level <= 3)
    .map((heading) => `<a class="docs-toc-link" data-level="${heading.level}" href="#${heading.id}">${heading.text}</a>`)
    .join("");
  observeHeadings();
}

function renderPagination(document) {
  const index = documents.indexOf(document);
  const previous = documents[index - 1];
  const next = documents[index + 1];
  pagination.innerHTML = [
    previous
      ? `<a class="docs-page-link" href="?doc=${previous.id}"><span>Previous</span><b>← ${previous.title}</b></a>`
      : "<span></span>",
    next
      ? `<a class="docs-page-link" href="?doc=${next.id}"><span>Next</span><b>${next.title} →</b></a>`
      : "<span></span>",
  ].join("");
}

function observeHeadings() {
  state.tocObserver?.disconnect();
  const links = [...toc.querySelectorAll("a")];
  if (!links.length) return;
  const headings = links
    .map((link) => document.getElementById(link.hash.slice(1)))
    .filter(Boolean);
  state.tocObserver = new IntersectionObserver((entries) => {
    const visible = entries
      .filter((entry) => entry.isIntersecting)
      .sort((left, right) => left.boundingClientRect.top - right.boundingClientRect.top)[0];
    if (!visible) return;
    links.forEach((link) => link.classList.toggle("is-active", link.hash === `#${visible.target.id}`));
  }, { rootMargin: "-100px 0px -70% 0px", threshold: 0 });
  headings.forEach((heading) => state.tocObserver.observe(heading));
}

async function loadDocument({ focus = false } = {}) {
  const documentEntry = currentDocument();
  state.activeDocument = documentEntry;
  document.title = `${documentEntry.title} — zcached docs`;
  navigation.querySelectorAll("[data-doc]").forEach((link) => {
    if (link.dataset.doc === documentEntry.id) link.setAttribute("aria-current", "page");
    else link.removeAttribute("aria-current");
  });
  renderBreadcrumb(documentEntry);
  setSourceLink(documentEntry);
  closeMenu();
  article.innerHTML = '<div class="docs-loading" role="status"><span></span><p>Loading documentation…</p></div>';

  try {
    const source = await fetchDocument(documentEntry);
    const rendered = renderMarkdown(source, documentEntry.path);
    const fallbackTitle = rendered.headings.some((heading) => heading.level === 1)
      ? ""
      : `<h1>${escapeHtml(documentEntry.title)}</h1>`;
    article.innerHTML = `${fallbackTitle}${rendered.html}`;
    renderToc(rendered.headings);
    renderPagination(documentEntry);
    article.querySelectorAll(".docs-code-copy").forEach((button) => {
      button.addEventListener("click", async () => {
        await navigator.clipboard.writeText(button.closest(".docs-code-block").querySelector("code").textContent);
        button.textContent = "Copied";
        showToast("Code copied");
        setTimeout(() => { button.textContent = "Copy"; }, 1400);
      });
    });
    highlightCodeBlocks();
    await renderMermaid();
    if (location.hash) {
      requestAnimationFrame(() => document.getElementById(decodeURIComponent(location.hash.slice(1)))?.scrollIntoView());
    } else {
      window.scrollTo({ top: 0, behavior: "instant" });
    }

    function highlightCodeBlocks() {
      if (!window.hljs) return;
      if (!window.hljs.getLanguage("zig")) {
        window.hljs.registerLanguage("zig", () => ({
          keywords: {
            keyword: "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable var volatile while",
            built_in: "std type import",
            literal: "false null true undefined",
          },
          contains: [
            window.hljs.COMMENT("//", "$"),
            window.hljs.QUOTE_STRING_MODE,
            window.hljs.C_NUMBER_MODE,
            { className: "built_in", begin: /@[A-Za-z_][A-Za-z0-9_]*/ },
            { className: "type", begin: /\b(?:u|i)\d+\b|\b(?:bool|void|usize|isize|anyerror|anyopaque)\b/ },
            { className: "symbol", begin: /\b[A-Z][A-Za-z0-9_]*\b/ },
          ],
        }));
      }
      article.querySelectorAll("pre code").forEach((block) => {
        if (!block.closest(".docs-diagram")) {
          const language = [...block.classList].find((name) => name.startsWith("language-"))?.slice(9);
          if (language === "zon") block.classList.replace("language-zon", "language-json");
          if (!language || !window.hljs.getLanguage(language)) block.classList.add("language-plaintext");
          window.hljs.highlightElement(block);
        }
      });
    }

    async function renderMermaid() {
      const diagrams = [...article.querySelectorAll(".docs-diagram")];
      if (!diagrams.length) return;
      if (!window.mermaid) {
        diagrams.forEach((diagram) => {
          diagram.classList.add("is-source");
          diagram.querySelector(".docs-diagram-loading").textContent = "Diagram renderer unavailable · showing source";
          diagram.querySelector(".docs-diagram-toggle").textContent = "source";
        });
        return;
      }
      if (!state.mermaidReady) {
        window.mermaid.initialize({
          startOnLoad: false,
          securityLevel: "strict",
          theme: "base",
          themeVariables: {
            background: "#07100c",
            primaryColor: "#0d1b14",
            primaryTextColor: "#dce9e1",
            primaryBorderColor: "#2a6d50",
            lineColor: "#2de39b",
            secondaryColor: "#10251a",
            tertiaryColor: "#08120d",
            clusterBkg: "#08120d",
            clusterBorder: "#294738",
            mainBkg: "#0d1b14",
            nodeBorder: "#2a6d50",
            fontFamily: "SFMono-Regular, Cascadia Code, Menlo, monospace",
            fontSize: "14px",
          },
          flowchart: {
            curve: "basis",
            htmlLabels: true,
            nodeSpacing: 42,
            rankSpacing: 54,
            padding: 22,
          },
          sequence: {
            actorMargin: 44,
            messageMargin: 36,
            diagramMarginX: 24,
            diagramMarginY: 20,
            useMaxWidth: true,
          },
        });
        state.mermaidReady = true;
      }

      await Promise.all(diagrams.map(async (diagram) => {
        const source = diagram.querySelector(".docs-diagram-source").textContent;
        const renderId = `zcached-diagram-${state.mermaidRender += 1}`;
        try {
          const { svg, bindFunctions } = await window.mermaid.render(renderId, source);
          const loading = diagram.querySelector(".docs-diagram-loading");
          loading.remove();
          const output = document.createElement("div");
          output.className = "docs-diagram-output";
          output.innerHTML = svg;
          diagram.prepend(output);
          bindFunctions?.(output);
        } catch {
          diagram.classList.add("is-source");
          diagram.querySelector(".docs-diagram-loading").textContent = "Diagram could not render · showing source";
          diagram.querySelector(".docs-diagram-toggle").textContent = "source";
        }
      }));

      article.querySelectorAll(".docs-diagram-toggle").forEach((toggle) => {
        toggle.addEventListener("click", (event) => {
          event.preventDefault();
          const diagram = toggle.closest(".docs-diagram");
          const isSource = diagram.classList.toggle("is-source");
          toggle.textContent = isSource ? "hide code" : "show code";
        });
      });
    }
    if (focus) article.focus({ preventScroll: true });
  } catch (error) {
    article.innerHTML = `<div class="docs-error"><h1>Document unavailable</h1><p>${escapeHtml(error.message)}. The source may not be included in this static deployment.</p><a href="${GITHUB_BLOB}${repositoryPath(documentEntry.path)}">Open the source on GitHub ↗</a></div>`;
  }
}

async function buildSearchIndex() {
  if (state.searchIndex) return state.searchIndex;
  searchMeta.textContent = "Indexing repository documentation…";
  const indexed = [];
  for (const document of documents) {
    try {
      const source = await fetchDocument(document);
      const titleMatch = source.match(/^#\s+(.+)$/m);
      indexed.push({
        document,
        source,
        plain: stripMarkdown(source).toLowerCase(),
        headings: [...source.matchAll(/^#{1,4}\s+(.+)$/gm)].map((match) => stripMarkdown(match[1])),
        title: titleMatch ? stripMarkdown(titleMatch[1]) : document.title,
      });
    } catch (error) {
      indexed.push({
        document,
        source: "",
        plain: "",
        headings: [],
        title: document.title,
      });
    }
  }
  state.searchIndex = indexed;
  searchMeta.textContent = `${documents.length} documents indexed.`;
  return indexed;
}

function snippetFor(source, query) {
  const plain = stripMarkdown(source);
  const position = plain.toLowerCase().indexOf(query.toLowerCase());
  if (position < 0) return plain.slice(0, 150);
  const start = Math.max(0, position - 55);
  const end = Math.min(plain.length, position + query.length + 95);
  return `${start ? "…" : ""}${plain.slice(start, end)}${end < plain.length ? "…" : ""}`;
}

function markMatch(value, query) {
  if (!query) return escapeHtml(value);
  const escaped = escapeHtml(value);
  const pattern = query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return escaped.replace(new RegExp(`(${pattern})`, "ig"), "<mark>$1</mark>");
}

function renderSearchResults() {
  const query = searchInput.value.trim();
  if (!query) {
    state.results = documents.slice(0, 7).map((document) => ({ document, score: 1, snippet: "Open document", title: document.title }));
  } else if (!state.searchIndex) {
    searchResults.innerHTML = '<div class="docs-empty"><p>Indexing documentation…</p></div>';
    return;
  } else {
    state.results = state.searchIndex
      .map((entry) => {
        const lower = query.toLowerCase();
        const words = lower.split(/\s+/).filter(Boolean);
        const allWords = words.every((word) => entry.plain.includes(word));
        if (!allWords) return null;
        const titleHit = entry.document.title.toLowerCase().includes(lower) || entry.title.toLowerCase().includes(lower);
        const headingHit = entry.headings.some((heading) => heading.toLowerCase().includes(lower));
        return {
          document: entry.document,
          score: (titleHit ? 10 : 0) + (headingHit ? 5 : 0),
          snippet: snippetFor(entry.source, words[0]),
          title: entry.title,
        };
      })
      .filter(Boolean)
      .sort((left, right) => right.score - left.score)
      .slice(0, 12);
  }

  state.selectedResult = Math.min(state.selectedResult, Math.max(0, state.results.length - 1));
  searchMeta.textContent = query
    ? `${state.results.length} result${state.results.length === 1 ? "" : "s"} for “${query}”`
    : `${documents.length} documents indexed.`;
  searchResults.innerHTML = state.results.length
    ? state.results.map((result, index) => `<button class="docs-search-result${index === state.selectedResult ? " is-selected" : ""}" type="button" data-index="${index}"><b>${markMatch(result.title, query)} · ${result.document.section}</b><span>${markMatch(result.snippet, query)}</span></button>`).join("")
    : '<div class="docs-empty"><h2>No matches</h2><p>Try a command name, subsystem, or shorter phrase.</p></div>';
}

async function openSearch() {
  if (!searchDialog.open) searchDialog.showModal();
  searchInput.focus();
  renderSearchResults();
  await buildSearchIndex();
  renderSearchResults();
}

function closeSearch() {
  if (searchDialog.open) searchDialog.close();
}

function openSelectedResult() {
  const result = state.results[state.selectedResult];
  if (!result) return;
  closeSearch();
  history.pushState(null, "", `?doc=${result.document.id}`);
  loadDocument({ focus: true });
}

function showToast(message) {
  toast.textContent = message;
  toast.classList.add("is-visible");
  window.setTimeout(() => toast.classList.remove("is-visible"), 1600);
}

function openMenu() {
  sidebar.classList.add("is-open");
  backdrop.hidden = false;
  menuButton.setAttribute("aria-expanded", "true");
}

function closeMenu() {
  sidebar.classList.remove("is-open");
  backdrop.hidden = true;
  menuButton.setAttribute("aria-expanded", "false");
}

document.querySelector(".docs-search-trigger").addEventListener("click", openSearch);
searchInput.addEventListener("input", () => {
  state.selectedResult = 0;
  renderSearchResults();
});
searchResults.addEventListener("click", (event) => {
  const button = event.target.closest("[data-index]");
  if (!button) return;
  state.selectedResult = Number(button.dataset.index);
  openSelectedResult();
});
searchDialog.addEventListener("keydown", (event) => {
  if (event.key === "ArrowDown") {
    event.preventDefault();
    state.selectedResult = Math.min(state.selectedResult + 1, state.results.length - 1);
    renderSearchResults();
    searchResults.querySelector(".is-selected")?.scrollIntoView({ block: "nearest" });
  } else if (event.key === "ArrowUp") {
    event.preventDefault();
    state.selectedResult = Math.max(state.selectedResult - 1, 0);
    renderSearchResults();
    searchResults.querySelector(".is-selected")?.scrollIntoView({ block: "nearest" });
  } else if (event.key === "Enter") {
    event.preventDefault();
    openSelectedResult();
  }
});
searchDialog.addEventListener("click", (event) => {
  if (event.target === searchDialog) closeSearch();
});

document.addEventListener("keydown", (event) => {
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
    event.preventDefault();
    openSearch();
  } else if (event.key === "/" && !["INPUT", "TEXTAREA"].includes(document.activeElement.tagName)) {
    event.preventDefault();
    openSearch();
  } else if (event.key === "Escape") {
    closeMenu();
  }
});

menuButton.addEventListener("click", () => sidebar.classList.contains("is-open") ? closeMenu() : openMenu());
backdrop.addEventListener("click", closeMenu);

document.addEventListener("click", (event) => {
  const docLink = event.target.closest("[data-doc]");
  if (docLink) {
    event.preventDefault();
    history.pushState(null, "", `?doc=${docLink.dataset.doc}`);
    loadDocument({ focus: true });
  }

  const localPage = event.target.closest('a[href^="?doc="]');
  if (localPage && !docLink) {
    event.preventDefault();
    history.pushState(null, "", localPage.getAttribute("href"));
    loadDocument({ focus: true });
  }
});

window.addEventListener("popstate", () => loadDocument());
renderNavigation();
loadDocument();
