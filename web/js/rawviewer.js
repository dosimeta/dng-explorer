// Tab 4: Interactive Pan & Zoom Bayer Sensor Canvas, CFA Grid Overlay (>=8x), Live Pixel Probe & Raw Histogram

import { apiGet, debounce, escapeHtml, formatNumber, showToast } from "./utils.js";
import { drawRawHistogram } from "./histogram.js";

const rawState = {
  initialized: false,
  fileId: null,
  stats: null,
  isMonochrome: false,
  mode: "bayer_color",
  stretch: "auto",
  showCfaGrid: true,
  applyWarp: false,
  hasWarp: false,

  // Sensor dimensions
  sensorW: 0,
  sensorH: 0,

  // Camera transform: screen pixel = (sensorCoord - viewX) * zoom
  viewX: 0,
  viewY: 0,
  zoom: 0.1,
  minZoom: 0.05,
  maxZoom: 48,

  // Loaded image backing the last fetched sensor rectangle
  img: null,
  imgRect: { x: 0, y: 0, w: 0, h: 0 },
  fetchToken: 0,

  // Dragging & probing
  dragging: false,
  minimapDragging: false,
  dragStartX: 0,
  dragStartY: 0,
  dragStartViewX: 0,
  dragStartViewY: 0,
  lastProbeTs: 0,
  hoverSensorX: -1,
  hoverSensorY: -1,
  minimapKey: null,

  // Histogram display state
  histScale: "log",
  histVisible: { R: true, G1: true, G2: true, B: true },
};

function cfaLabelAt(sx, sy) {
  if (rawState.isMonochrome) return "Mono";
  const pat = rawState.stats?.cfa_pattern || [0, 1, 1, 2];
  const r = ((sy % 2) + 2) % 2;
  const c = ((sx % 2) + 2) % 2;
  const code = pat[r * 2 + c];
  if (code === 0) return "R";
  if (code === 2) return "B";
  // Match src/analysis.jl: G1 is green on the R row, G2 is green on the B row.
  const row0HasR = pat[0] === 0 || pat[1] === 0;
  return (r === 0) === row0HasR ? "G1" : "G2";
}

function getCanvasSize() {
  const canvas = document.getElementById("raw-canvas");
  const rect = canvas
    ? canvas.getBoundingClientRect()
    : document.getElementById("raw-viewport-wrap").getBoundingClientRect();
  return {
    w: Math.max(300, Math.floor(rect.width || 800)),
    h: Math.max(300, Math.floor(rect.height || 518)),
  };
}

function clampView() {
  const { w, h } = getCanvasSize();
  const visW = w / rawState.zoom;
  const visH = h / rawState.zoom;

  if (visW >= rawState.sensorW) {
    rawState.viewX = (rawState.sensorW - visW) / 2;
  } else {
    rawState.viewX = Math.max(-visW * 0.15, Math.min(rawState.sensorW - visW * 0.85, rawState.viewX));
  }

  if (visH >= rawState.sensorH) {
    rawState.viewY = (rawState.sensorH - visH) / 2;
  } else {
    rawState.viewY = Math.max(-visH * 0.15, Math.min(rawState.sensorH - visH * 0.85, rawState.viewY));
  }
}

function fitToViewport() {
  if (!rawState.sensorW || !rawState.sensorH) return;
  const { w, h } = getCanvasSize();
  const fitZoom = Math.min(w / rawState.sensorW, h / rawState.sensorH) * 0.98;
  rawState.minZoom = fitZoom * 0.5;
  rawState.zoom = fitZoom;
  rawState.viewX = (rawState.sensorW - w / rawState.zoom) / 2;
  rawState.viewY = (rawState.sensorH - h / rawState.zoom) / 2;
  updateZoomReadout();
}

