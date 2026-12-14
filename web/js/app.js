// Main Application Coordinator for DngExplorer.jl Web UI

import { apiGet, apiPost, formatBytes, showToast } from "./utils.js";
import { renderOverview } from "./bytemap.js";
import { initHexViewer, loadHexSlice } from "./hexview.js";
import { initIfdExplorer, renderIfdExplorer } from "./ifdtree.js";
import { initCalibrationTab, renderCalibrationTab } from "./calibration.js";
import { initRawViewer, loadRawTab } from "./rawviewer.js";
import { initPipelineTab, loadPipelineTab } from "./pipeline.js";
import { initNoiseTab, loadNoiseTab } from "./noise.js";
import { initC2paTab, loadC2paTab } from "./c2pa.js";

const state = {
  files: [],
  currentFile: null, // file id (rel_path or abs path)
  activeTab: "overview",
  overviewRenderedFile: null,
  cache: new Map(),  // fileId -> { structure, previews, calibration, rawStats }
};

function getFileCache(fileId) {
  if (!state.cache.has(fileId)) {
    state.cache.set(fileId, {});
  }
  return state.cache.get(fileId);
}

// ---------- Cross-tab Navigation Helpers ----------

export function switchTab(tabName, options = {}) {
  state.activeTab = tabName;
  document.querySelectorAll(".tab-btn").forEach((btn) => {
    const active = btn.dataset.tab === tabName;
    btn.classList.toggle("active", active);
    btn.setAttribute("aria-selected", active ? "true" : "false");
  });
  document.querySelectorAll(".tab-panel").forEach((panel) => {
    panel.classList.toggle("active", panel.dataset.panel === tabName);
  });
  if (state.currentFile && !options.skipLoad) {
    return ensureTabLoaded(tabName, state.currentFile);
  }
  return Promise.resolve();
}

export async function jumpToHex(offset, length = 512, label = "", highlightRange = null) {
  if (!state.currentFile) return;
  const fileId = state.currentFile;
  const wasOverview = state.activeTab === "overview";
  if (!wasOverview) {
    switchTab("overview", { skipLoad: true });
    if (state.overviewRenderedFile !== fileId) {
      await ensureTabLoaded("overview", fileId, { skipDefaultHex: true });
    }
  }
  if (state.currentFile !== fileId) return;
  await loadHexSlice(fileId, offset, length, label, highlightRange);
  const card = document.getElementById("hex-inspector-card");
  if (card) {
    card.scrollIntoView({ behavior: "smooth", block: "nearest" });
  }
}

export function openLightbox(imageUrl, caption, downloadName) {
  const modal = document.getElementById("modal-lightbox");
  const img = document.getElementById("lightbox-img");
  const cap = document.getElementById("lightbox-caption");
  const dl = document.getElementById("lightbox-download");
  img.src = imageUrl;
  cap.textContent = caption;
  dl.href = imageUrl;
  dl.setAttribute("download", downloadName || "preview.jpg");
  modal.classList.remove("hidden");
}

// ---------- Data Loading ----------

async function fetchStructure(fileId) {
  const c = getFileCache(fileId);
  if (!c.structure) {
    c.structure = await apiGet(`/api/dng/structure?file=${encodeURIComponent(fileId)}`);
  }
  return c.structure;
}

async function fetchPreviews(fileId) {
  const c = getFileCache(fileId);
  if (!c.previews) {
    c.previews = await apiGet(`/api/dng/previews?file=${encodeURIComponent(fileId)}`);
  }
  return c.previews;
}

async function fetchCalibration(fileId) {
  const c = getFileCache(fileId);
  if (!c.calibration) {
    c.calibration = await apiGet(`/api/dng/calibration?file=${encodeURIComponent(fileId)}`);
  }
  return c.calibration;
}

