// Tab 1: Overview Summary Cards, Proportional Byte-Layout Bar & Filterable Segment Table

import {
  CATEGORY_COLORS,
  CATEGORY_LABELS,
  CATEGORY_ORDER,
  escapeHtml,
  formatBytes,
  formatHex,
} from "./utils.js";

let currentDoc = null;
let currentCallbacks = {};
let selectedSpanIndex = -1;
let filterWired = false;

function renderSummaryCards(doc) {
  const container = document.getElementById("overview-summary-cards");
  const s = doc.summary || {};
  const bd = s.byte_breakdown || {};
  const total = Math.max(1, doc.file_size || 1);

  const rawBytes = bd.raw_data || 0;
  const previewBytes = bd.preview_data || 0;
  const metaBytes =
    (bd.header || 0) +
    (bd.ifd || 0) +
    (bd.tag_data || 0) +
    (bd.xmp || 0) +
    (bd.makernote || 0) +
    (bd.opcode || 0) +
    (bd.c2pa || 0);

  const mp = s.raw_width && s.raw_height ? ((s.raw_width * s.raw_height) / 1e6).toFixed(1) : "—";
  const endianStr = doc.endian === "big" ? "Big-Endian (MM)" : "Little-Endian (II)";

  const cards = [
    {
      label: "Camera Model",
      value: s.camera_model || "Unknown",
      sub: `DNG v${s.dng_version || "?"} · Raw IFD: ${doc.raw_ifd_path || "—"}`,
    },
    {
      label: "Sensor Dimensions",
      value: s.raw_width && s.raw_height ? `${s.raw_width} × ${s.raw_height}` : "—",
      sub: s.is_monochrome
        ? `${mp} MP · ${s.bits_per_sample || "?"}-bit · Monochrome (LinearRaw)`
        : `${mp} MP · ${s.bits_per_sample || "?"}-bit · CFA ${s.cfa_pattern || "?"}`,
    },
    {
      label: "Encoding & Endian",
      value: endianStr,
      sub: s.compression || "—",
    },
    {
      label: s.is_monochrome ? "Raw Monochrome Stream" : "Raw CFA Stream",
      value: formatBytes(rawBytes),
      sub: `${((rawBytes / total) * 100).toFixed(1)}% of ${formatBytes(doc.file_size)}`,
    },
    {
      label: "Embedded Previews",
      value: `${formatBytes(previewBytes)} (${s.preview_count ?? 0})`,
      sub: `${((previewBytes / total) * 100).toFixed(1)}% of file`,
    },
    {
      label: "Metadata & Extras",
      value: formatBytes(metaBytes),
      sub: `XMP: ${s.has_xmp ? "Yes" : "No"} · MakerNote: ${s.has_makernote ? "Yes" : "No"} · Opcodes: ${s.opcode_count ?? 0}${s.has_c2pa ? " · C2PA: Yes" : ""}`,
    },
  ];

  container.innerHTML = cards
    .map(
      (c) => `
      <div class="stat-card">
        <div class="stat-card-label">${escapeHtml(c.label)}</div>
        <div class="stat-card-value" title="${escapeHtml(c.value)}">${escapeHtml(c.value)}</div>
        <div class="stat-card-sub" title="${escapeHtml(c.sub)}">${escapeHtml(c.sub)}</div>
      </div>`
    )
    .join("");
}

function renderLegendAndBreakdown(doc) {
  const legendEl = document.getElementById("bytemap-legend");
  const stripEl = document.getElementById("bytemap-breakdown-strip");
  const bd = doc.summary?.byte_breakdown || {};
  const isMono = Boolean(doc.summary?.is_monochrome);
  const total = Math.max(1, doc.file_size || 1);
  const catLabel = (cat) => (cat === "raw_data" && isMono ? "Raw Mono" : CATEGORY_LABELS[cat] || cat);

  const presentCats = CATEGORY_ORDER.filter((cat) => (bd[cat] || 0) > 0);

  legendEl.innerHTML = presentCats
    .map(
      (cat) => `
      <span class="legend-item">
        <span class="legend-swatch" style="background:${CATEGORY_COLORS[cat] || "#666"}"></span>
        <span>${escapeHtml(catLabel(cat))}</span>
      </span>`
    )
    .join("");

  stripEl.innerHTML = presentCats
    .map((cat) => {
      const n = bd[cat] || 0;
      const pct = ((n / total) * 100).toFixed(2);
      return `
        <span class="breakdown-chip">
          <span class="legend-swatch" style="background:${CATEGORY_COLORS[cat] || "#666"}"></span>
          <span>${escapeHtml(catLabel(cat))}:</span>
          <strong>${formatBytes(n)}</strong>
          <span class="muted-sm">(${pct}%)</span>
        </span>`;
    })
    .join("");
}