function setZoomCentered(targetZoom, anchorScreenX = null, anchorScreenY = null) {
  const { w, h } = getCanvasSize();
  const ax = anchorScreenX ?? w / 2;
  const ay = anchorScreenY ?? h / 2;

  const sensorAnchorX = rawState.viewX + ax / rawState.zoom;
  const sensorAnchorY = rawState.viewY + ay / rawState.zoom;

  rawState.zoom = Math.max(rawState.minZoom, Math.min(rawState.maxZoom, targetZoom));
  rawState.viewX = sensorAnchorX - ax / rawState.zoom;
  rawState.viewY = sensorAnchorY - ay / rawState.zoom;
  clampView();
  updateZoomReadout();
  drawCanvas();
  scheduleViewportFetch();
}

function updateZoomReadout() {
  const el = document.getElementById("raw-zoom-readout");
  if (!el) return;
  if (rawState.zoom >= 1) {
    el.textContent = `${rawState.zoom.toFixed(rawState.zoom >= 10 ? 0 : 1)}×`;
  } else {
    el.textContent = `${Math.round(rawState.zoom * 100)}%`;
  }
}

function isRawWarpActive() {
  return Boolean(rawState.applyWarp && rawState.hasWarp && (rawState.isMonochrome || rawState.mode !== "bayer_color"));
}

function syncRawModeForSensor() {
  const isMono = rawState.isMonochrome;
  const modeBtns = document.querySelectorAll("#raw-mode-control .seg-btn");
  modeBtns.forEach((btn) => {
    const m = btn.dataset.mode;
    if (isMono) {
      if (m === "raw_gray") {
        btn.classList.remove("hidden");
        btn.textContent = "Monochrome";
      } else {
        btn.classList.add("hidden");
      }
    } else {
      btn.classList.remove("hidden");
      if (m === "raw_gray") btn.textContent = "Raw Gray";
    }
  });

  if (isMono) {
    rawState.mode = "raw_gray";
  } else if (rawState.mode === "mono") {
    rawState.mode = "bayer_color";
  }

  modeBtns.forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.mode === rawState.mode);
  });

  const histCh = document.getElementById("raw-hist-channels");
  if (histCh) histCh.classList.toggle("hidden", isMono);

  const gridTxt = document.getElementById("raw-cfa-grid-text");
  if (gridTxt) gridTxt.textContent = isMono ? "Pixel Grid (≥8×)" : "CFA Grid (≥8×)";
}

function updateRawWarpControl() {
  const cb = document.getElementById("raw-warp-toggle");
  const lbl = document.getElementById("raw-warp-label");
  const txt = document.getElementById("raw-warp-text");
  if (!cb || !lbl) return;

  const isBayerMosaic = !rawState.isMonochrome && rawState.mode === "bayer_color";
  const canUse = rawState.hasWarp && !isBayerMosaic;
  cb.disabled = !canUse;
  cb.checked = rawState.applyWarp && rawState.hasWarp;
  lbl.classList.toggle("is-disabled", !canUse);
  if (!rawState.hasWarp) {
    lbl.title = "This DNG does not contain an embedded geometric warp opcode";
    if (txt) txt.textContent = "Lens Warp (none)";
  } else if (isBayerMosaic) {
    lbl.title = "Geometric lens warp cannot be applied to the raw Bayer Mosaic view; switch to Raw Gray or R/G1/G2/B";
    if (txt) txt.textContent = "Lens Warp (non-Bayer)";
  } else {
    lbl.title = rawState.isMonochrome
      ? "Apply embedded DNG geometric lens warp opcode to full-resolution monochrome pixels"
      : "Apply embedded DNG geometric lens warp opcode to the displayed channel";
    if (txt) txt.textContent = "Apply Lens Warp";
  }
}

