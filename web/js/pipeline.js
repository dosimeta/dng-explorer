// Tab 5: Step-by-Step Pure-Julia Conversion Pipeline, Split-Screen Comparison, Timings, RGB Histogram & Export

import { apiPost, debounce, escapeHtml, formatBytes, showToast, STAGE_COLORS } from "./utils.js";
import { drawRgbHistogram } from "./histogram.js";

const pipeState = {
  initialized: false,
  getCurrentFile: () => null,
  fileId: null,
  calib: null,
  previews: [],

  // Parameters
  stage: "final",
  demosaic: "malvar",
  wbMode: "as_shot",
  wbGains: [1.0, 1.0, 1.0],
  exposureEv: 0.0,
  applyBaselineExposure: true,
  applyCrop: true,
  colorSpace: "srgb",
  toneCurve: "srgb",
  previewMaxDim: 1400,

  // Compare state
  compareMode: "none", // "none" | "libraw" | "embedded"
  splitPct: 50,
  librawCacheKey: null,
  librawDataUrl: null,

  // Render state
  renderToken: 0,
  lastHistogram: null,
  histScale: "linear",
};

function updateSplitPosition(pct) {
  pipeState.splitPct = Math.max(0, Math.min(100, pct));
  const overlay = document.getElementById("pipe-compare-overlay");
  const divider = document.getElementById("pipe-compare-divider");
  if (!overlay || !divider) return;
  const rightInset = (100 - pipeState.splitPct).toFixed(2);
  overlay.style.clipPath = `inset(0 ${rightInset}% 0 0)`;
  divider.style.left = `${pipeState.splitPct.toFixed(2)}%`;
}

function updateCompareVisibility() {
  const active = pipeState.compareMode !== "none";
  const overlay = document.getElementById("pipe-compare-overlay");
  const divider = document.getElementById("pipe-compare-divider");
  const lblLeft = document.getElementById("pipe-label-left");
  const lblRight = document.getElementById("pipe-label-right");

  overlay.classList.toggle("hidden", !active);
  divider.classList.toggle("hidden", !active);
  lblLeft.classList.toggle("hidden", !active);
  lblRight.classList.toggle("hidden", !active);

  if (pipeState.compareMode === "libraw") {
    lblLeft.textContent = "LibRaw Reference";
    lblRight.textContent = `Pure-Julia (${pipeState.demosaic})`;
  } else if (pipeState.compareMode === "embedded") {
    lblLeft.textContent = "Embedded Camera JPEG";
    lblRight.textContent = `Pure-Julia (${pipeState.demosaic})`;
  }

  updateSplitPosition(pipeState.splitPct);
}

function pickBestEmbeddedPreview(previews) {
  if (!Array.isArray(previews) || previews.length === 0) return null;
  let best = previews[0];
  for (const p of previews) {
    if ((p.width || 0) * (p.height || 0) > (best.width || 0) * (best.height || 0)) {
      best = p;
    }
  }
  return best;
}

function loadOrientedImageUrl(url, orientation) {
  if (!orientation || orientation <= 1 || orientation > 8) {
    return Promise.resolve(url);
  }
  return new Promise((resolve) => {
    const img = new Image();
    img.onload = () => {
      const iw = img.naturalWidth;
      const ih = img.naturalHeight;
      if (!iw || !ih) {
        resolve(url);
        return;
      }
      const swap = orientation >= 5 && orientation <= 8;
      const maxDim = 1600;
      const scale = Math.min(1, maxDim / Math.max(iw, ih));
      const dw = Math.max(1, Math.round(iw * scale));
      const dh = Math.max(1, Math.round(ih * scale));
      const canvas = document.createElement("canvas");
      canvas.width = swap ? dh : dw;
      canvas.height = swap ? dw : dh;
      const ctx = canvas.getContext("2d");
      switch (orientation) {
        case 2: ctx.transform(-1, 0, 0, 1, dw, 0); break;
        case 3: ctx.transform(-1, 0, 0, -1, dw, dh); break;
        case 4: ctx.transform(1, 0, 0, -1, 0, dh); break;
        case 5: ctx.transform(0, 1, 1, 0, 0, 0); break;
        case 6: ctx.transform(0, 1, -1, 0, dh, 0); break;
        case 7: ctx.transform(0, -1, -1, 0, dh, dw); break;
        case 8: ctx.transform(0, -1, 1, 0, 0, dw); break;
      }
      ctx.drawImage(img, 0, 0, dw, dh);
      resolve(canvas.toDataURL("image/jpeg", 0.92));
    };
    img.onerror = () => resolve(url);
    img.src = url;
  });
}