function updateTopbarMeta(doc) {
  const metaEl = document.getElementById("topbar-meta");
  const c2paDot = document.getElementById("tab-c2pa-dot");
  if (!doc) {
    metaEl.innerHTML = `<span class="meta-pill muted">No file loaded</span>`;
    if (c2paDot) c2paDot.classList.add("hidden");
    return;
  }
  const s = doc.summary || {};
  const endianLabel = doc.endian === "big" ? "MM (Big-Endian)" : "II (Little-Endian)";
  const c2paPill = s.has_c2pa
    ? `<button class="meta-pill c2pa-pill" id="topbar-c2pa-pill" type="button" title="C2PA Content Credentials embedded — click to inspect">C2PA ✓</button>`
    : "";
  metaEl.innerHTML = `
    <span class="meta-pill accent">${s.camera_model || "Unknown Camera"}</span>
    <span class="meta-pill mono">${s.raw_width || "?"}×${s.raw_height || "?"} · ${s.cfa_pattern || "?"} · ${s.bits_per_sample || "?"}-bit</span>
    <span class="meta-pill cyan mono">${endianLabel}</span>
    <span class="meta-pill mono">${formatBytes(doc.file_size)}</span>
    ${c2paPill}
  `;
  if (c2paDot) c2paDot.classList.toggle("hidden", !s.has_c2pa);
  const pillBtn = document.getElementById("topbar-c2pa-pill");
  if (pillBtn) {
    pillBtn.addEventListener("click", () => switchTab("c2pa"));
  }
}

async function ensureTabLoaded(tabName, fileId, options = {}) {
  if (!fileId) return;
  try {
    if (tabName === "overview") {
      const doc = await fetchStructure(fileId);
      if (state.currentFile !== fileId) return;
      updateTopbarMeta(doc);
      const isNewOverview = state.overviewRenderedFile !== fileId;
      if (isNewOverview) {
        state.overviewRenderedFile = fileId;
        renderOverview(doc, { onJumpToHex: jumpToHex });
        if (!options.skipDefaultHex) {
          await loadHexSlice(fileId, 0, 512, "TIFF Header", { start: 0, end: 8 });
        }
      }
    } else if (tabName === "ifd") {
      const doc = await fetchStructure(fileId);
      if (state.currentFile !== fileId) return;
      updateTopbarMeta(doc);
      renderIfdExplorer(doc, { onJumpToHex: jumpToHex });
    } else if (tabName === "calibration") {
      const [previewsData, calib] = await Promise.all([
        fetchPreviews(fileId),
        fetchCalibration(fileId),
      ]);
      if (state.currentFile !== fileId) return;
      renderCalibrationTab(fileId, previewsData.previews || [], calib, {
        onOpenLightbox: openLightbox,
      });
    } else if (tabName === "raw") {
      await loadRawTab(fileId, getFileCache(fileId));
    } else if (tabName === "pipeline") {
      const [previewsData, calib] = await Promise.all([
        fetchPreviews(fileId),
        fetchCalibration(fileId),
      ]);
      if (state.currentFile !== fileId) return;
      await loadPipelineTab(fileId, calib, previewsData.previews || []);
    } else if (tabName === "noise") {
      await loadNoiseTab(fileId, getFileCache(fileId));
    } else if (tabName === "c2pa") {
      await loadC2paTab(fileId, getFileCache(fileId), {
        onOpenLightbox: openLightbox,
        onJumpToHex: jumpToHex,
      });
    }
  } catch (err) {
    console.error(err);
    showToast(err.message || "Failed to load DNG data", "error", 5000);
  }
}

async function selectFile(fileId) {
  const emptyEl = document.getElementById("empty-state");
  const panels = document.querySelectorAll(".tab-panel");

  if (!fileId) {
    state.currentFile = null;
    updateTopbarMeta(null);
    emptyEl.classList.remove("hidden");
    panels.forEach((p) => p.classList.add("hidden"));
    return;
  }

  emptyEl.classList.add("hidden");
  panels.forEach((p) => p.classList.remove("hidden"));
  state.currentFile = fileId;

  const selectEl = document.getElementById("file-select");
  if (selectEl && selectEl.value !== fileId) {
    selectEl.value = fileId;
  }

  // Always load structure first so topbar metadata is fresh
  try {
    const doc = await fetchStructure(fileId);
    if (state.currentFile !== fileId) return;
    updateTopbarMeta(doc);
  } catch (err) {
    showToast(err.message, "error", 5000);
    return;
  }

  await ensureTabLoaded(state.activeTab, fileId);
}