function refreshRawMinimapImage() {
  const img = document.getElementById("raw-minimap-img");
  if (!img || !rawState.fileId) return;
  const warpFlag = isRawWarpActive() ? 1 : 0;
  const key = `${rawState.fileId}::${rawState.mode}::${rawState.stretch}::${warpFlag}`;
  if (rawState.minimapKey === key) return;
  rawState.minimapKey = key;
  img.src =
    `/api/dng/raw/view?file=${encodeURIComponent(rawState.fileId)}` +
    `&mode=${encodeURIComponent(rawState.mode)}` +
    `&stretch=${encodeURIComponent(rawState.stretch)}` +
    `&apply_warp=${warpFlag}` +
    `&out_w=320`;
}

function updateRawMinimap() {
  const minimap = document.getElementById("raw-minimap");
  const box = document.getElementById("raw-minimap-box");
  if (!minimap || !box) return;

  if (!rawState.fileId || !rawState.sensorW || !rawState.sensorH) {
    minimap.classList.add("hidden");
    return;
  }

  const { w, h } = getCanvasSize();
  const visW = w / rawState.zoom;
  const visH = h / rawState.zoom;
  const zoomedIn = visW < rawState.sensorW * 0.96 || visH < rawState.sensorH * 0.96;

  if (!zoomedIn) {
    minimap.classList.add("hidden");
    return;
  }

  refreshRawMinimapImage();
  minimap.classList.remove("hidden");

  const vx0 = Math.max(0, Math.min(rawState.sensorW, rawState.viewX));
  const vy0 = Math.max(0, Math.min(rawState.sensorH, rawState.viewY));
  const vx1 = Math.max(0, Math.min(rawState.sensorW, rawState.viewX + visW));
  const vy1 = Math.max(0, Math.min(rawState.sensorH, rawState.viewY + visH));

  const trueWPct = ((vx1 - vx0) / rawState.sensorW) * 100;
  const trueHPct = ((vy1 - vy0) / rawState.sensorH) * 100;
  const cxPct = (((vx0 + vx1) / 2) / rawState.sensorW) * 100;
  const cyPct = (((vy0 + vy1) / 2) / rawState.sensorH) * 100;

  const boxW = Math.min(100, Math.max(5, trueWPct));
  const boxH = Math.min(100, Math.max(5, trueHPct));
  const leftPct = Math.max(0, Math.min(100 - boxW, cxPct - boxW / 2));
  const topPct = Math.max(0, Math.min(100 - boxH, cyPct - boxH / 2));

  box.style.left = `${leftPct.toFixed(2)}%`;
  box.style.top = `${topPct.toFixed(2)}%`;
  box.style.width = `${boxW.toFixed(2)}%`;
  box.style.height = `${boxH.toFixed(2)}%`;
}

