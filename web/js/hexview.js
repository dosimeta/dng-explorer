// Interactive Hex + ASCII Inspector for Tab 1

import { apiGet, escapeHtml, formatBytes, formatHex, showToast } from "./utils.js";

let hexState = {
  fileId: null,
  offset: 0,
  length: 512,
  fileSize: 0,
  label: "",
  getCurrentFile: () => null,
};

function parseOffsetInput(raw) {
  const s = String(raw || "").trim();
  if (!s) return 0;
  if (/^0x[0-9a-f]+$/i.test(s)) return parseInt(s, 16);
  const n = Number(s);
  return Number.isFinite(n) && n >= 0 ? Math.floor(n) : 0;
}

export async function loadHexSlice(fileId, offset = 0, length = 512, label = "") {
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

  hexState.fileId = fileId;
  hexState.offset = cleanOffset;
  hexState.length = cleanLength;
  hexState.label = label || "";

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
    labelEl.textContent = `${label ? label + " · " : ""}${formatHex(data.offset)} – ${formatHex(endByte)} (${data.length} B / ${formatBytes(data.file_size)})`;

    const lines = data.lines || [];
    if (lines.length === 0) {
      bodyEl.innerHTML = `<div class="loading-inline">End of file reached at ${formatHex(data.offset)}.</div>`;
      return;
    }

    bodyEl.innerHTML = lines
      .map((line, i) => {
        const hl = i === 0 ? "highlight-line" : "";
        return `
          <div class="hex-line ${hl}">
            <span class="hex-addr">${formatHex(line.offset)}</span>
            <span class="hex-bytes">${escapeHtml(line.hex)}</span>
            <span class="hex-ascii">${escapeHtml(line.ascii)}</span>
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
    loadHexSlice(fid, off, len, "Manual Jump");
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
    loadHexSlice(fid, hexState.offset, Number(lenSelect.value) || 512, hexState.label);
  });

  prevBtn.addEventListener("click", () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    const step = Number(lenSelect.value) || 512;
    const nextOff = Math.max(0, hexState.offset - step);
    loadHexSlice(fid, nextOff, step, "");
  });

  nextBtn.addEventListener("click", () => {
    const fid = hexState.getCurrentFile();
    if (!fid) return;
    const step = Number(lenSelect.value) || 512;
    const maxOff = Math.max(0, (hexState.fileSize || 0) - 16);
    const nextOff = Math.min(maxOff, hexState.offset + step);
    loadHexSlice(fid, nextOff, step, "");
  });
}
