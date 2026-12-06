// Tab 2: Expandable Hierarchical IFD & Tag Explorer + Syntax-Highlighted XMP XML Viewer

import { escapeHtml, formatBytes, formatHex, showToast } from "./utils.js";

let currentDoc = null;
let callbacks = {};
let initialized = false;

function flattenIfds(nodes, depth = 0, out = []) {
  for (const n of nodes || []) {
    out.push({ node: n, depth });
    flattenIfds(n.children, depth + 1, out);
  }
  return out;
}

function highlightXml(xmlStr) {
  const escaped = escapeHtml(xmlStr);
  return escaped
    .replace(/(&lt;!--[\s\S]*?--&gt;)/g, `<span class="xml-comment">$1</span>`)
    .replace(
      /(&lt;\/?)([\w:.-]+)([\s\S]*?)(\/?&gt;)/g,
      (_, open, tagName, attrs, close) => {
        const styledAttrs = attrs.replace(
          /([\w:.-]+)=(&quot;[^&]*&quot;)/g,
          `<span class="xml-attr">$1</span>=<span class="xml-val">$2</span>`
        );
        return `<span class="xml-tag">${open}${tagName}</span>${styledAttrs}<span class="xml-tag">${close}</span>`;
      }
    );
}

function renderSidebarNav(flatNodes) {
  const nav = document.getElementById("ifd-nav-tree");
  nav.innerHTML = flatNodes
    .map(({ node, depth }) => {
      const pad = 8 + depth * 14;
      const safeId = `ifd-card-${node.path.replace(/[^a-zA-Z0-9_-]/g, "_")}`;
      return `
        <div class="ifd-nav-item" style="padding-left:${pad}px" data-target="${safeId}">
          <span class="mono" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${escapeHtml(node.path)}</span>
          <span class="count-badge">${(node.tags || []).length}</span>
        </div>`;
    })
    .join("");

  nav.querySelectorAll(".ifd-nav-item").forEach((item) => {
    item.addEventListener("click", () => {
      nav.querySelectorAll(".ifd-nav-item").forEach((el) => el.classList.remove("active"));
      item.classList.add("active");
      const target = document.getElementById(item.dataset.target);
      if (target) {
        target.classList.remove("collapsed");
        target.scrollIntoView({ behavior: "smooth", block: "start" });
      }
    });
  });
}

