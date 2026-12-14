// Shared formatting, API fetch helpers, and visual constants for DngExplorer.jl

export const CATEGORY_COLORS = {
  header: "#e04f3e",
  ifd: "#f59e0b",
  tag_data: "#eab308",
  xmp: "#a78bfa",
  makernote: "#f472b6",
  opcode: "#2dd4bf",
  c2pa: "#818cf8",
  preview_data: "#38bdf8",
  raw_data: "#34d399",
  padding: "#4b5563",
};

export const CATEGORY_LABELS = {
  header: "TIFF Header",
  ifd: "IFD Tables",
  tag_data: "Tag Data",
  xmp: "XMP XML",
  makernote: "MakerNote",
  opcode: "Opcodes",
  c2pa: "C2PA",
  preview_data: "Previews",
  raw_data: "Raw CFA",
  padding: "Padding",
};

export const CATEGORY_ORDER = [
  "header",
  "ifd",
  "tag_data",
  "xmp",
  "makernote",
  "opcode",
  "c2pa",
  "preview_data",
  "raw_data",
  "padding",
];

export const STAGE_COLORS = [
  "#38bdf8",
  "#a78bfa",
  "#e04f3e",
  "#f59e0b",
  "#34d399",
  "#f472b6",
];

export async function apiGet(url) {
  const res = await fetch(url, { headers: { Accept: "application/json" } });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || `HTTP ${res.status} on ${url}`);
  }
  return data;
}

export async function apiPost(url, payload) {
  const res = await fetch(url, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json",
    },
    body: JSON.stringify(payload),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || `HTTP ${res.status} on ${url}`);
  }
  return data;
}

export function formatBytes(bytes) {
  if (bytes == null || !Number.isFinite(bytes)) return "—";
  const b = Number(bytes);
  if (b >= 1024 ** 3) return `${(b / 1024 ** 3).toFixed(2)} GB`;
  if (b >= 1024 ** 2) return `${(b / 1024 ** 2).toFixed(2)} MB`;
  if (b >= 1024) return `${(b / 1024).toFixed(1)} KB`;
  return `${b} B`;
}

export function formatHex(offset, width = 8) {
  if (offset == null || !Number.isFinite(Number(offset))) return "—";
  return "0x" + Math.max(0, Math.floor(Number(offset))).toString(16).toUpperCase().padStart(width, "0");
}

export function formatNumber(n, digits = 0) {
  if (n == null || !Number.isFinite(Number(n))) return "—";
  return Number(n).toLocaleString(undefined, {
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  });
}

export function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function debounce(fn, ms = 180) {
  let timer = null;
  return (...args) => {
    clearTimeout(timer);
    timer = setTimeout(() => fn(...args), ms);
  };
}

export function showToast(message, type = "info", durationMs = 3400) {
  const container = document.getElementById("toast-container");
  if (!container) return;
  const el = document.createElement("div");
  el.className = `toast ${type}`;
  el.textContent = message;
  container.appendChild(el);
  setTimeout(() => {
    el.style.opacity = "0";
    el.style.transition = "opacity 0.25s";
    setTimeout(() => el.remove(), 260);
  }, durationMs);
}
