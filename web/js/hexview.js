// Interactive Hex + ASCII Inspector for Tab 1 (with exact byte-range highlighting)

import { apiGet, escapeHtml, formatBytes, formatHex, showToast } from "./utils.js";

let hexState = {
  fileId: null,
  offset: 0,
  length: 512,
  fileSize: 0,
  label: "",
  highlightRange: null, // { start: number, end: number } (0-based, half-open [start, end))
  getCurrentFile: () => null,
};

function parseOffsetInput(raw) {
  const s = String(raw || "").trim();
  if (!s) return 0;
  if (/^0x[0-9a-f]+$/i.test(s)) return parseInt(s, 16);
  const n = Number(s);
  return Number.isFinite(n) && n >= 0 ? Math.floor(n) : 0;
}

function normalizeHighlightRange(range) {
  if (!range || !Number.isFinite(range.start) || !Number.isFinite(range.end)) {
    return null;
  }
  const start = Math.max(0, Math.floor(range.start));
  const end = Math.max(start, Math.floor(range.end));
  return end > start ? { start, end } : null;
}

function renderHexLineCells(line, highlightRange) {
  const tokens = line.hex ? line.hex.split(" ") : [];
  const ascii = line.ascii || "";
  const n = tokens.length;

  if (!highlightRange || n === 0) {
    return {
      hexHtml: escapeHtml(line.hex || ""),
      asciiHtml: escapeHtml(ascii),
    };
  }

  const lineStart = Number(line.offset) || 0;
  const hlStartIdx = Math.max(0, Math.min(n, highlightRange.start - lineStart));
  const hlEndIdx = Math.max(hlStartIdx, Math.min(n, highlightRange.end - lineStart));

  if (hlEndIdx <= hlStartIdx) {
    return {
      hexHtml: escapeHtml(line.hex || ""),
      asciiHtml: escapeHtml(ascii),
    };
  }

  // Build hex column with a single highlight span covering exact byte indices [hlStartIdx, hlEndIdx)
  let hexHtml = "";
  if (hlStartIdx > 0) {
    hexHtml += `${escapeHtml(tokens.slice(0, hlStartIdx).join(" "))} `;
  }
  hexHtml += `<span class="hex-hl">${escapeHtml(tokens.slice(hlStartIdx, hlEndIdx).join(" "))}</span>`;
  if (hlEndIdx < n) {
    hexHtml += ` ${escapeHtml(tokens.slice(hlEndIdx).join(" "))}`;
  }

  // Build ASCII column with a single highlight span covering the exact same byte indices
  const ascPre = ascii.slice(0, hlStartIdx);
  const ascMid = ascii.slice(hlStartIdx, hlEndIdx);
  const ascPost = ascii.slice(hlEndIdx);
  const asciiHtml =
    `${escapeHtml(ascPre)}` +
    `<span class="hex-hl">${escapeHtml(ascMid)}</span>` +
    `${escapeHtml(ascPost)}`;

  return { hexHtml, asciiHtml };
}

export async function loadHexSlice(
  fileId,
  offset = 0,
  length = 512,
  label = "",
  highlightRange = undefined
) {
  const bodyEl = document.getElementById("hex-view-body");
  const labelEl = document.getElementById("hex-selection-label");
  const offsetInput = document.getElementById("hex-offset-input");
  const lenSelect = document.getElementById("hex-length-select");

  if (!fileId) {
    bodyEl.innerHTML = `<div class="loading-inline">No file loaded.</div>`;
    return;
  }

  const cleanOffset = Math.max(0, Math.floor(Number(offset) || 0));
  const cleanLength = Math.max(16, Math.min(65536, Math.floor(Number(length) || 512)));

  const isNewFile = hexState.fileId !== fileId;
  hexState.fileId = fileId;
  hexState.offset = cleanOffset;
  hexState.length = cleanLength;
  hexState.label = label || "";

  if (highlightRange !== undefined) {
    hexState.highlightRange = normalizeHighlightRange(highlightRange);
  } else if (isNewFile) {
    hexState.highlightRange = null;
  }

  offsetInput.value = formatHex(cleanOffset, 1);
  if ([256, 512, 1024, 2048].includes(cleanLength)) {
    lenSelect.value = String(cleanLength);
  }

  bodyEl.innerHTML = `<div class="loading-inline">Reading ${formatBytes(cleanLength)} at ${formatHex(cleanOffset)}…</div>`;

  try {
    const url = `/api/dng/hex?file=${encodeURIComponent(fileId)}&offset=${cleanOffset}&length=${cleanLength}`;
    const data = await apiGet(url);
    hexState.offset = data.offset;
    hexState.fileSize = data.file_size;

    const endByte = data.offset + data.length;
    const hr = hexState.highlightRange;
    if (hr) {
      const segLen = hr.end - hr.start;
      labelEl.textContent =
        `${label ? label + " · " : ""}${formatHex(hr.start)} – ${formatHex(hr.end)} (${formatBytes(segLen)} selected · window ${formatHex(data.offset)}–${formatHex(endByte)})`;
    } else {
      labelEl.textContent =
        `${label ? label + " · " : ""}${formatHex(data.offset)} – ${formatHex(endByte)} (${data.length} B / ${formatBytes(data.file_size)})`;
    }

    const lines = data.lines || [];
    if (lines.length === 0) {
      bodyEl.innerHTML = `<div class="loading-inline">End of file reached at ${formatHex(data.offset)}.</div>`;
      return;
    }

    bodyEl.innerHTML = lines
      .map((line) => {
        const { hexHtml, asciiHtml } = renderHexLineCells(line, hr);
        return `
          <div class="hex-line">
            <span class="hex-addr">${formatHex(line.offset)}</span>
            <span class="hex-bytes">${hexHtml}</span>
            <span class="hex-ascii">${asciiHtml}</span>
          </div>`;
      })
      .join("");
    bodyEl.scrollTop = 0;
  } catch (err) {
    bodyEl.innerHTML = `<div class="inline-error">${escapeHtml(err.message)}</div>`;
    showToast(`Hex read failed: ${err.message}`, "error");
  }
}

export function initHexViewer({ getCurrentFile }) {
  hexState.getCurrentFile = getCurrentFile;

  const offsetInput = document.getElementById("hex-offset-input");
  const lenSelect = document.getElementById("hex-length-select");
  const goBtn = document.getElementById("hex-go-btn");
  const prevBtn = document.getElementById("hex-prev-btn");
  const nextBtn = document.getElementById("hex-next-btn");

  const runGo = () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    const off = parseOffsetInput(offsetInput.value);
    const len = Number(lenSelect.value) || 512;
    loadHexSlice(fid, off, len, "Manual Jump", null);
  };

  goBtn.addEventListener("click", runGo);
  offsetInput.addEventListener("keydown", (e) => {
    if (e.key === "Enter") {
      e.preventDefault();
      runGo();
    }
  });

  lenSelect.addEventListener("change", () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    loadHexSlice(fid, hexState.offset, Number(lenSelect.value) || 512, hexState.label, undefined);
  });

  prevBtn.addEventListener("click", () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    const step = Number(lenSelect.value) || 512;
    const nextOff = Math.max(0, hexState.offset - step);
    loadHexSlice(fid, nextOff, step, hexState.label, undefined);
  });

  nextBtn.addEventListener("click", () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    const step = Number(lenSelect.value) || 512;
    const maxOff = Math.max(0, (hexState.fileSize || 0) - 16);
    const nextOff = Math.min(maxOff, hexState.offset + step);
    loadHexSlice(fid, nextOff, step, hexState.label, undefined);
  });
}
