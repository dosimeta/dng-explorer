// Tab 5: Step-by-Step Pure-Julia Conversion Pipeline, 1:1–400% Detail Zoom/Pan,
// Algorithm-vs-Algorithm Split-Screen Comparison, Amplified Difference View,
// Navigator Minimap, Timings, Output RGB Histogram & Full-Res Export

import { apiPost, debounce, escapeHtml, formatBytes, showToast, STAGE_COLORS } from "./utils.js";
import { drawRgbHistogram } from "./histogram.js";

const ZOOM_LEVELS = [0, 1, 2, 4]; // 0 = Fit, 1 = 1:1, 2 = 200%, 4 = 400%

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
  applyWarp: false,
  colorSpace: "srgb",
  toneCurve: "srgb",
  previewMaxDim: 1400,

  // Detail zoom & ROI state (upright full-image coordinates)
  zoom: 0, // 0 = Fit, 1 = 1:1, 2 = 200%, 4 = 400%
  fullWidth: 0,
  fullHeight: 0,
  centerX: null,
  centerY: null,
  activeRoi: null, // { x, y, w, h } target/requested ROI when zoom > 0
  renderedRoi: null, // { x, y, w, h } ROI of the pixels currently displayed on screen
  renderedZoom: 0, // zoom level of the pixels currently displayed on screen
  pendingPanX: 0, // current CSS translateX (px) applied relative to renderedRoi
  pendingPanY: 0, // current CSS translateY (px) applied relative to renderedRoi
  isPanning: false, // true while user holds mouse button down during pan drag
  panAdjustHandler: null, // rebases an active pan drag if an in-flight render lands mid-drag
  fitDataUrl: null, // cached Fit preview for minimap

  // Compare & Difference state
  compareMode: "none", // "none" | "julia_bilinear" | "julia_malvar" | "julia_half" | "libraw" | "embedded"
  viewMode: "split",   // "split" | "diff"
  diffGain: 5,
  splitPct: 50,
  lastPrimaryImg: null, // detached, decoded HTMLImageElement for current render
  lastSecondaryImg: null, // detached, decoded HTMLImageElement for current render

  // Embedded JPEG full-res oriented canvas cache
  embeddedCanvasKey: null,
  embeddedCanvas: null,
  embeddedNotifiedFile: null,

  // Render state
  renderToken: 0,
  lastHistogram: null,
  histScale: "linear",
};

function isMonoSensor() {
  return Boolean(pipeState.calib?.is_monochrome);
}

function compareModeLabel(mode) {
  switch (mode) {
    case "julia_rcd": return "Pure-Julia (RCD)";
    case "julia_hamilton_adams": return "Pure-Julia (Hamilton–Adams)";
    case "julia_bilinear": return "Pure-Julia (bilinear)";
    case "julia_malvar": return "Pure-Julia (malvar)";
    case "julia_half": return "Pure-Julia (half 2×2)";
    case "libraw": return isMonoSensor() ? "LibRaw Reference (Mono)" : "LibRaw Reference (AHD)";
    case "embedded": return "Embedded Camera JPEG";
    default: return "";
  }
}

function isJuliaCompare(mode) {
  return (
    mode === "julia_rcd" ||
    mode === "julia_hamilton_adams" ||
    mode === "julia_bilinear" ||
    mode === "julia_malvar" ||
    mode === "julia_half"
  );
}

function juliaCompareDemosaic(mode) {
  if (mode === "julia_rcd") return "rcd";
  if (mode === "julia_hamilton_adams") return "hamilton_adams";
  if (mode === "julia_bilinear") return "bilinear";
  if (mode === "julia_malvar") return "malvar";
  if (mode === "julia_half") return "half";
  return "malvar";
}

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
  const isDiff = active && pipeState.viewMode === "diff";
  const isSplit = active && !isDiff;

  const overlay = document.getElementById("pipe-compare-overlay");
  const divider = document.getElementById("pipe-compare-divider");
  const diffCanvas = document.getElementById("pipe-diff-canvas");
  const lblLeft = document.getElementById("pipe-label-left");
  const lblRight = document.getElementById("pipe-label-right");
  const viewWrap = document.getElementById("pipe-compare-view-wrap");
  const diffGainEl = document.getElementById("pipe-diff-gain");
  const diffStatsEl = document.getElementById("pipe-diff-stats");

  viewWrap.classList.toggle("hidden", !active);
  diffGainEl.classList.toggle("hidden", !isDiff);
  diffStatsEl.classList.toggle("hidden", !isDiff);

  overlay.classList.toggle("hidden", !isSplit);
  divider.classList.toggle("hidden", !isSplit);
  diffCanvas.classList.toggle("hidden", !isDiff);

  lblLeft.classList.toggle("hidden", !active);
  lblRight.classList.toggle("hidden", !isSplit);

  const leftName = compareModeLabel(pipeState.compareMode);
  const rightName = isMonoSensor() ? "Pure-Julia (Monochrome)" : `Pure-Julia (${pipeState.demosaic})`;
  if (isDiff) {
    lblLeft.textContent = `|${leftName} − ${rightName}| × ${pipeState.diffGain}`;
  } else if (isSplit) {
    lblLeft.textContent = leftName;
    lblRight.textContent = rightName;
  }

  document.querySelectorAll("#pipe-view-mode .seg-btn").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.view === pipeState.viewMode);
  });

  updateSplitPosition(pipeState.splitPct);
}

function clearPendingPan() {
  pipeState.pendingPanX = 0;
  pipeState.pendingPanY = 0;
  const inner = document.getElementById("pipe-compare-inner");
  if (inner) {
    inner.style.transform = "";
  }
}