async function ensureComparisonSource() {
  const secImg = document.getElementById("pipe-img-secondary");
  updateCompareVisibility();

  if (pipeState.compareMode === "none" || !pipeState.fileId) {
    return;
  }

  if (pipeState.compareMode === "embedded") {
    const best = pickBestEmbeddedPreview(pipeState.previews);
    if (!best) {
      showToast("This DNG has no embedded preview image to compare against.", "info");
      return;
    }
    const orient = pipeState.calib?.orientation || 1;
    const cacheKey = `${pipeState.fileId}::${best.ifd_path}::${orient}`;
    if (pipeState.embeddedCacheKey === cacheKey && pipeState.embeddedDataUrl) {
      secImg.src = pipeState.embeddedDataUrl;
    } else {
      const orientedSrc = await loadOrientedImageUrl(best.image_url, orient);
      if (pipeState.compareMode !== "embedded") return;
      pipeState.embeddedCacheKey = cacheKey;
      pipeState.embeddedDataUrl = orientedSrc;
      secImg.src = orientedSrc;
    }
    if (!best.is_full_size) {
      showToast(`Comparing against largest embedded preview (${best.width}×${best.height})`, "info", 2800);
    }
    return;
  }

  if (pipeState.compareMode === "libraw") {
    const cacheKey = `${pipeState.fileId}::${pipeState.previewMaxDim}`;
    if (pipeState.librawCacheKey === cacheKey && pipeState.librawDataUrl) {
      secImg.src = pipeState.librawDataUrl;
      return;
    }

    const badge = document.getElementById("pipe-loading-badge");
    badge.textContent = "Rendering LibRaw reference…";
    badge.classList.remove("hidden");

    try {
      const data = await apiPost("/api/dng/pipeline/render", {
        file: pipeState.fileId,
        engine: "libraw",
        stage: "final",
        preview_max_dim: pipeState.previewMaxDim,
      });
      pipeState.librawCacheKey = cacheKey;
      pipeState.librawDataUrl = data.image_data_url;
      secImg.src = data.image_data_url;
    } catch (err) {
      showToast(`LibRaw reference failed: ${err.message}`, "error");
    } finally {
      badge.classList.add("hidden");
    }
  }
}

function renderTimings(timings, totalMs) {
  const track = document.getElementById("pipe-timing-bar");
  const legend = document.getElementById("pipe-timing-legend");
  const totalEl = document.getElementById("pipe-total-ms");

  totalEl.textContent = `${Number(totalMs || 0).toFixed(1)} ms`;
  const items = Array.isArray(timings) ? timings : [];
  const sum = items.reduce((acc, t) => acc + Math.max(0, Number(t.ms) || 0), 0) || 1;

  track.innerHTML = items
    .map((t, i) => {
      const pct = Math.max(2, ((Number(t.ms) || 0) / sum) * 100);
      const color = STAGE_COLORS[i % STAGE_COLORS.length];
      return `<div class="timing-bar-seg" style="width:${pct.toFixed(2)}%;background:${color}" title="${escapeHtml(t.stage)}: ${Number(t.ms || 0).toFixed(1)} ms"></div>`;
    })
    .join("");

  legend.innerHTML = items
    .map((t, i) => {
      const color = STAGE_COLORS[i % STAGE_COLORS.length];
      return `
        <span class="legend-item">
          <span class="legend-swatch" style="background:${color}"></span>
          <span>${escapeHtml(t.stage)}:</span>
          <strong class="mono">${Number(t.ms || 0).toFixed(1)} ms</strong>
        </span>`;
    })
    .join("");
}

function redrawOutputHistogram() {
  if (!pipeState.lastHistogram) return;
  const canvas = document.getElementById("pipe-hist-canvas");
  drawRgbHistogram(canvas, pipeState.lastHistogram, { scale: pipeState.histScale });
}