function drawCanvas() {
  const canvas = document.getElementById("raw-canvas");
  if (!canvas) return;
  const { w, h } = getCanvasSize();
  const dpr = Math.min(window.devicePixelRatio || 1, 2);

  if (canvas.width !== Math.floor(w * dpr) || canvas.height !== Math.floor(h * dpr)) {
    canvas.width = Math.floor(w * dpr);
    canvas.height = Math.floor(h * dpr);
  }

  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.fillStyle = "#0b0c0e";
  ctx.fillRect(0, 0, w, h);

  if (rawState.img && rawState.img.complete && rawState.imgRect.w > 0) {
    const dx = (rawState.imgRect.x - rawState.viewX) * rawState.zoom;
    const dy = (rawState.imgRect.y - rawState.viewY) * rawState.zoom;
    const dw = rawState.imgRect.w * rawState.zoom;
    const dh = rawState.imgRect.h * rawState.zoom;

    // Pixelated crispness when magnifying Bayer cells
    ctx.imageSmoothingEnabled = rawState.zoom < 2.0;
    ctx.drawImage(rawState.img, dx, dy, dw, dh);
  }

  // Automatic CFA Grid Overlay when zoomed >= 8x (disabled when geometric warp is active)
  if (rawState.showCfaGrid && rawState.zoom >= 8 && rawState.sensorW > 0 && !isRawWarpActive()) {
    const x0 = Math.max(0, Math.floor(rawState.viewX));
    const y0 = Math.max(0, Math.floor(rawState.viewY));
    const x1 = Math.min(rawState.sensorW, Math.ceil(rawState.viewX + w / rawState.zoom));
    const y1 = Math.min(rawState.sensorH, Math.ceil(rawState.viewY + h / rawState.zoom));

    ctx.strokeStyle = "rgba(255, 255, 255, 0.22)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let sx = x0; sx <= x1; sx++) {
      const px = Math.round((sx - rawState.viewX) * rawState.zoom) + 0.5;
      ctx.moveTo(px, (y0 - rawState.viewY) * rawState.zoom);
      ctx.lineTo(px, (y1 - rawState.viewY) * rawState.zoom);
    }
    for (let sy = y0; sy <= y1; sy++) {
      const py = Math.round((sy - rawState.viewY) * rawState.zoom) + 0.5;
      ctx.moveTo((x0 - rawState.viewX) * rawState.zoom, py);
      ctx.lineTo((x1 - rawState.viewX) * rawState.zoom, py);
    }
    ctx.stroke();

    // Draw CFA channel labels inside cells when zoom >= 14x (Bayer sensors only)
    if (!rawState.isMonochrome && rawState.zoom >= 14 && (x1 - x0) * (y1 - y0) <= 2500) {
      ctx.font = `bold ${Math.min(13, Math.max(9, Math.floor(rawState.zoom * 0.34)))}px ui-monospace, monospace`;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      for (let sy = y0; sy < y1; sy++) {
        for (let sx = x0; sx < x1; sx++) {
          const lbl = cfaLabelAt(sx, sy);
          const cx = (sx + 0.5 - rawState.viewX) * rawState.zoom;
          const cy = (sy + 0.5 - rawState.viewY) * rawState.zoom;
          ctx.fillStyle = "rgba(0, 0, 0, 0.55)";
          ctx.fillText(lbl, cx + 1, cy + 1);
          ctx.fillStyle =
            lbl === "R" ? "#fca5a5" : lbl === "B" ? "#93c5fd" : "#86efac";
          ctx.fillText(lbl, cx, cy);
        }
      }
    }
  }

  // Highlight hovered pixel when zoomed >= 4x
  if (
    rawState.zoom >= 4 &&
    rawState.hoverSensorX >= 0 &&
    rawState.hoverSensorY >= 0 &&
    rawState.hoverSensorX < rawState.sensorW &&
    rawState.hoverSensorY < rawState.sensorH
  ) {
    const hx = (rawState.hoverSensorX - rawState.viewX) * rawState.zoom;
    const hy = (rawState.hoverSensorY - rawState.viewY) * rawState.zoom;
    ctx.strokeStyle = "#ffffff";
    ctx.lineWidth = 1.8;
    ctx.strokeRect(hx, hy, rawState.zoom, rawState.zoom);
  }

  updateRawMinimap();
}