function computePanBounds(roi, zoom) {
  if (!roi || zoom <= 0 || !pipeState.fullWidth || !pipeState.fullHeight) {
    return { minX: 0, maxX: 0, minY: 0, maxY: 0 };
  }
  const maxX = Math.max(0, roi.x * zoom);
  const minX = -Math.max(0, (pipeState.fullWidth - (roi.x + roi.w)) * zoom);
  const maxY = Math.max(0, roi.y * zoom);
  const minY = -Math.max(0, (pipeState.fullHeight - (roi.y + roi.h)) * zoom);
  return { minX, maxX, minY, maxY };
}

function updateZoomUI() {
  document.querySelectorAll("#pipe-zoom-control .seg-btn").forEach((btn) => {
    btn.classList.toggle("active", Number(btn.dataset.zoom) === pipeState.zoom);
  });

  const inner = document.getElementById("pipe-compare-inner");
  const minimap = document.getElementById("pipe-minimap");
  const hud = document.getElementById("pipe-stage-hud");
  const zoomed = pipeState.zoom > 0;
  const renderedZoomed = pipeState.renderedZoom > 0;

  inner.classList.toggle("zoomed", renderedZoomed);
  inner.classList.toggle("pixelated", pipeState.renderedZoom >= 2);
  minimap.classList.toggle("hidden", !zoomed || !pipeState.fitDataUrl);

  if (!zoomed) {
    if (!renderedZoomed) {
      inner.style.width = "";
      inner.style.height = "";
      inner.style.transform = "";
    }
    hud.textContent = "Fit · Click image to inspect 200% detail";
  } else if (pipeState.activeRoi) {
    const r = pipeState.activeRoi;
    const zoomLabel = pipeState.zoom === 1 ? "1:1 (100%)" : `${pipeState.zoom * 100}%`;
    hud.textContent = `${zoomLabel} Native Sensor ROI · (${r.x}, ${r.y}) ${r.w}×${r.h} px · Drag to pan`;
  }
}

function updateMinimap(roiOverride = null) {
  const minimap = document.getElementById("pipe-minimap");
  const img = document.getElementById("pipe-minimap-img");
  const box = document.getElementById("pipe-minimap-box");
  if (!minimap || !img || !box) return;

  if (pipeState.fitDataUrl && img.src !== pipeState.fitDataUrl) {
    img.src = pipeState.fitDataUrl;
  }

  const r = roiOverride || pipeState.activeRoi;
  if (pipeState.zoom <= 0 || !r || !pipeState.fullWidth || !pipeState.fullHeight || !pipeState.fitDataUrl) {
    minimap.classList.add("hidden");
    return;
  }

  minimap.classList.remove("hidden");
  const widthPct = Math.max(4, Math.min(100, (r.w / pipeState.fullWidth) * 100));
  const heightPct = Math.max(4, Math.min(100, (r.h / pipeState.fullHeight) * 100));
  const leftPct = Math.max(0, Math.min(100 - widthPct, (r.x / pipeState.fullWidth) * 100));
  const topPct = Math.max(0, Math.min(100 - heightPct, (r.y / pipeState.fullHeight) * 100));

  box.style.left = `${leftPct.toFixed(2)}%`;
  box.style.top = `${topPct.toFixed(2)}%`;
  box.style.width = `${widthPct.toFixed(2)}%`;
  box.style.height = `${heightPct.toFixed(2)}%`;
}

function computeTargetRoi() {
  if (pipeState.zoom <= 0 || !pipeState.fullWidth || !pipeState.fullHeight) {
    return null;
  }
  const stage = document.getElementById("pipe-compare-stage");
  const rect = stage.getBoundingClientRect();
  const stageW = Math.max(360, Math.floor((rect.width || 840) - 4));
  const stageH = Math.max(360, Math.floor((rect.height || 536) - 4));

  const roiW = Math.min(pipeState.fullWidth, 2048, Math.max(64, Math.round(stageW / pipeState.zoom)));
  const roiH = Math.min(pipeState.fullHeight, 2048, Math.max(64, Math.round(stageH / pipeState.zoom)));

  const cx = Number.isFinite(pipeState.centerX) ? pipeState.centerX : pipeState.fullWidth / 2;
  const cy = Number.isFinite(pipeState.centerY) ? pipeState.centerY : pipeState.fullHeight / 2;

  const x = Math.max(0, Math.min(pipeState.fullWidth - roiW, Math.round(cx - roiW / 2)));
  const y = Math.max(0, Math.min(pipeState.fullHeight - roiH, Math.round(cy - roiH / 2)));

  pipeState.centerX = x + roiW / 2;
  pipeState.centerY = y + roiH / 2;
  return { x, y, w: roiW, h: roiH };
}

function applyZoomedInnerSize(imgW, imgH) {
  const inner = document.getElementById("pipe-compare-inner");
  if (pipeState.renderedZoom > 0 && imgW > 0 && imgH > 0) {
    inner.style.width = `${Math.round(imgW * pipeState.renderedZoom)}px`;
    inner.style.height = `${Math.round(imgH * pipeState.renderedZoom)}px`;
  } else {
    inner.style.width = "";
    inner.style.height = "";
  }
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

function loadOrientedCanvas(url, orientation) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    img.onload = () => {
      const iw = img.naturalWidth;
      const ih = img.naturalHeight;
      if (!iw || !ih) {
        reject(new Error("Empty preview image"));
        return;
      }
      const orient = orientation >= 1 && orientation <= 8 ? orientation : 1;
      const swap = orient >= 5 && orient <= 8;
      const canvas = document.createElement("canvas");
      canvas.width = swap ? ih : iw;
      canvas.height = swap ? iw : ih;
      const ctx = canvas.getContext("2d");
      switch (orient) {
        case 2: ctx.transform(-1, 0, 0, 1, iw, 0); break;
        case 3: ctx.transform(-1, 0, 0, -1, iw, ih); break;
        case 4: ctx.transform(1, 0, 0, -1, 0, ih); break;
        case 5: ctx.transform(0, 1, 1, 0, 0, 0); break;
        case 6: ctx.transform(0, 1, -1, 0, ih, 0); break;
        case 7: ctx.transform(0, -1, -1, 0, ih, iw); break;
        case 8: ctx.transform(0, -1, 1, 0, 0, iw); break;
      }
      ctx.drawImage(img, 0, 0, iw, ih);
      resolve(canvas);
    };
    img.onerror = () => reject(new Error("Failed to load embedded JPEG preview"));
    img.src = url;
  });
}