async function refreshFileList(preferredId = null) {
  const selectEl = document.getElementById("file-select");
  try {
    const data = await apiGet("/api/files");
    state.files = data.files || [];
    selectEl.innerHTML = "";

    if (state.files.length === 0) {
      const opt = document.createElement("option");
      opt.value = "";
      opt.textContent = "No .DNG files found in workspace — use Open Path…";
      selectEl.appendChild(opt);
      await selectFile(null);
      return;
    }

    for (const f of state.files) {
      const opt = document.createElement("option");
      opt.value = f.id;
      opt.textContent = `${f.rel_path}  (${formatBytes(f.size)})`;
      selectEl.appendChild(opt);
    }

    const nextId =
      preferredId && state.files.some((f) => f.id === preferredId)
        ? preferredId
        : state.currentFile && state.files.some((f) => f.id === state.currentFile)
          ? state.currentFile
          : state.files[0].id;

    selectEl.value = nextId;
    await selectFile(nextId);
  } catch (err) {
    showToast(`Could not load file list: ${err.message}`, "error", 5000);
  }
}

// ---------- Modal Wiring ----------

function setupModals() {
  const openModal = (id) => document.getElementById(id)?.classList.remove("hidden");
  const closeModal = (id) => document.getElementById(id)?.classList.add("hidden");

  document.querySelectorAll("[data-close-modal]").forEach((btn) => {
    btn.addEventListener("click", () => closeModal(btn.dataset.closeModal));
  });

  document.querySelectorAll(".modal-backdrop").forEach((backdrop) => {
    backdrop.addEventListener("click", (e) => {
      if (e.target === backdrop) backdrop.classList.add("hidden");
    });
  });

  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      document.querySelectorAll(".modal-backdrop").forEach((m) => m.classList.add("hidden"));
    }
  });

  const openPathModal = () => {
    document.getElementById("open-path-error").classList.add("hidden");
    openModal("modal-open-path");
    const inp = document.getElementById("input-open-path");
    inp.focus();
    inp.select();
  };

  document.getElementById("btn-open-path").addEventListener("click", openPathModal);
  document.getElementById("btn-empty-open").addEventListener("click", openPathModal);

  document.getElementById("form-open-path").addEventListener("submit", async (e) => {
    e.preventDefault();
    const inp = document.getElementById("input-open-path");
    const errEl = document.getElementById("open-path-error");
    errEl.classList.add("hidden");
    const pathVal = inp.value.trim();
    if (!pathVal) return;

    try {
      const opened = await apiPost("/api/open", { path: pathVal });
      closeModal("modal-open-path");
      inp.value = "";
      showToast(`Opened ${opened.name}`, "success");
      await refreshFileList(opened.id);
    } catch (err) {
      errEl.textContent = err.message;
      errEl.classList.remove("hidden");
    }
  });
}

// ---------- Bootstrap ----------

function init() {
  document.querySelectorAll(".tab-btn").forEach((btn) => {
    btn.addEventListener("click", () => switchTab(btn.dataset.tab));
  });

  document.getElementById("file-select").addEventListener("change", (e) => {
    selectFile(e.target.value);
  });

  document.getElementById("btn-refresh-files").addEventListener("click", () => {
    state.cache.clear();
    state.overviewRenderedFile = null;
    refreshFileList();
    showToast("Rescanned workspace DNG files", "info", 2000);
  });

  setupModals();
  initHexViewer({ getCurrentFile: () => state.currentFile });
  initIfdExplorer();
  initCalibrationTab();
  initRawViewer();
  initPipelineTab({ getCurrentFile: () => state.currentFile });
  initNoiseTab();
  initC2paTab();

  refreshFileList();
}

document.addEventListener("DOMContentLoaded", init);