async function fetchViewportImage() {
  if (!rawState.fileId || !rawState.sensorW) return;
  const { w, h } = getCanvasSize();
  const token = ++rawState.fetchToken;

  // Compute clamped integer sensor ROI covering visible viewport
  const x0 = Math.max(0, Math.floor(rawState.viewX));
  const y0 = Math.max(0, Math.floor(rawState.viewY));
  const x1 = Math.min(rawState.sensorW, Math.ceil(rawState.viewX + w / rawState.zoom));
  const y1 = Math.min(rawState.sensorH, Math.ceil(rawState.viewY + h / rawState.zoom));

  const roiW = Math.max(2, x1 - x0);
  const roiH = Math.max(2, y1 - y0);
  // Ensure 2-pixel alignment on Bayer origin so sub-channel parity stays crisp
  const alignedX = x0 - (x0 % 2);
  const alignedY = y0 - (y0 % 2);
  const alignedW = Math.min(rawState.sensorW - alignedX, roiW + (x0 % 2) + 1);
  const alignedH = Math.min(rawState.sensorH - alignedY, roiH + (y0 % 2) + 1);

  // When zoomed in, request exact 1:1 sensor pixel width (outW === alignedW) so zero pixels
  // are duplicated or phase-shifted relative to the CFA grid overlay at 16x–48x zoom.
  const maxOut = Math.min(1600, Math.ceil(w * 1.15));
  const outW = alignedW <= maxOut ? Math.max(2, alignedW) : maxOut;

  const badge = document.getElementById("raw-loading-badge");
  badge.textContent = rawState.isMonochrome ? "Rendering monochrome view…" : "Rendering Bayer view…";
  badge.classList.remove("hidden");

  try {
    const warpFlag = isRawWarpActive() ? 1 : 0;
    const url =
      `/api/dng/raw/view?file=${encodeURIComponent(rawState.fileId)}` +
      `&mode=${encodeURIComponent(rawState.mode)}` +
      `&x=${alignedX}&y=${alignedY}&w=${alignedW}&h=${alignedH}` +
      `&out_w=${outW}&stretch=${encodeURIComponent(rawState.stretch)}` +
      `&apply_warp=${warpFlag}`;

    const res = await fetch(url);
    if (!res.ok) {
      const errJson = await res.json().catch(() => ({}));
      throw new Error(errJson.error || `HTTP ${res.status}`);
    }
    const blob = await res.blob();
    if (token !== rawState.fetchToken) return;

    const objUrl = URL.createObjectURL(blob);
    const img = new Image();
    img.onload = () => {
      if (token === rawState.fetchToken) {
        if (rawState.img && rawState.img.src.startsWith("blob:")) {
          URL.revokeObjectURL(rawState.img.src);
        }
        rawState.img = img;
        rawState.imgRect = { x: alignedX, y: alignedY, w: alignedW, h: alignedH };
        drawCanvas();
        badge.classList.add("hidden");
      } else {
        URL.revokeObjectURL(objUrl);
      }
    };
    img.onerror = () => {
      URL.revokeObjectURL(objUrl);
      if (token === rawState.fetchToken) badge.classList.add("hidden");
    };
    img.src = objUrl;
  } catch (err) {
    if (token === rawState.fetchToken) {
      badge.classList.add("hidden");
      showToast(`Raw view error: ${err.message}`, "error");
    }
  }
}

const scheduleViewportFetch = debounce(fetchViewportImage, 110);

async function probeAt(sx, sy) {
  if (!rawState.fileId) return;
  const now = performance.now();
  if (now - rawState.lastProbeTs < 55) return;
  rawState.lastProbeTs = now;

  try {
    const warpFlag = isRawWarpActive() ? 1 : 0;
    const data = await apiGet(
      `/api/dng/raw/probe?file=${encodeURIComponent(rawState.fileId)}&x=${sx}&y=${sy}` +
      `&mode=${encodeURIComponent(rawState.mode)}&apply_warp=${warpFlag}`
    );
    renderProbePanel(data);
  } catch {
    // Ignore transient probe aborts during rapid cursor motion
  }
}

function renderProbePanel(p) {
  const pill = document.getElementById("probe-cfa-pill");
  pill.textContent = p.cfa_label || "—";
  pill.className = `cfa-pill cfa-${p.cfa_label || ""}`;

  document.getElementById("probe-xy").textContent = `(${p.x}, ${p.y})`;
  document.getElementById("probe-dn").textContent = String(p.raw_dn);
  document.getElementById("probe-black").textContent = Number(p.black_level ?? 0).toFixed(1);
  document.getElementById("probe-sub").textContent = Number(p.black_subtracted ?? 0).toFixed(1);
  document.getElementById("probe-norm").textContent = Number(p.normalized ?? 0).toFixed(5);

  const grid = document.getElementById("probe-5x5-grid");
  const vals = p.neighborhood_5x5 || [];
  const cfas = p.neighborhood_cfa || [];
  const cells = [];
  for (let r = 0; r < 5; r++) {
    for (let c = 0; c < 5; c++) {
      const dn = vals[r]?.[c] ?? "—";
      const cf = cfas[r]?.[c] ?? "";
      const centerCls = r === 2 && c === 2 ? "center" : "";
      cells.push(`
        <div class="probe-cell cfa-${escapeHtml(cf)} ${centerCls}">
          <span class="p-ch">${escapeHtml(cf)}</span>
          <span class="p-dn">${escapeHtml(dn)}</span>
        </div>`);
    }
  }
  grid.innerHTML = cells.join("");
}