async function getEmbeddedComparisonDataUrl(roi) {
  const best = pickBestEmbeddedPreview(pipeState.previews);
  if (!best) {
    showToast("This DNG has no embedded preview image to compare against.", "info");
    return null;
  }
  if (!best.is_full_size && pipeState.embeddedNotifiedFile !== pipeState.fileId) {
    pipeState.embeddedNotifiedFile = pipeState.fileId;
    showToast(`Comparing against largest embedded preview (${best.width}×${best.height})`, "info", 2800);
  }

  const orient = pipeState.calib?.orientation || 1;
  const cacheKey = `${pipeState.fileId}::${best.ifd_path}::${orient}`;
  if (pipeState.embeddedCanvasKey !== cacheKey || !pipeState.embeddedCanvas) {
    pipeState.embeddedCanvas = await loadOrientedCanvas(best.image_url, orient);
    pipeState.embeddedCanvasKey = cacheKey;
  }

  const src = pipeState.embeddedCanvas;
  const out = document.createElement("canvas");
  if (roi && pipeState.fullWidth > 0 && pipeState.fullHeight > 0) {
    const sx = (roi.x / pipeState.fullWidth) * src.width;
    const sy = (roi.y / pipeState.fullHeight) * src.height;
    const sw = (roi.w / pipeState.fullWidth) * src.width;
    const sh = (roi.h / pipeState.fullHeight) * src.height;
    out.width = roi.w;
    out.height = roi.h;
    const ctx = out.getContext("2d");
    ctx.imageSmoothingEnabled = true;
    ctx.drawImage(src, sx, sy, sw, sh, 0, 0, roi.w, roi.h);
  } else {
    const maxDim = Math.max(1200, pipeState.previewMaxDim);
    const scale = Math.min(1, maxDim / Math.max(src.width, src.height));
    out.width = Math.max(1, Math.round(src.width * scale));
    out.height = Math.max(1, Math.round(src.height * scale));
    const ctx = out.getContext("2d");
    ctx.drawImage(src, 0, 0, out.width, out.height);
  }
  return out.toDataURL("image/png");
}

function loadImageElement(dataUrl) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    img.onload = () => {
      if (typeof img.decode === "function") {
        img.decode().then(() => resolve(img), () => resolve(img));
      } else {
        resolve(img);
      }
    };
    img.onerror = () => reject(new Error("Image decode error"));
    img.src = dataUrl;
  });
}

function recomputeDiffCanvas(imgA = pipeState.lastPrimaryImg, imgB = pipeState.lastSecondaryImg) {
  const active = pipeState.compareMode !== "none" && pipeState.viewMode === "diff";
  const canvas = document.getElementById("pipe-diff-canvas");
  const statsEl = document.getElementById("pipe-diff-stats");
  if (!active || !canvas) return;

  if (!imgA || !imgB || !imgA.complete || !imgB.complete || !imgA.naturalWidth || !imgA.naturalHeight || !imgB.naturalWidth || !imgB.naturalHeight) {
    const ctxOut = canvas.getContext("2d");
    if (ctxOut && canvas.width > 0 && canvas.height > 0) {
      ctxOut.clearRect(0, 0, canvas.width, canvas.height);
    }
    if (statsEl) {
      statsEl.textContent = "MAE —";
    }
    return;
  }

  const w = imgA.naturalWidth;
  const h = imgA.naturalHeight;
  canvas.width = w;
  canvas.height = h;

  const offA = document.createElement("canvas");
  offA.width = w;
  offA.height = h;
  const ctxA = offA.getContext("2d", { willReadFrequently: true });
  ctxA.drawImage(imgA, 0, 0, w, h);
  const dataA = ctxA.getImageData(0, 0, w, h).data;

  const offB = document.createElement("canvas");
  offB.width = w;
  offB.height = h;
  const ctxB = offB.getContext("2d", { willReadFrequently: true });
  ctxB.drawImage(imgB, 0, 0, w, h);
  const dataB = ctxB.getImageData(0, 0, w, h).data;

  const ctxOut = canvas.getContext("2d");
  const outImg = ctxOut.createImageData(w, h);
  const out = outImg.data;
  const gain = Number(pipeState.diffGain) || 5;

  let sumAbs = 0;
  let sumSq = 0;
  let maxAbs = 0;
  const nPixels = w * h;

  for (let i = 0; i < dataA.length; i += 4) {
    const dr = Math.abs(dataA[i] - dataB[i]);
    const dg = Math.abs(dataA[i + 1] - dataB[i + 1]);
    const db = Math.abs(dataA[i + 2] - dataB[i + 2]);
    sumAbs += dr + dg + db;
    sumSq += dr * dr + dg * dg + db * db;
    if (dr > maxAbs) maxAbs = dr;
    if (dg > maxAbs) maxAbs = dg;
    if (db > maxAbs) maxAbs = db;
    out[i] = Math.min(255, dr * gain);
    out[i + 1] = Math.min(255, dg * gain);
    out[i + 2] = Math.min(255, db * gain);
    out[i + 3] = 255;
  }

  ctxOut.putImageData(outImg, 0, 0);

  const nVals = Math.max(1, nPixels * 3);
  const mae = sumAbs / nVals;
  const rmse = Math.sqrt(sumSq / nVals);
  if (statsEl) {
    statsEl.textContent = `MAE ${mae.toFixed(2)} · RMSE ${rmse.toFixed(2)} · Max Δ ${maxAbs}`;
  }
}