function buildRenderPayload(overrides = {}) {
  return {
    file: pipeState.fileId,
    engine: "julia",
    stage: pipeState.stage,
    demosaic: pipeState.demosaic,
    wb_mode: pipeState.wbMode,
    wb_gains: pipeState.wbGains,
    exposure_ev: pipeState.exposureEv,
    apply_baseline_exposure: pipeState.applyBaselineExposure,
    color_space: pipeState.colorSpace,
    tone_curve: pipeState.toneCurve,
    apply_crop: pipeState.applyCrop,
    preview_max_dim: pipeState.previewMaxDim,
    ...overrides,
  };
}

async function renderPipeline() {
  if (!pipeState.fileId) return;
  const token = ++pipeState.renderToken;
  const badge = document.getElementById("pipe-loading-badge");
  badge.textContent = `Running Julia (${pipeState.stage} · ${pipeState.demosaic})…`;
  badge.classList.remove("hidden");

  try {
    const data = await apiPost("/api/dng/pipeline/render", buildRenderPayload());
    if (token !== pipeState.renderToken) return;

    const primaryImg = document.getElementById("pipe-img-primary");
    primaryImg.src = data.image_data_url;
    document.getElementById("pipe-res-badge").textContent = `${data.width} × ${data.height}`;

    renderTimings(data.timings, data.total_ms);
    pipeState.lastHistogram = data.histogram;
    redrawOutputHistogram();
    updateCompareVisibility();
  } catch (err) {
    if (token === pipeState.renderToken) {
      showToast(`Pipeline render error: ${err.message}`, "error", 5000);
    }
  } finally {
    if (token === pipeState.renderToken) {
      badge.classList.add("hidden");
    }
  }
}

const scheduleRender = debounce(renderPipeline, 140);

function syncControlsFromState() {
  document.querySelectorAll("#pipeline-stepper .step-btn").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.stage === pipeState.stage);
  });
  document.getElementById("pipe-demosaic").value = pipeState.demosaic;
  document.getElementById("pipe-wb-mode").value = pipeState.wbMode;
  document.getElementById("pipe-custom-wb-box").classList.toggle("hidden", pipeState.wbMode !== "custom");
  document.getElementById("pipe-wb-r").value = String(pipeState.wbGains[0]);
  document.getElementById("pipe-wb-b").value = String(pipeState.wbGains[2]);
  document.getElementById("pipe-wb-r-val").textContent = Number(pipeState.wbGains[0]).toFixed(2);
  document.getElementById("pipe-wb-b-val").textContent = Number(pipeState.wbGains[2]).toFixed(2);
  document.getElementById("pipe-ev").value = String(pipeState.exposureEv);
  document.getElementById("pipe-ev-val").textContent = `${pipeState.exposureEv >= 0 ? "+" : ""}${Number(pipeState.exposureEv).toFixed(2)} EV`;
  document.getElementById("pipe-baseline-ev").checked = pipeState.applyBaselineExposure;
  document.getElementById("pipe-apply-crop").checked = pipeState.applyCrop;
  document.getElementById("pipe-colorspace").value = pipeState.colorSpace;
  document.getElementById("pipe-tone").value = pipeState.toneCurve;
  document.getElementById("pipe-preview-dim").value = String(pipeState.previewMaxDim);
  document.getElementById("pipe-compare-mode").value = pipeState.compareMode;
}

function wireSplitDrag() {
  const inner = document.getElementById("pipe-compare-inner");
  const divider = document.getElementById("pipe-compare-divider");
  let dragging = false;

  const updateFromClientX = (clientX) => {
    const rect = inner.getBoundingClientRect();
    if (rect.width <= 0) return;
    const pct = ((clientX - rect.left) / rect.width) * 100;
    updateSplitPosition(pct);
  };

  divider.addEventListener("mousedown", (e) => {
    e.preventDefault();
    dragging = true;
  });

  inner.addEventListener("mousedown", (e) => {
    if (pipeState.compareMode === "none") return;
    dragging = true;
    updateFromClientX(e.clientX);
  });

  window.addEventListener("mousemove", (e) => {
    if (!dragging) return;
    updateFromClientX(e.clientX);
  });

  window.addEventListener("mouseup", () => {
    dragging = false;
  });

  divider.addEventListener(
    "touchstart",
    (e) => {
      e.preventDefault();
      dragging = true;
    },
    { passive: false }
  );

  window.addEventListener(
    "touchmove",
    (e) => {
      if (!dragging || !e.touches.length) return;
      updateFromClientX(e.touches[0].clientX);
    },
    { passive: true }
  );

  window.addEventListener("touchend", () => {
    dragging = false;
  });
}