function renderIfdCards() {
  if (!currentDoc) return;
  const container = document.getElementById("ifd-nodes-container");
  const query = document.getElementById("ifd-tag-search").value.trim().toLowerCase();
  const flatNodes = flattenIfds(currentDoc.ifds || []);

  renderSidebarNav(flatNodes);

  let totalMatches = 0;
  const htmlParts = [];

  for (const { node, depth } of flatNodes) {
    const tags = node.tags || [];
    const matchedTags = query
      ? tags.filter((t) => {
          const hay = `${t.name} ${t.id} ${t.id_hex} ${t.type_name} ${t.display_value} ${node.path}`.toLowerCase();
          return hay.includes(query);
        })
      : tags;

    if (query && matchedTags.length === 0) continue;
    totalMatches += matchedTags.length;

    const safeId = `ifd-card-${node.path.replace(/[^a-zA-Z0-9_-]/g, "_")}`;
    const roleCls = `role-${node.role || "other"}`;

    const rowsHtml = matchedTags
      .map(
        (t) => `
        <tr>
          <td class="mono muted-sm">${escapeHtml(t.id_hex || formatHex(t.id, 4))} <span class="muted">(${t.id})</span></td>
          <td><strong>${escapeHtml(t.name)}</strong></td>
          <td class="mono muted-sm">${escapeHtml(t.type_name)} [${t.count}]</td>
          <td>
            <button class="offset-link" data-offset="${t.value_offset}" data-len="${Math.max(256, Math.min(t.byte_length || 256, 1024))}" data-hl-len="${t.byte_length || 0}" data-label="${escapeHtml(node.path + " · " + t.name)}" title="Jump to value offset in Hex Viewer">
              ${formatHex(t.value_offset)}
            </button>
          </td>
          <td class="mono tag-val-cell">${escapeHtml(t.display_value)}</td>
        </tr>`
      )
      .join("");

    htmlParts.push(`
      <article class="ifd-node-card" id="${safeId}" style="margin-left:${Math.min(depth * 12, 36)}px">
        <div class="ifd-node-header">
          <div class="ifd-node-left">
            <span class="caret">▼</span>
            <strong class="mono">${escapeHtml(node.path)}</strong>
            <span class="role-pill ${roleCls}">${escapeHtml(node.role || "other")}</span>
            <span class="count-badge">${matchedTags.length}${query ? ` / ${tags.length}` : ""} tags</span>
          </div>
          <div class="btn-group" style="align-items:center;gap:10px">
            <span class="mono muted-sm">${formatBytes(node.byte_length)}</span>
            <button class="offset-link" data-offset="${node.offset}" data-len="${Math.max(256, Math.min(node.byte_length || 256, 1024))}" data-hl-len="${node.byte_length || 0}" data-label="${escapeHtml(node.path + " Table")}" title="Inspect IFD table bytes in Hex Viewer">
              @ ${formatHex(node.offset)}
            </button>
          </div>
        </div>
        <div class="ifd-node-body">
          <table class="data-table">
            <thead>
              <tr>
                <th style="width:125px">Tag ID</th>
                <th style="width:210px">Name</th>
                <th style="width:115px">Type [Count]</th>
                <th style="width:105px">Value Offset</th>
                <th>Decoded Value</th>
              </tr>
            </thead>
            <tbody>
              ${rowsHtml || `<tr><td colspan="5" class="loading-inline">No tags in this IFD.</td></tr>`}
            </tbody>
          </table>
        </div>
      </article>`);
  }

  if (htmlParts.length === 0) {
    container.innerHTML = `<div class="panel-card loading-inline">No IFD tags match "${escapeHtml(query)}".</div>`;
    return;
  }

  container.innerHTML = htmlParts.join("");

  container.querySelectorAll(".ifd-node-header").forEach((hdr) => {
    hdr.addEventListener("click", (e) => {
      if (e.target.closest(".offset-link")) return;
      hdr.closest(".ifd-node-card").classList.toggle("collapsed");
    });
  });

  container.querySelectorAll(".offset-link").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const off = Number(btn.dataset.offset);
      const len = Number(btn.dataset.len) || 256;
      const hlLen = Number(btn.dataset.hlLen) || 0;
      const lbl = btn.dataset.label || "";
      const highlightRange = hlLen > 0 ? { start: off, end: off + hlLen } : null;
      if (callbacks.onJumpToHex) callbacks.onJumpToHex(off, len, lbl, highlightRange);
    });
  });
}

function renderXmp(doc) {
  const badge = document.getElementById("xmp-badge");
  const info = document.getElementById("xmp-meta-info");
  const code = document.getElementById("xmp-code-view");

  if (!doc.xmp_xml) {
    badge.textContent = "None";
    info.textContent = "No embedded XMP packet found in this DNG file.";
    code.textContent = "<!-- No XMP XML packet present -->";
    return;
  }

  const len = doc.xmp_xml.length;
  badge.textContent = formatBytes(len);
  info.textContent = `${len.toLocaleString()} characters embedded in Tag 700 (XMLPacket)`;
  code.innerHTML = highlightXml(doc.xmp_xml);
}

export function initIfdExplorer() {
  if (initialized) return;
  initialized = true;

  document.getElementById("ifd-tag-search").addEventListener("input", renderIfdCards);

  document.getElementById("btn-ifd-expand-all").addEventListener("click", () => {
    document.querySelectorAll("#ifd-nodes-container .ifd-node-card").forEach((c) => c.classList.remove("collapsed"));
  });

  document.getElementById("btn-ifd-collapse-all").addEventListener("click", () => {
    document.querySelectorAll("#ifd-nodes-container .ifd-node-card").forEach((c) => c.classList.add("collapsed"));
  });

  document.querySelectorAll("#ifd-view-toggle .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#ifd-view-toggle .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      const mode = btn.dataset.mode;
      document.getElementById("ifd-tags-view").classList.toggle("hidden", mode !== "tags");
      document.getElementById("ifd-xmp-view").classList.toggle("hidden", mode !== "xmp");
    });
  });

  document.getElementById("btn-copy-xmp").addEventListener("click", async () => {
    if (!currentDoc?.xmp_xml) {
      showToast("No XMP XML to copy", "info");
      return;
    }
    try {
      await navigator.clipboard.writeText(currentDoc.xmp_xml);
      showToast("XMP XML copied to clipboard", "success");
    } catch {
      showToast("Clipboard permission denied", "error");
    }
  });
}

export function renderIfdExplorer(doc, cbs = {}) {
  currentDoc = doc;
  callbacks = cbs;
  renderIfdCards();
  renderXmp(doc);
}