function renderTimings(timings, totalMs) {
  const track = document.getElementById("pipe-timing-bar");
  const legend = document.getElementById("pipe-timing-legend");
  const totalEl = document.getElementById("pipe-total-ms");

  totalEl.textContent = `${Number(totalMs || 0).toFixed(1)} ms`;
  const items = Array.isArray(timings) ? timings : [];
  const sum = Math.max(0.01, items.reduce((acc, t) => acc + (Number(t.ms) || 0), 0));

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
  drawRgbHistogram(canvas, pipeState.lastHistogram, {
    scale: pipeState.histScale,
    isMonochrome: isMonoSensor(),
  });
}

function buildRenderPayload(overrides = {}) {
  const mono = isMonoSensor();
  const payload = {
    file: pipeState.fileId,
    engine: "julia",
    stage: pipeState.stage,
    demosaic: mono ? "none" : pipeState.demosaic,
    wb_mode: mono ? "none" : pipeState.wbMode,
    wb_gains: pipeState.wbGains,
    exposure_ev: pipeState.exposureEv,
    apply_baseline_exposure: pipeState.applyBaselineExposure,
    color_space: mono ? "camera_raw" : pipeState.colorSpace,
    tone_curve: pipeState.toneCurve,
    apply_crop: pipeState.applyCrop,
    apply_warp: Boolean(pipeState.applyWarp && pipeState.calib?.has_warp_opcode),
    preview_max_dim: pipeState.zoom > 0 ? 0 : pipeState.previewMaxDim,
    ...overrides,
  };
  return payload;
}

async function fetchSecondaryDataUrl(roi) {
  const mode = pipeState.compareMode;
  if (mode === "none") return null;

  if (mode === "embedded") {
    return await getEmbeddedComparisonDataUrl(roi);
  }

  if (isJuliaCompare(mode)) {
    const payload = buildRenderPayload({
      engine: "julia",
      demosaic: juliaCompareDemosaic(mode),
      ...(roi ? { roi, preview_max_dim: 0 } : {}),
    });
    const data = await apiPost("/api/dng/pipeline/render", payload);
    return data.image_data_url;
  }

  if (mode === "libraw") {
    const payload = {
      file: pipeState.fileId,
      engine: "libraw",
      stage: "final",
      wb_mode: pipeState.wbMode,
      color_space: pipeState.colorSpace,
      apply_crop: pipeState.applyCrop,
      apply_warp: Boolean(pipeState.applyWarp && pipeState.calib?.has_warp_opcode),
      preview_max_dim: roi ? 0 : pipeState.previewMaxDim,
      ...(roi ? { roi } : {}),
    };
    const data = await apiPost("/api/dng/pipeline/render", payload);
    return data.image_data_url;
  }

  return null;
}