function wireExportModal() {
  const fmtSelect = document.getElementById("export-format");
  const bitsSelect = document.getElementById("export-bits");
  const bitsField = document.getElementById("export-bits-field");
  const qualityField = document.getElementById("export-quality-field");
  const qualityRange = document.getElementById("export-quality");
  const qualityVal = document.getElementById("export-quality-val");

  const updateFormatFields = () => {
    const fmt = fmtSelect.value;
    if (fmt === "jpeg") {
      bitsField.classList.add("hidden");
      qualityField.classList.remove("hidden");
      bitsSelect.value = "8";
    } else if (fmt === "tiff") {
      bitsField.classList.remove("hidden");
      qualityField.classList.add("hidden");
      bitsSelect.value = "16";
    } else {
      bitsField.classList.remove("hidden");
      qualityField.classList.add("hidden");
    }
  };

  fmtSelect.addEventListener("change", updateFormatFields);
  qualityRange.addEventListener("input", () => {
    qualityVal.textContent = qualityRange.value;
  });
  updateFormatFields();

  document.getElementById("btn-open-export").addEventListener("click", () => {
    document.getElementById("export-result-box").classList.add("hidden");
    document.getElementById("export-error-box").classList.add("hidden");
    document.getElementById("modal-export").classList.remove("hidden");
  });

  document.getElementById("form-export").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fid = pipeState.getCurrentFile();
    if (!fid) return;

    const btn = document.getElementById("btn-run-export");
    const resBox = document.getElementById("export-result-box");
    const errBox = document.getElementById("export-error-box");
    resBox.classList.add("hidden");
    errBox.classList.add("hidden");

    btn.disabled = true;
    const origText = btn.textContent;
    btn.textContent = "Exporting full resolution…";

    try {
      const payload = buildRenderPayload({
        file: fid,
        engine: document.getElementById("export-engine").value,
        format: fmtSelect.value,
        bit_depth: Number(bitsSelect.value) || 8,
        jpeg_quality: Number(qualityRange.value) || 92,
        out_path: document.getElementById("export-out-path").value.trim(),
        preview_max_dim: 0,
      });

      const data = await apiPost("/api/dng/export", payload);
      resBox.innerHTML = `
        <strong>Export succeeded!</strong><br/>
        Path: <span class="mono">${escapeHtml(data.out_path)}</span><br/>
        Dimensions: <span class="mono">${data.width} × ${data.height}</span> ·
        Format: <span class="mono">${escapeHtml(data.format).toUpperCase()} (${data.bit_depth}-bit)</span> ·
        Size: <span class="mono">${formatBytes(data.file_size)}</span> ·
        Time: <span class="mono">${Number(data.total_ms || 0).toFixed(0)} ms</span>
      `;
      resBox.classList.remove("hidden");
      showToast(`Exported ${formatBytes(data.file_size)} ${data.format.toUpperCase()}`, "success");
    } catch (err) {
      errBox.textContent = err.message;
      errBox.classList.remove("hidden");
      showToast(`Export failed: ${err.message}`, "error", 5000);
    } finally {
      btn.disabled = false;
      btn.textContent = origText;
    }
  });
}