function renderStatsTableAndSummary(stats) {
  document.getElementById("raw-decode-ms").textContent = `LibRaw: ${Number(stats.decode_ms || 0).toFixed(1)} ms`;

  const sumEl = document.getElementById("raw-sensor-summary");
  const bl = stats.black_level || [[0, 0], [0, 0]];
  const blFlat = Array.isArray(bl[0]) ? [...bl[0], ...(bl[1] || [])] : bl;
  const isMono = Boolean(stats.is_monochrome);
  sumEl.innerHTML = `
    <div class="metric-kv"><span>Active Sensor</span><strong class="mono">${stats.width} × ${stats.height}</strong></div>
    <div class="metric-kv"><span>Raw Buffer</span><strong class="mono">${stats.raw_width} × ${stats.raw_height}</strong></div>
    <div class="metric-kv"><span>${isMono ? "Sensor Type" : "CFA Pattern"}</span><strong class="mono">${escapeHtml(isMono ? "Mono (LinearRaw)" : stats.cfa_string || "?")}</strong></div>
    <div class="metric-kv"><span>Total Pixels</span><strong class="mono">${formatNumber(stats.total_pixels)}</strong></div>
    <div class="metric-kv"><span>Black / White</span><strong class="mono">${blFlat.map((v) => Math.round(v)).join(",")} / ${Math.round(stats.white_level || 0)}</strong></div>
  `;

  const tbody = document.getElementById("raw-stats-tbody");
  const channels = stats.channels || [];
  tbody.innerHTML = channels
    .map((ch) => {
      const col =
        ch.name === "Mono"
          ? "#e5e7eb"
          : ch.name === "R"
            ? "#fca5a5"
            : ch.name === "B"
              ? "#93c5fd"
              : "#86efac";
      return `
        <tr>
          <td style="color:${col};font-weight:700">${escapeHtml(ch.name)}</td>
          <td>${formatNumber(ch.min)}</td>
          <td>${formatNumber(ch.max)}</td>
          <td>${formatNumber(ch.mean, 1)}</td>
          <td>${formatNumber(ch.std, 1)}</td>
          <td>${Math.round(ch.p1)} / ${Math.round(ch.p50)} / ${Math.round(ch.p99)}</td>
          <td>${Number(ch.below_black_pct || 0).toFixed(2)}%</td>
          <td>${Number(ch.clipped_pct || 0).toFixed(2)}%</td>
        </tr>`;
    })
    .join("");
}

function redrawHistogram() {
  const canvas = document.getElementById("raw-hist-canvas");
  drawRawHistogram(canvas, rawState.stats, {
    scale: rawState.histScale,
    visible: rawState.histVisible,
  });
}