async function renderPipeline() {
  if (!pipeState.fileId) return;
  const token = ++pipeState.renderToken;
  const badge = document.getElementById("pipe-loading-badge");

  const roi = computeTargetRoi();
  pipeState.activeRoi = roi;

  const algoLabel = isMonoSensor() ? "mono" : pipeState.demosaic;
  const modeLabel = roi
    ? `${pipeState.zoom === 1 ? "1:1" : `${pipeState.zoom * 100}%`} ROI · ${algoLabel}`
    : `${pipeState.stage} · ${algoLabel}`;
  badge.textContent =
    pipeState.compareMode !== "none"
      ? `Rendering ${modeLabel} vs ${compareModeLabel(pipeState.compareMode)}…`
      : `Running Julia (${modeLabel})…`;
  badge.classList.remove("hidden");

  try {
    const primaryPayload = buildRenderPayload(roi ? { roi, preview_max_dim: 0 } : {});
    const primaryPromise = apiPost("/api/dng/pipeline/render", primaryPayload);
    const secondaryPromise =
      pipeState.compareMode !== "none"
        ? fetchSecondaryDataUrl(roi).catch((err) => {
            showToast(`Comparison render failed: ${err.message}`, "error", 4500);
            return null;
          })
        : Promise.resolve(null);

    const [primaryData, secondaryUrl] = await Promise.all([primaryPromise, secondaryPromise]);
    if (token !== pipeState.renderToken) return;

    if (primaryData.full_width > 0 && primaryData.full_height > 0) {
      const dimsChanged =
        pipeState.fullWidth !== primaryData.full_width ||
        pipeState.fullHeight !== primaryData.full_height;
      pipeState.fullWidth = primaryData.full_width;
      pipeState.fullHeight = primaryData.full_height;
      if ((dimsChanged && pipeState.zoom === 0) || !Number.isFinite(pipeState.centerX) || !Number.isFinite(pipeState.centerY)) {
        pipeState.centerX = pipeState.fullWidth / 2;
        pipeState.centerY = pipeState.fullHeight / 2;
      }
    }

    if (primaryData.roi) {
      pipeState.activeRoi = primaryData.roi;
      pipeState.centerX = primaryData.roi.x + primaryData.roi.w / 2;
      pipeState.centerY = primaryData.roi.y + primaryData.roi.h / 2;
    } else if (pipeState.zoom === 0) {
      pipeState.activeRoi = null;
      pipeState.fitDataUrl = primaryData.image_data_url;
    }

    // Pre-decode detached Image elements before swapping so split & diff canvas update atomically
    // and recomputeDiffCanvas never reads from a display:none DOM <img>.
    const isDiffAtDecode = pipeState.compareMode !== "none" && pipeState.viewMode === "diff";
    const isSplitAtDecode = pipeState.compareMode !== "none" && !isDiffAtDecode;
    const [loadedPrimary, loadedSecondary, domPrimary, domSecondary] = await Promise.all([
      loadImageElement(primaryData.image_data_url),
      secondaryUrl ? loadImageElement(secondaryUrl) : Promise.resolve(null),
      !isDiffAtDecode ? loadImageElement(primaryData.image_data_url) : Promise.resolve(null),
      isSplitAtDecode && secondaryUrl ? loadImageElement(secondaryUrl) : Promise.resolve(null),
    ]);
    if (token !== pipeState.renderToken) return;

    const prevRenderedRoi = pipeState.renderedRoi;
    const prevRenderedZoom = pipeState.renderedZoom;
    const nextRenderedRoi = pipeState.activeRoi ? { ...pipeState.activeRoi } : null;

    pipeState.lastPrimaryImg = loadedPrimary;
    pipeState.lastSecondaryImg = loadedSecondary;
    pipeState.renderedRoi = nextRenderedRoi;
    pipeState.renderedZoom = pipeState.zoom;

    const primaryImg = document.getElementById("pipe-img-primary");
    const secondaryImg = document.getElementById("pipe-img-secondary");

    if (domPrimary && primaryImg) {
      domPrimary.id = "pipe-img-primary";
      domPrimary.className = "compare-img";
      domPrimary.alt = "Pure-Julia pipeline output";
      domPrimary.draggable = false;
      primaryImg.replaceWith(domPrimary);
    } else if (primaryImg) {
      primaryImg.src = primaryData.image_data_url;
    }

    if (secondaryImg) {
      if (domSecondary) {
        domSecondary.id = "pipe-img-secondary";
        domSecondary.className = "compare-img";
        domSecondary.alt = "Comparison reference";
        domSecondary.draggable = false;
        secondaryImg.replaceWith(domSecondary);
      } else if (secondaryUrl) {
        secondaryImg.src = secondaryUrl;
      } else {
        secondaryImg.removeAttribute("src");
      }
    }

    applyZoomedInnerSize(primaryData.width, primaryData.height);

    const resText = pipeState.activeRoi
      ? `${primaryData.width} × ${primaryData.height} crop of ${pipeState.fullWidth} × ${pipeState.fullHeight}`
      : `${primaryData.width} × ${primaryData.height} (full: ${pipeState.fullWidth} × ${pipeState.fullHeight})`;
    document.getElementById("pipe-res-badge").textContent = resText;

    renderTimings(primaryData.timings, primaryData.total_ms);
    pipeState.lastHistogram = primaryData.histogram;
    redrawOutputHistogram();
    updateZoomUI();
    updateCompareVisibility();
    if (pipeState.compareMode !== "none" && pipeState.viewMode === "diff") {
      recomputeDiffCanvas(loadedPrimary, loadedSecondary);
    }

    // Atomically clear (or rebase, if actively dragging) the pan transform right as new pixels paint
    if (
      pipeState.isPanning &&
      pipeState.panAdjustHandler &&
      prevRenderedRoi &&
      nextRenderedRoi &&
      prevRenderedZoom > 0 &&
      prevRenderedZoom === pipeState.renderedZoom
    ) {
      const deltaScreenX = (nextRenderedRoi.x - prevRenderedRoi.x) * pipeState.renderedZoom;
      const deltaScreenY = (nextRenderedRoi.y - prevRenderedRoi.y) * pipeState.renderedZoom;
      pipeState.panAdjustHandler(deltaScreenX, deltaScreenY);
    } else {
      clearPendingPan();
      updateMinimap();
    }
  } catch (err) {
    if (token === pipeState.renderToken) {
      if (!pipeState.isPanning) {
        clearPendingPan();
        pipeState.activeRoi = pipeState.renderedRoi ? { ...pipeState.renderedRoi } : null;
        if (pipeState.renderedRoi) {
          pipeState.centerX = pipeState.renderedRoi.x + pipeState.renderedRoi.w / 2;
          pipeState.centerY = pipeState.renderedRoi.y + pipeState.renderedRoi.h / 2;
        }
        updateZoomUI();
        updateMinimap();
      }
      showToast(`Pipeline render error: ${err.message}`, "error", 5000);
    }
  } finally {
    if (token === pipeState.renderToken) {
      badge.classList.add("hidden");
    }
  }
}

const scheduleRender = debounce(renderPipeline, 130);

function setZoom(newZoom, focusX = null, focusY = null) {
  if (!pipeState.fullWidth || !pipeState.fullHeight) return;
  pipeState.zoom = newZoom;
  if (focusX !== null && focusY !== null) {
    pipeState.centerX = Math.max(0, Math.min(pipeState.fullWidth, focusX));
    pipeState.centerY = Math.max(0, Math.min(pipeState.fullHeight, focusY));
  }
  if (newZoom === 0) {
    clearPendingPan();
  }
  updateZoomUI();
  renderPipeline();
}