export function initPipelineTab({ getCurrentFile }) {
  if (pipeState.initialized) return;
  pipeState.initialized = true;
  pipeState.getCurrentFile = getCurrentFile;

  // Stage stepper
  document.querySelectorAll("#pipeline-stepper .step-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      pipeState.stage = btn.dataset.stage;
      syncControlsFromState();
      renderPipeline();
    });
  });

  document.getElementById("pipe-demosaic").addEventListener("change", (e) => {
    pipeState.demosaic = e.target.value;
    renderPipeline();
  });

  document.getElementById("pipe-wb-mode").addEventListener("change", (e) => {
    pipeState.wbMode = e.target.value;
    document.getElementById("pipe-custom-wb-box").classList.toggle("hidden", pipeState.wbMode !== "custom");
    renderPipeline();
  });

  document.getElementById("pipe-wb-r").addEventListener("input", (e) => {
    pipeState.wbGains[0] = Number(e.target.value);
    document.getElementById("pipe-wb-r-val").textContent = pipeState.wbGains[0].toFixed(2);
    scheduleRender();
  });

  document.getElementById("pipe-wb-b").addEventListener("input", (e) => {
    pipeState.wbGains[2] = Number(e.target.value);
    document.getElementById("pipe-wb-b-val").textContent = pipeState.wbGains[2].toFixed(2);
    scheduleRender();
  });

  document.getElementById("pipe-ev").addEventListener("input", (e) => {
    pipeState.exposureEv = Number(e.target.value);
    document.getElementById("pipe-ev-val").textContent = `${pipeState.exposureEv >= 0 ? "+" : ""}${pipeState.exposureEv.toFixed(2)} EV`;
    scheduleRender();
  });

  document.getElementById("pipe-baseline-ev").addEventListener("change", (e) => {
    pipeState.applyBaselineExposure = e.target.checked;
    renderPipeline();
  });

  document.getElementById("pipe-apply-crop").addEventListener("change", (e) => {
    pipeState.applyCrop = e.target.checked;
    renderPipeline();
  });

  document.getElementById("pipe-colorspace").addEventListener("change", (e) => {
    pipeState.colorSpace = e.target.value;
    renderPipeline();
  });

  document.getElementById("pipe-tone").addEventListener("change", (e) => {
    pipeState.toneCurve = e.target.value;
    renderPipeline();
  });

  document.getElementById("pipe-preview-dim").addEventListener("change", (e) => {
    pipeState.previewMaxDim = Number(e.target.value) || 1400;
    renderPipeline();
    if (pipeState.compareMode === "libraw") {
      ensureComparisonSource();
    }
  });

  document.getElementById("pipe-compare-mode").addEventListener("change", (e) => {
    pipeState.compareMode = e.target.value;
    ensureComparisonSource();
  });

  document.getElementById("btn-pipeline-reset").addEventListener("click", () => {
    const gains = pipeState.calib?.wb_gains || [1.0, 1.0, 1.0];
    pipeState.stage = "final";
    pipeState.demosaic = "malvar";
    pipeState.wbMode = "as_shot";
    pipeState.wbGains = [Number(gains[0]) || 1.0, 1.0, Number(gains[2]) || 1.0];
    pipeState.exposureEv = 0.0;
    pipeState.applyBaselineExposure = true;
    pipeState.applyCrop = true;
    pipeState.colorSpace = "srgb";
    pipeState.toneCurve = "srgb";
    syncControlsFromState();
    renderPipeline();
  });

  document.querySelectorAll("#pipe-hist-scale .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#pipe-hist-scale .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      pipeState.histScale = btn.dataset.scale;
      redrawOutputHistogram();
    });
  });

  window.addEventListener("resize", debounce(redrawOutputHistogram, 150));

  wireSplitDrag();
  wireExportModal();
}

export async function loadPipelineTab(fileId, calib, previews) {
  const isNewFile = pipeState.fileId !== fileId;
  pipeState.fileId = fileId;
  pipeState.calib = calib;
  pipeState.previews = previews || [];

  if (isNewFile) {
    pipeState.librawCacheKey = null;
    pipeState.librawDataUrl = null;
    const gains = calib?.wb_gains || [1.0, 1.0, 1.0];
    pipeState.wbGains = [
      Math.max(0.4, Math.min(3.5, Number(gains[0]) || 1.0)),
      1.0,
      Math.max(0.4, Math.min(3.5, Number(gains[2]) || 1.0)),
    ];
    syncControlsFromState();
  }

  await renderPipeline();
  if (pipeState.compareMode !== "none") {
    await ensureComparisonSource();
  }
}