export function initRawViewer() {
  if (rawState.initialized) return;
  rawState.initialized = true;

  const wrap = document.getElementById("raw-viewport-wrap");
  const canvas = document.getElementById("raw-canvas");
  const hud = document.getElementById("raw-hud-coords");

  // Mode switcher
  document.querySelectorAll("#raw-mode-control .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#raw-mode-control .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      rawState.mode = btn.dataset.mode;
      updateRawWarpControl();
      refreshRawMinimapImage();
      fetchViewportImage();
    });
  });

  // Stretch selector
  document.getElementById("raw-stretch-select").addEventListener("change", (e) => {
    rawState.stretch = e.target.value;
    refreshRawMinimapImage();
    fetchViewportImage();
  });

  // Zoom presets
  document.querySelectorAll("#raw-zoom-presets button").forEach((btn) => {
    btn.addEventListener("click", () => {
      const z = btn.dataset.zoom;
      if (z === "fit") {
        fitToViewport();
        drawCanvas();
        fetchViewportImage();
      } else {
        setZoomCentered(Number(z));
      }
    });
  });

  // CFA grid overlay checkbox
  document.getElementById("raw-cfa-grid-toggle").addEventListener("change", (e) => {
    rawState.showCfaGrid = e.target.checked;
    drawCanvas();
  });

  // Lens warp checkbox (non-Bayer modes only)
  const rawWarpToggle = document.getElementById("raw-warp-toggle");
  if (rawWarpToggle) {
    rawWarpToggle.addEventListener("change", (e) => {
      rawState.applyWarp = e.target.checked;
      updateRawWarpControl();
      refreshRawMinimapImage();
      fetchViewportImage();
      if (rawState.hoverSensorX >= 0 && rawState.hoverSensorY >= 0) {
        rawState.lastProbeTs = 0;
        probeAt(rawState.hoverSensorX, rawState.hoverSensorY);
      }
    });
  }

  // Mouse wheel zoom
  canvas.addEventListener(
    "wheel",
    (e) => {
      e.preventDefault();
      const rect = canvas.getBoundingClientRect();
      const mx = e.clientX - rect.left;
      const my = e.clientY - rect.top;
      const factor = e.deltaY < 0 ? 1.28 : 1 / 1.28;
      setZoomCentered(rawState.zoom * factor, mx, my);
    },
    { passive: false }
  );

  // Minimap click & drag navigation
  const minimap = document.getElementById("raw-minimap");
  const minimapImg = document.getElementById("raw-minimap-img");
  const panRawMinimapToClient = (clientX, clientY) => {
    if (!minimapImg || !rawState.sensorW || !rawState.sensorH) return;
    const rect = minimapImg.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return;
    const u = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
    const v = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
    const { w, h } = getCanvasSize();
    rawState.viewX = u * rawState.sensorW - (w / rawState.zoom) / 2;
    rawState.viewY = v * rawState.sensorH - (h / rawState.zoom) / 2;
    clampView();
    drawCanvas();
  };

  if (minimap) {
    minimap.addEventListener("mousedown", (e) => {
      if (e.button !== 0) return;
      e.preventDefault();
      e.stopPropagation();
      rawState.minimapDragging = true;
      panRawMinimapToClient(e.clientX, e.clientY);
      scheduleViewportFetch();
    });
  }

  // Pan drag + hover pixel probe
  canvas.addEventListener("mousedown", (e) => {
    if (e.button !== 0) return;
    rawState.dragging = true;
    rawState.dragStartX = e.clientX;
    rawState.dragStartY = e.clientY;
    rawState.dragStartViewX = rawState.viewX;
    rawState.dragStartViewY = rawState.viewY;
    wrap.classList.add("dragging");
  });

  window.addEventListener("mousemove", (e) => {
    if (rawState.minimapDragging) {
      panRawMinimapToClient(e.clientX, e.clientY);
      scheduleViewportFetch();
      return;
    }

    if (rawState.dragging) {
      const dx = e.clientX - rawState.dragStartX;
      const dy = e.clientY - rawState.dragStartY;
      rawState.viewX = rawState.dragStartViewX - dx / rawState.zoom;
      rawState.viewY = rawState.dragStartViewY - dy / rawState.zoom;
      clampView();
      drawCanvas();
      return;
    }

    if (e.target && typeof e.target.closest === "function" && e.target.closest("#raw-minimap")) {
      return;
    }

    const rect = canvas.getBoundingClientRect();
    if (
      e.clientX >= rect.left &&
      e.clientX <= rect.right &&
      e.clientY >= rect.top &&
      e.clientY <= rect.bottom &&
      rawState.sensorW > 0
    ) {
      const mx = e.clientX - rect.left;
      const my = e.clientY - rect.top;
      const sx = Math.floor(rawState.viewX + mx / rawState.zoom);
      const sy = Math.floor(rawState.viewY + my / rawState.zoom);
      if (sx >= 0 && sy >= 0 && sx < rawState.sensorW && sy < rawState.sensorH) {
        rawState.hoverSensorX = sx;
        rawState.hoverSensorY = sy;
        hud.textContent = rawState.isMonochrome
          ? `x=${sx}, y=${sy} · Mono · Zoom ${document.getElementById("raw-zoom-readout").textContent}`
          : `x=${sx}, y=${sy} · CFA=${cfaLabelAt(sx, sy)} · Zoom ${document.getElementById("raw-zoom-readout").textContent}`;
        if (rawState.zoom >= 4) drawCanvas();
        probeAt(sx, sy);
      }
    }
  });

  window.addEventListener("mouseup", () => {
    if (rawState.minimapDragging) {
      rawState.minimapDragging = false;
      fetchViewportImage();
    }
    if (rawState.dragging) {
      rawState.dragging = false;
      wrap.classList.remove("dragging");
      scheduleViewportFetch();
    }
  });

  // Histogram toggles
  document.querySelectorAll("#raw-hist-channels .ch-toggle").forEach((btn) => {
    btn.addEventListener("click", () => {
      const ch = btn.dataset.ch;
      rawState.histVisible[ch] = !rawState.histVisible[ch];
      btn.classList.toggle("active", rawState.histVisible[ch]);
      redrawHistogram();
    });
  });

  document.querySelectorAll("#raw-hist-scale .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#raw-hist-scale .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      rawState.histScale = btn.dataset.scale;
      redrawHistogram();
    });
  });

  window.addEventListener(
    "resize",
    debounce(() => {
      if (rawState.stats) {
        drawCanvas();
        redrawHistogram();
      }
    }, 150)
  );
}