function syncControlsFromState() {
  const mono = isMonoSensor();
  document.querySelectorAll("#pipeline-stepper .step-btn").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.stage === pipeState.stage);
    const small = btn.querySelector("small");
    if (small) {
      const st = btn.dataset.stage;
      if (st === "white_balance") small.textContent = mono ? "Bypassed (Mono)" : "AsShot / Custom Gains";
      else if (st === "demosaic") small.textContent = mono ? "Bypassed (Mono)" : "Bayer → Camera RGB";
      else if (st === "color_matrix") small.textContent = mono ? "Bypassed (Mono)" : "Camera → Working RGB";
    }
  });

  const monoBanner = document.getElementById("pipe-mono-banner");
  if (monoBanner) monoBanner.classList.toggle("hidden", !mono);

  const histTitle = document.getElementById("pipe-hist-title");
  const histSub = document.getElementById("pipe-hist-subtitle");
  if (histTitle) histTitle.textContent = mono ? "Output Luminance Histogram" : "Output RGB Histogram";
  if (histSub) {
    histSub.textContent = mono
      ? "256-bin distribution of rendered monochrome luminance"
      : "256-bin distribution of rendered RGB output";
  }

  const demosaicSel = document.getElementById("pipe-demosaic");
  const wbSel = document.getElementById("pipe-wb-mode");
  const csSel = document.getElementById("pipe-colorspace");
  const cmpSel = document.getElementById("pipe-compare-mode");

  if (mono) {
    demosaicSel.value = "none";
    demosaicSel.disabled = true;
    wbSel.value = "none";
    wbSel.disabled = true;
    csSel.value = "camera_raw";
    csSel.disabled = true;
    document.getElementById("pipe-custom-wb-box").classList.add("hidden");
    if (isJuliaCompare(pipeState.compareMode)) {
      pipeState.compareMode = "none";
      pipeState.viewMode = "split";
      pipeState.lastSecondaryImg = null;
    }
  } else {
    if (pipeState.demosaic === "none") pipeState.demosaic = "malvar";
    demosaicSel.disabled = false;
    demosaicSel.value = pipeState.demosaic;
    wbSel.disabled = false;
    wbSel.value = pipeState.wbMode;
    csSel.disabled = false;
    csSel.value = pipeState.colorSpace;
    document.getElementById("pipe-custom-wb-box").classList.toggle("hidden", pipeState.wbMode !== "custom");
  }

  if (cmpSel) {
    for (const opt of cmpSel.options) {
      if (isJuliaCompare(opt.value)) {
        opt.hidden = mono;
        opt.disabled = mono;
      } else if (opt.value === "libraw") {
        opt.textContent = mono ? "LibRaw Reference (Mono)" : "LibRaw Reference (AHD)";
      }
    }
    cmpSel.value = pipeState.compareMode;
  }

  document.getElementById("pipe-wb-r").value = String(pipeState.wbGains[0]);
  document.getElementById("pipe-wb-b").value = String(pipeState.wbGains[2]);
  document.getElementById("pipe-wb-r-val").textContent = Number(pipeState.wbGains[0]).toFixed(2);
  document.getElementById("pipe-wb-b-val").textContent = Number(pipeState.wbGains[2]).toFixed(2);
  document.getElementById("pipe-ev").value = String(pipeState.exposureEv);
  document.getElementById("pipe-ev-val").textContent = `${pipeState.exposureEv >= 0 ? "+" : ""}${Number(pipeState.exposureEv).toFixed(2)} EV`;
  document.getElementById("pipe-baseline-ev").checked = pipeState.applyBaselineExposure;
  document.getElementById("pipe-apply-crop").checked = pipeState.applyCrop;
  const warpCb = document.getElementById("pipe-apply-warp");
  const warpLbl = document.getElementById("pipe-apply-warp-label");
  const warpTxt = document.getElementById("pipe-apply-warp-text");
  if (warpCb && warpLbl) {
    const hasWarp = Boolean(pipeState.calib?.has_warp_opcode);
    const isPreWarpStage = pipeState.stage === "raw_norm" || pipeState.stage === "white_balance";
    const canWarp = hasWarp && !isPreWarpStage;
    warpCb.disabled = !canWarp;
    warpCb.checked = Boolean(pipeState.applyWarp && hasWarp);
    warpLbl.classList.toggle("is-disabled", !canWarp);
    if (!hasWarp) {
      warpLbl.title = "This DNG does not contain an embedded geometric warp opcode";
      if (warpTxt) warpTxt.textContent = "Apply DNG Lens Warp (none in file)";
    } else if (isPreWarpStage) {
      warpLbl.title = mono
        ? "Lens warp is applied at Stages 3–5"
        : "Lens warp is applied post-demosaic (Stages 3–5), not to raw Bayer mosaic stages";
      if (warpTxt) warpTxt.textContent = mono ? "Apply DNG Lens Warp (Stages 3–5)" : "Apply DNG Lens Warp (post-demosaic)";
    } else {
      warpLbl.title = mono
        ? "Apply embedded DNG geometric warp opcode to the monochrome luminance plane"
        : "Apply embedded DNG geometric warp opcode (WarpRectilinear / WarpFisheye) after demosaicing";
      if (warpTxt) warpTxt.textContent = "Apply DNG Lens Warp";
    }
  }
  document.getElementById("pipe-tone").value = pipeState.toneCurve;
  document.getElementById("pipe-preview-dim").value = String(pipeState.previewMaxDim);
  document.getElementById("pipe-diff-gain").value = String(pipeState.diffGain);
  updateZoomUI();
  updateCompareVisibility();
}