function renderByteMapBar(doc) {
  const bar = document.getElementById("bytemap-bar");
  const tooltip = document.getElementById("bytemap-tooltip");
  const spans = doc.spans || [];
  const total = Math.max(1, doc.file_size || 1);

  // Merge ultra-tiny adjacent spans of identical category ONLY visually if there are > 400 spans,
  // while keeping exact first-span offset for click-through.
  let visualSpans = spans.map((sp, idx) => ({ ...sp, _idx: idx }));
  if (visualSpans.length > 350) {
    const merged = [];
    for (const sp of visualSpans) {
      const prev = merged[merged.length - 1];
      if (
        prev &&
        prev.category === sp.category &&
        (sp.length / total) < 0.002 &&
        (prev.length / total) < 0.01
      ) {
        prev.length += sp.length;
        prev._count = (prev._count || 1) + 1;
      } else {
        merged.push({ ...sp, _count: 1 });
      }
    }
    visualSpans = merged;
  }

  bar.innerHTML = "";
  const frag = document.createDocumentFragment();

  for (const sp of visualSpans) {
    const pct = (sp.length / total) * 100;
    const seg = document.createElement("div");
    seg.className = "bytemap-seg";
    seg.style.flexGrow = String(Math.max(sp.length, total * 0.0018));
    seg.style.flexBasis = `${Math.max(pct, 0.25)}%`;
    seg.style.background = CATEGORY_COLORS[sp.category] || "#6b7280";
    seg.dataset.spanIdx = String(sp._idx);

    seg.addEventListener("mouseenter", (e) => {
      const rect = bar.getBoundingClientRect();
      const x = Math.min(Math.max(e.clientX - rect.left, 80), rect.width - 80);
      tooltip.style.left = `${x}px`;
      const extra = sp._count > 1 ? ` (${sp._count} spans)` : "";
      tooltip.innerHTML = `<strong>${escapeHtml(sp.label || sp.category)}</strong>${extra} · <span class="mono">${formatHex(sp.offset)}</span> · ${formatBytes(sp.length)} (${pct.toFixed(2)}%)`;
      tooltip.classList.remove("hidden");
    });

    seg.addEventListener("mousemove", (e) => {
      const rect = bar.getBoundingClientRect();
      const x = Math.min(Math.max(e.clientX - rect.left, 80), rect.width - 80);
      tooltip.style.left = `${x}px`;
    });

    seg.addEventListener("click", () => {
      selectSpan(sp._idx, sp);
    });

    frag.appendChild(seg);
  }

  bar.onmouseleave = () => tooltip.classList.add("hidden");
  bar.appendChild(frag);
}

function selectSpan(idx, span) {
  selectedSpanIndex = idx;
  document.querySelectorAll("#segment-table-body tr").forEach((tr) => {
    tr.classList.toggle("active-row", Number(tr.dataset.spanIdx) === idx);
  });
  document.querySelectorAll("#bytemap-bar .bytemap-seg").forEach((seg) => {
    seg.classList.toggle("selected", Number(seg.dataset.spanIdx) === idx);
  });
  if (currentCallbacks.onJumpToHex && span) {
    const fetchLen = Math.min(Math.max(span.length, 256), 1024);
    const lbl = `${span.ifd_path ? span.ifd_path + " · " : ""}${span.label}`;
    const highlightRange = span.length > 0
      ? { start: span.offset, end: span.offset + span.length }
      : null;
    currentCallbacks.onJumpToHex(span.offset, fetchLen, lbl, highlightRange);
  }
}

function renderSegmentTable() {
  if (!currentDoc) return;
  const tbody = document.getElementById("segment-table-body");
  const badge = document.getElementById("segment-count-badge");
  const catFilter = document.getElementById("segment-category-filter").value;
  const query = document.getElementById("segment-search").value.trim().toLowerCase();

  const spans = currentDoc.spans || [];
  const filtered = [];
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (catFilter !== "all" && sp.category !== catFilter) continue;
    if (query) {
      const hay = `${sp.label || ""} ${sp.ifd_path || ""} ${sp.category || ""} ${formatHex(sp.offset)}`.toLowerCase();
      if (!hay.includes(query)) continue;
    }
    filtered.push({ sp, idx: i });
  }

  badge.textContent = `${filtered.length}${filtered.length !== spans.length ? ` / ${spans.length}` : ""}`;

  // Cap DOM rows at 1000 for snappy interaction on files with huge tag counts
  const displayRows = filtered.slice(0, 1000);

  if (displayRows.length === 0) {
    tbody.innerHTML = `<tr><td colspan="4" class="loading-inline">No segments match the current filter.</td></tr>`;
    return;
  }

  tbody.innerHTML = displayRows
    .map(({ sp, idx }) => {
      const color = CATEGORY_COLORS[sp.category] || "#6b7280";
      const activeCls = idx === selectedSpanIndex ? "active-row" : "";
      const ifdPrefix = sp.ifd_path ? `<span class="mono muted-sm">[${escapeHtml(sp.ifd_path)}]</span> ` : "";
      return `
        <tr class="clickable ${activeCls}" data-span-idx="${idx}">
          <td class="mono" style="color:var(--cyan)">${formatHex(sp.offset)}</td>
          <td class="mono">${formatBytes(sp.length)}</td>
          <td>
            <span class="cat-badge">
              <span class="legend-swatch" style="background:${color}"></span>
              ${escapeHtml(CATEGORY_LABELS[sp.category] || sp.category)}
            </span>
          </td>
          <td>${ifdPrefix}${escapeHtml(sp.label || "")}</td>
        </tr>`;
    })
    .join("");

  tbody.querySelectorAll("tr.clickable").forEach((tr) => {
    tr.addEventListener("click", () => {
      const idx = Number(tr.dataset.spanIdx);
      const sp = spans[idx];
      if (sp) selectSpan(idx, sp);
    });
  });
}

function wireFiltersOnce() {
  if (filterWired) return;
  filterWired = true;
  document.getElementById("segment-category-filter").addEventListener("change", renderSegmentTable);
  document.getElementById("segment-search").addEventListener("input", renderSegmentTable);
}

export function renderOverview(doc, callbacks = {}) {
  currentDoc = doc;
  currentCallbacks = callbacks;
  selectedSpanIndex = -1;
  wireFiltersOnce();
  renderSummaryCards(doc);
  renderLegendAndBreakdown(doc);
  renderByteMapBar(doc);
  renderSegmentTable();
}