export async function loadRawTab(fileId, fileCache) {
  const isNewFile = rawState.fileId !== fileId;
  rawState.fileId = fileId;

  const badge = document.getElementById("raw-loading-badge");
  if (!fileCache.rawStats) {
    badge.textContent = "Decoding raw Bayer sensor (LibRaw_jll)…";
    badge.classList.remove("hidden");
    try {
      fileCache.rawStats = await apiGet(`/api/dng/raw/stats?file=${encodeURIComponent(fileId)}`);
    } catch (err) {
      badge.classList.add("hidden");
      showToast(`Raw decode failed: ${err.message}`, "error", 5000);
      return;
    }
  }

  rawState.stats = fileCache.rawStats;
  const prevMono = rawState.isMonochrome;
  rawState.isMonochrome = Boolean(rawState.stats.is_monochrome);
  if (isNewFile && prevMono && !rawState.isMonochrome) {
    rawState.mode = "bayer_color";
  }
  rawState.sensorW = rawState.stats.width;
  rawState.sensorH = rawState.stats.height;
  rawState.hasWarp = Boolean(rawState.stats.has_warp_opcode);
  if (!rawState.hasWarp) {
    rawState.applyWarp = false;
  }
  syncRawModeForSensor();
  updateRawWarpControl();

  renderStatsTableAndSummary(rawState.stats);
  redrawHistogram();

  if (isNewFile || !rawState.img) {
    rawState.minimapKey = null;
    fitToViewport();
    drawCanvas();
    refreshRawMinimapImage();
    await fetchViewportImage();
    // Initial center pixel probe
    const cx = Math.floor(rawState.sensorW / 2);
    const cy = Math.floor(rawState.sensorH / 2);
    rawState.lastProbeTs = 0;
    probeAt(cx, cy);
  } else {
    drawCanvas();
  }
}