function wireStageInteractions() {
  const stage = document.getElementById("pipe-compare-stage");
  const inner = document.getElementById("pipe-compare-inner");
  const divider = document.getElementById("pipe-compare-divider");
  const minimap = document.getElementById("pipe-minimap");

  let dragMode = null; // "split" | "pan" | "minimap"
  let panStartX = 0;
  let panStartY = 0;
  let panBaseX = 0;
  let panBaseY = 0;
  let panMoved = false;

  const updatePanPreview = (rawX, rawY) => {
    const r = pipeState.renderedRoi;
    const z = pipeState.renderedZoom;
    if (!r || z <= 0) return;
    const bounds = computePanBounds(r, z);
    const clampedX = Math.max(bounds.minX, Math.min(bounds.maxX, rawX));
    const clampedY = Math.max(bounds.minY, Math.min(bounds.maxY, rawY));
    pipeState.pendingPanX = clampedX;
    pipeState.pendingPanY = clampedY;
    inner.style.transform = `translate(${clampedX}px, ${clampedY}px)`;
    const previewRoi = {
      x: Math.max(0, Math.min(pipeState.fullWidth - r.w, r.x - clampedX / z)),
      y: Math.max(0, Math.min(pipeState.fullHeight - r.h, r.y - clampedY / z)),
      w: r.w,
      h: r.h,
    };
    updateMinimap(previewRoi);
  };

  pipeState.panAdjustHandler = (deltaScreenX, deltaScreenY) => {
    panBaseX += deltaScreenX;
    panBaseY += deltaScreenY;
    updatePanPreview(pipeState.pendingPanX + deltaScreenX, pipeState.pendingPanY + deltaScreenY);
  };

  const updateSplitFromClientX = (clientX) => {
    const rect = inner.getBoundingClientRect();
    if (rect.width <= 0) return;
    const pct = ((clientX - rect.left) / rect.width) * 100;
    updateSplitPosition(pct);
  };

  const panMinimapToClient = (clientX, clientY) => {
    const img = document.getElementById("pipe-minimap-img");
    const rect = img.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || !pipeState.fullWidth || !pipeState.fullHeight) return;
    const u = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
    const v = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
    pipeState.centerX = u * pipeState.fullWidth;
    pipeState.centerY = v * pipeState.fullHeight;
    pipeState.activeRoi = computeTargetRoi();
    updateMinimap();
  };

  // Split divider drag (highest priority in both Fit and zoomed modes)
  divider.addEventListener("mousedown", (e) => {
    e.preventDefault();
    e.stopPropagation();
    dragMode = "split";
  });

  divider.addEventListener(
    "touchstart",
    (e) => {
      e.preventDefault();
      e.stopPropagation();
      dragMode = "split";
    },
    { passive: false }
  );

  // Minimap click/drag navigation
  minimap.addEventListener("mousedown", (e) => {
    e.preventDefault();
    e.stopPropagation();
    dragMode = "minimap";
    panMinimapToClient(e.clientX, e.clientY);
  });

  // Image click (in Fit -> zoom 200% at clicked detail) or drag-pan (when zoomed)
  stage.addEventListener("mousedown", (e) => {
    if (e.button !== 0) return;
    if (e.target.closest("#pipe-compare-divider")) return;
    if (e.target.closest("#pipe-minimap")) return;

    if (pipeState.zoom === 0) {
      if (!e.target.closest("#pipe-compare-inner")) return;
      // Click-to-inspect at 200% centered on clicked image coordinate
      const rect = inner.getBoundingClientRect();
      if (rect.width > 0 && rect.height > 0 && pipeState.fullWidth > 0 && pipeState.fullHeight > 0) {
        const u = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
        const v = Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height));
        setZoom(2, u * pipeState.fullWidth, v * pipeState.fullHeight);
      }
      return;
    }

    if (!pipeState.renderedRoi || pipeState.renderedZoom <= 0) return;

    e.preventDefault();
    dragMode = "pan";
    pipeState.isPanning = true;
    panStartX = e.clientX;
    panStartY = e.clientY;
    panBaseX = pipeState.pendingPanX;
    panBaseY = pipeState.pendingPanY;
    panMoved = false;
    inner.classList.add("panning");
  });

  window.addEventListener("mousemove", (e) => {
    if (dragMode === "split") {
      updateSplitFromClientX(e.clientX);
    } else if (dragMode === "pan") {
      const dx = e.clientX - panStartX;
      const dy = e.clientY - panStartY;
      if (Math.abs(dx) > 2 || Math.abs(dy) > 2) {
        panMoved = true;
      }
      updatePanPreview(panBaseX + dx, panBaseY + dy);
    } else if (dragMode === "minimap") {
      panMinimapToClient(e.clientX, e.clientY);
    }
  });

  const finishDrag = () => {
    if (dragMode === "pan") {
      inner.classList.remove("panning");
      pipeState.isPanning = false;
      dragMode = null;

      const r = pipeState.renderedRoi;
      const z = pipeState.renderedZoom || pipeState.zoom;
      const deltaFromBaseX = pipeState.pendingPanX - panBaseX;
      const deltaFromBaseY = pipeState.pendingPanY - panBaseY;
      const didShift = panMoved && (Math.abs(deltaFromBaseX) >= 1 || Math.abs(deltaFromBaseY) >= 1);

      if (didShift && r && z > 0) {
        // Keep inner.style.transform intact until renderPipeline() swaps in the new ROI + diff canvas
        pipeState.centerX = r.x + r.w / 2 - pipeState.pendingPanX / z;
        pipeState.centerY = r.y + r.h / 2 - pipeState.pendingPanY / z;
        renderPipeline();
      } else if (Math.abs(panBaseX) <= 2 && Math.abs(panBaseY) <= 2) {
        // Tiny click jitter with no prior pending pan — settle back to (0, 0) without fetching
        clearPendingPan();
        updateMinimap();
      } else {
        // Restore prior in-flight pan offset without restarting the fetch
        updatePanPreview(panBaseX, panBaseY);
      }
      return;
    } else if (dragMode === "minimap") {
      dragMode = null;
      renderPipeline();
      return;
    }
    dragMode = null;
  };

  window.addEventListener("mouseup", finishDrag);
  window.addEventListener("blur", finishDrag);

  window.addEventListener(
    "touchmove",
    (e) => {
      if (dragMode === "split" && e.touches.length) {
        updateSplitFromClientX(e.touches[0].clientX);
      }
    },
    { passive: true }
  );

  window.addEventListener("touchend", () => {
    dragMode = null;
  });

  // Mouse wheel zoom stepping over the stage
  stage.addEventListener(
    "wheel",
    (e) => {
      if (!pipeState.fullWidth || !pipeState.fullHeight) return;
      e.preventDefault();
      if (dragMode === "pan") {
        inner.classList.remove("panning");
        pipeState.isPanning = false;
        dragMode = null;
      }
      const idx = ZOOM_LEVELS.indexOf(pipeState.zoom);
      const nextIdx = e.deltaY < 0
        ? Math.min(ZOOM_LEVELS.length - 1, idx + 1)
        : Math.max(0, idx - 1);
      if (nextIdx === idx) return;

      const rect = inner.getBoundingClientRect();
      let focusX = Number.isFinite(pipeState.centerX) ? pipeState.centerX : pipeState.fullWidth / 2;
      let focusY = Number.isFinite(pipeState.centerY) ? pipeState.centerY : pipeState.fullHeight / 2;
      if (rect.width > 0 && rect.height > 0) {
        const u = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
        const v = Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height));
        if (pipeState.renderedZoom === 0) {
          focusX = u * pipeState.fullWidth;
          focusY = v * pipeState.fullHeight;
        } else if (pipeState.renderedRoi) {
          focusX = pipeState.renderedRoi.x + u * pipeState.renderedRoi.w;
          focusY = pipeState.renderedRoi.y + v * pipeState.renderedRoi.h;
        } else if (pipeState.activeRoi) {
          focusX = pipeState.activeRoi.x + u * pipeState.activeRoi.w;
          focusY = pipeState.activeRoi.y + v * pipeState.activeRoi.h;
        }
      }
      setZoom(ZOOM_LEVELS[nextIdx], focusX, focusY);
    },
    { passive: false }
  );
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

  // Zoom controls
  document.querySelectorAll("#pipe-zoom-control .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      setZoom(Number(btn.dataset.zoom));
    });
  });

  // Split vs Diff toggle
  document.querySelectorAll("#pipe-view-mode .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      pipeState.viewMode = btn.dataset.view;
      updateCompareVisibility();
      if (pipeState.viewMode === "diff") {
        recomputeDiffCanvas();
      }
    });
  });

  // Diff gain selector
  document.getElementById("pipe-diff-gain").addEventListener("change", (e) => {
    pipeState.diffGain = Number(e.target.value) || 5;
    updateCompareVisibility();
    recomputeDiffCanvas();
  });

  document.getElementById("pipe-demosaic").addEventListener("change", (e) => {
    pipeState.demosaic = e.target.value;
    updateCompareVisibility();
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

  const pipeWarpCb = document.getElementById("pipe-apply-warp");
  if (pipeWarpCb) {
    pipeWarpCb.addEventListener("change", (e) => {
      pipeState.applyWarp = e.target.checked;
      renderPipeline();
    });
  }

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
  });

  document.getElementById("pipe-compare-mode").addEventListener("change", (e) => {
    pipeState.compareMode = e.target.value;
    if (pipeState.compareMode === "none") {
      pipeState.viewMode = "split";
      pipeState.lastSecondaryImg = null;
    }
    updateCompareVisibility();
    renderPipeline();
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
    pipeState.applyWarp = false;
    pipeState.colorSpace = "srgb";
    pipeState.toneCurve = "srgb";
    pipeState.zoom = 0;
    pipeState.activeRoi = null;
    pipeState.renderedRoi = null;
    pipeState.renderedZoom = 0;
    pipeState.centerX = pipeState.fullWidth > 0 ? pipeState.fullWidth / 2 : null;
    pipeState.centerY = pipeState.fullHeight > 0 ? pipeState.fullHeight / 2 : null;
    clearPendingPan();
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

  window.addEventListener(
    "resize",
    debounce(() => {
      redrawOutputHistogram();
      if (pipeState.zoom > 0) {
        renderPipeline();
      }
    }, 180)
  );

  wireStageInteractions();
  wireExportModal();
}

export async function loadPipelineTab(fileId, calib, previews) {
  const isNewFile = pipeState.fileId !== fileId;
  pipeState.fileId = fileId;
  pipeState.calib = calib;
  pipeState.previews = previews || [];

  if (isNewFile) {
    pipeState.zoom = 0;
    pipeState.activeRoi = null;
    pipeState.renderedRoi = null;
    pipeState.renderedZoom = 0;
    pipeState.fullWidth = 0;
    pipeState.fullHeight = 0;
    pipeState.centerX = null;
    pipeState.centerY = null;
    pipeState.fitDataUrl = null;
    pipeState.lastPrimaryImg = null;
    pipeState.lastSecondaryImg = null;
    pipeState.embeddedCanvasKey = null;
    pipeState.embeddedCanvas = null;
    pipeState.embeddedNotifiedFile = null;
    clearPendingPan();
    const gains = calib?.wb_gains || [1.0, 1.0, 1.0];
    pipeState.wbGains = [
      Math.max(0.4, Math.min(3.5, Number(gains[0]) || 1.0)),
      1.0,
      Math.max(0.4, Math.min(3.5, Number(gains[2]) || 1.0)),
    ];
    if (!calib?.has_warp_opcode) {
      pipeState.applyWarp = false;
    }
    syncControlsFromState();
  }

  await renderPipeline();
}
