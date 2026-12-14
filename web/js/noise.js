// Tab 6: Scientific Raw Sensor Noise Analysis
// Photon Transfer Curve (PTC), SNR vs. Exposure, Spatial Noise Map,
// Interactive Raw Patch Inspector (with amplified high-pass residual), Banding & Hot Pixels

import { apiGet, debounce, escapeHtml, formatNumber, showToast } from "./utils.js";

const CHANNEL_COLORS = {
  R: "#f87171",
  G1: "#4ade80",
  G2: "#2dd4bf",
  B: "#60a5fa",
  Mono: "#e5e7eb",
};

const noiseState = {
  initialized: false,
  fileId: null,
  data: null,
  metric: "sigma", // "sigma" | "snr" | "signal"
  patchSize: 64,
  patchX: 0,
  patchY: 0,
  visible: { R: true, G1: true, G2: true, B: true, Mono: true },
  patchToken: 0,
};

function setupHiDpiCanvas(canvas) {
  const rect = canvas.getBoundingClientRect();
  const w = Math.max(260, Math.floor(rect.width || 500));
  const h = Math.max(180, Math.floor(rect.height || 260));
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  if (canvas.width !== Math.floor(w * dpr) || canvas.height !== Math.floor(h * dpr)) {
    canvas.width = Math.floor(w * dpr);
    canvas.height = Math.floor(h * dpr);
  }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return { ctx, w, h };
}

function renderSummaryCards(data) {
  const el = document.getElementById("noise-summary-cards");
  if (!el) return;
  const isMono = Boolean(data.is_monochrome);
  const primary = isMono
    ? (data.channels || []).find((c) => c.name === "Mono") || data.channels?.[0] || {}
    : (data.channels || []).find((c) => c.name === "G1") || data.channels?.[0] || {};
  const chTag = isMono ? "Mono" : "G1";
  const bnd = data.banding || {};
  const gb = data.green_balance;
  const out = data.outliers || {};

  const balanceCard =
    isMono || !gb
      ? {
          label: "Sensor Architecture",
          value: "Monochrome",
          sub: `No Bayer CFA · Full 1:1 stride Haar PTC (${data.tile_sensor_px ?? 32}px tiles)`,
          accent: "",
        }
      : {
          label: "G1 / G2 Green Balance",
          value: `${Number(gb.g1_g2_diff_pct ?? 0) >= 0 ? "+" : ""}${Number(gb.g1_g2_diff_pct ?? 0).toFixed(3)}%`,
          sub: `Mean Δ ${Number(gb.g1_g2_mean_diff_dn ?? 0).toFixed(2)} DN · RMS ${Number(gb.g1_g2_rms_diff_dn ?? 0).toFixed(1)} DN`,
          accent: "",
        };

  const cards = [
    {
      label: `Est. Read Noise (${chTag})`,
      value: `${Number(primary.read_noise_dn ?? 0).toFixed(2)} DN`,
      sub: primary.read_noise_e > 0 ? `≈ ${Number(primary.read_noise_e).toFixed(1)} e⁻ · R² ${Number(primary.fit_r2 ?? 0).toFixed(3)}` : "Poisson–Gaussian intercept",
      accent: "cyan",
    },
    {
      label: "Est. Dynamic Range",
      value: `${Number(primary.dynamic_range_ev ?? 0).toFixed(2)} EV`,
      sub: `log₂((White − Black) / σ_read) · ${data.bits_per_sample}-bit`,
      accent: "accent",
    },
    {
      label: `Gain & Full-Well (${chTag})`,
      value: primary.full_well_e > 0 ? `${formatNumber(Math.round(primary.full_well_e))} e⁻` : "—",
      sub: primary.gain_dn_per_e > 0 ? `${Number(primary.gain_dn_per_e).toFixed(4)} DN/e⁻ (${Number(primary.e_per_dn).toFixed(2)} e⁻/DN)` : "Insufficient signal spread",
      accent: "",
    },
    {
      label: "Midtone SNR (18%)",
      value: `${Number(primary.snr_midtone_db ?? 0).toFixed(1)} dB`,
      sub: `Shad: ${Number(primary.snr_shadow_db ?? 0).toFixed(1)} dB · Hi: ${Number(primary.snr_highlight_db ?? 0).toFixed(1)} dB`,
      accent: "green",
    },
    balanceCard,
    {
      label: "Banding & Hot Pixels",
      value: `${formatNumber(out.hot_pixel_count ?? 0)} hot · ${formatNumber(out.dead_pixel_count ?? 0)} dead`,
      sub: `Row/Col residual: ${Number(bnd.row_banding_dn ?? 0).toFixed(1)} / ${Number(bnd.col_banding_dn ?? 0).toFixed(1)} DN`,
      accent: "",
    },
  ];

  el.innerHTML = cards
    .map(
      (c) => `
      <div class="summary-card ${c.accent}">
        <div class="summary-label">${escapeHtml(c.label)}</div>
        <div class="summary-value mono">${escapeHtml(c.value)}</div>
        <div class="summary-sub">${escapeHtml(c.sub)}</div>
      </div>`
    )
    .join("");
}

function drawPtcChart() {
  const canvas = document.getElementById("noise-ptc-canvas");
  if (!canvas || !noiseState.data) return;
  const { ctx, w, h } = setupHiDpiCanvas(canvas);
  ctx.fillStyle = "#0e1014";
  ctx.fillRect(0, 0, w, h);

  const pad = { l: 48, r: 16, t: 18, b: 36 };
  const pw = Math.max(40, w - pad.l - pad.r);
  const ph = Math.max(40, h - pad.t - pad.b);

  const channels = noiseState.data.channels || [];
  let minLx = Infinity, maxLx = -Infinity, minLy = Infinity, maxLy = -Infinity;
  for (const ch of channels) {
    if (!noiseState.visible[ch.name]) continue;
    for (const pt of ch.ptc_points || []) {
      if (pt.signal_dn > 0 && pt.noise_std_dn > 0) {
        const lx = Math.log10(pt.signal_dn);
        const ly = Math.log10(pt.noise_std_dn);
        if (lx < minLx) minLx = lx;
        if (lx > maxLx) maxLx = lx;
        if (ly < minLy) minLy = ly;
        if (ly > maxLy) maxLy = ly;
      }
    }
  }

  if (!Number.isFinite(minLx)) {
    ctx.fillStyle = "#8b93a6";
    ctx.font = "12px system-ui, sans-serif";
    ctx.textAlign = "center";
    ctx.fillText("Not enough flat patches to construct Photon Transfer Curve", w / 2, h / 2);
    return;
  }

  const x0 = Math.floor(minLx * 2) / 2;
  const x1 = Math.max(x0 + 1, Math.ceil(maxLx * 2) / 2);
  const y0 = Math.floor(minLy * 2) / 2 - 0.1;
  const y1 = Math.max(y0 + 1, Math.ceil(maxLy * 2) / 2 + 0.1);

  const toX = (lx) => pad.l + ((lx - x0) / (x1 - x0)) * pw;
  const toY = (ly) => pad.t + ph - ((ly - y0) / (y1 - y0)) * ph;

  // Grid lines
  ctx.strokeStyle = "rgba(255,255,255,0.07)";
  ctx.lineWidth = 1;
  ctx.font = "10.5px ui-monospace, monospace";
  ctx.fillStyle = "#8b93a6";

  for (let gx = Math.ceil(x0); gx <= Math.floor(x1); gx++) {
    const px = toX(gx);
    ctx.beginPath(); ctx.moveTo(px, pad.t); ctx.lineTo(px, pad.t + ph); ctx.stroke();
    ctx.textAlign = "center";
    ctx.fillText(gx === 0 ? "1" : gx === 1 ? "10" : gx === 2 ? "100" : gx === 3 ? "1k" : `${Math.round(10 ** gx)}`, px, pad.t + ph + 14);
  }
  for (let gy = Math.ceil(y0 * 2) / 2; gy <= y1; gy += 0.5) {
    const py = toY(gy);
    ctx.beginPath(); ctx.moveTo(pad.l, py); ctx.lineTo(pad.l + pw, py); ctx.stroke();
    ctx.textAlign = "right";
    const val = 10 ** gy;
    ctx.fillText(val >= 10 ? val.toFixed(0) : val.toFixed(1), pad.l - 6, py + 3);
  }

  // Slope 0.5 shot-noise reference guide (anchored near top-right)
  ctx.save();
  ctx.setLineDash([4, 4]);
  ctx.strokeStyle = "rgba(255, 255, 255, 0.22)";
  const refMidX = (x0 + x1) * 0.5;
  const refMidY = (y0 + y1) * 0.52;
  ctx.beginPath();
  ctx.moveTo(toX(x0), toY(refMidY + 0.5 * (x0 - refMidX)));
  ctx.lineTo(toX(x1), toY(refMidY + 0.5 * (x1 - refMidX)));
  ctx.stroke();
  ctx.fillStyle = "rgba(255, 255, 255, 0.45)";
  ctx.textAlign = "right";
  ctx.fillText("Shot noise slope = 0.5", pad.l + pw - 4, pad.t + 12);
  ctx.restore();

  // Plot fitted model curves + scatter dots per channel
  for (const ch of channels) {
    if (!noiseState.visible[ch.name]) continue;
    const col = CHANNEL_COLORS[ch.name] || "#e5e7eb";
    const rdn = Number(ch.read_noise_dn || 0);
    const gain = Number(ch.gain_dn_per_e || 0);

    // Fitted Poisson-Gaussian curve
    if (rdn > 0 || gain > 0) {
      ctx.strokeStyle = col;
      ctx.lineWidth = 1.6;
      ctx.globalAlpha = 0.72;
      ctx.beginPath();
      const steps = 64;
      for (let i = 0; i <= steps; i++) {
        const lx = x0 + (i / steps) * (x1 - x0);
        const mu = 10 ** lx;
        const sig = Math.sqrt(Math.max(rdn * rdn + gain * mu, 1e-6));
        const px = toX(lx);
        const py = toY(Math.log10(sig));
        if (i === 0) ctx.moveTo(px, py);
        else ctx.lineTo(px, py);
      }
      ctx.stroke();
      ctx.globalAlpha = 1;
    }

    // Measured flat-patch bins
    ctx.fillStyle = col;
    for (const pt of ch.ptc_points || []) {
      if (pt.signal_dn <= 0 || pt.noise_std_dn <= 0) continue;
      const px = toX(Math.log10(pt.signal_dn));
      const py = toY(Math.log10(pt.noise_std_dn));
      ctx.beginPath();
      ctx.arc(px, py, 3.0, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  // Axis captions
  ctx.fillStyle = "#9aa3b5";
  ctx.font = "11px system-ui, sans-serif";
  ctx.textAlign = "center";
  ctx.fillText("Mean Signal Above Black (DN, log₁₀)", pad.l + pw / 2, h - 5);
  ctx.save();
  ctx.translate(13, pad.t + ph / 2);
  ctx.rotate(-Math.PI / 2);
  ctx.fillText("Noise σ (DN, log₁₀)", 0, 0);
  ctx.restore();
}

function drawSnrChart() {
  const canvas = document.getElementById("noise-snr-canvas");
  if (!canvas || !noiseState.data) return;
  const { ctx, w, h } = setupHiDpiCanvas(canvas);
  ctx.fillStyle = "#0e1014";
  ctx.fillRect(0, 0, w, h);

  const pad = { l: 46, r: 16, t: 18, b: 36 };
  const pw = Math.max(40, w - pad.l - pad.r);
  const ph = Math.max(40, h - pad.t - pad.b);

  const channels = noiseState.data.channels || [];
  let minEv = -12, maxEv = 0;
  let minSnr = 0, maxSnr = 45;

  for (const ch of channels) {
    if (!noiseState.visible[ch.name]) continue;
    for (const pt of ch.ptc_points || []) {
      if (pt.ev_below_clip < minEv) minEv = Math.floor(pt.ev_below_clip);
      if (pt.snr_db > maxSnr) maxSnr = Math.ceil(pt.snr_db / 5) * 5;
      if (pt.snr_db < minSnr) minSnr = Math.floor(pt.snr_db / 5) * 5;
    }
  }
  minEv = Math.max(-15, minEv);
  minSnr = Math.max(-10, Math.min(0, minSnr));

  const toX = (ev) => pad.l + ((ev - minEv) / (maxEv - minEv)) * pw;
  const toY = (db) => pad.t + ph - ((db - minSnr) / (maxSnr - minSnr)) * ph;

  // Grid & labels
  ctx.strokeStyle = "rgba(255,255,255,0.07)";
  ctx.lineWidth = 1;
  ctx.font = "10.5px ui-monospace, monospace";
  ctx.fillStyle = "#8b93a6";

  for (let ev = Math.ceil(minEv / 2) * 2; ev <= 0; ev += 2) {
    const px = toX(ev);
    ctx.beginPath(); ctx.moveTo(px, pad.t); ctx.lineTo(px, pad.t + ph); ctx.stroke();
    ctx.textAlign = "center";
    ctx.fillText(`${ev} EV`, px, pad.t + ph + 14);
  }
  for (let db = Math.ceil(minSnr / 10) * 10; db <= maxSnr; db += 10) {
    const py = toY(db);
    ctx.beginPath(); ctx.moveTo(pad.l, py); ctx.lineTo(pad.l + pw, py); ctx.stroke();
    ctx.textAlign = "right";
    ctx.fillText(`${db}`, pad.l - 6, py + 3);
  }

  // Quality threshold lines (20 dB Acceptable, 30 dB Clean)
  for (const [db, lbl, color] of [
    [20, "20 dB (Acceptable)", "rgba(251, 191, 36, 0.35)"],
    [30, "30 dB (Clean)", "rgba(74, 222, 128, 0.35)"],
  ]) {
    if (db >= minSnr && db <= maxSnr) {
      const py = toY(db);
      ctx.save();
      ctx.setLineDash([4, 4]);
      ctx.strokeStyle = color;
      ctx.beginPath(); ctx.moveTo(pad.l, py); ctx.lineTo(pad.l + pw, py); ctx.stroke();
      ctx.fillStyle = color.replace("0.35", "0.75");
      ctx.textAlign = "left";
      ctx.fillText(lbl, pad.l + 6, py - 4);
      ctx.restore();
    }
  }

  // Curves
  for (const ch of channels) {
    if (!noiseState.visible[ch.name]) continue;
    const pts = (ch.ptc_points || []).slice().sort((a, b) => a.ev_below_clip - b.ev_below_clip);
    if (!pts.length) continue;
    const col = CHANNEL_COLORS[ch.name] || "#e5e7eb";
    ctx.strokeStyle = col;
    ctx.lineWidth = 1.8;
    ctx.beginPath();
    pts.forEach((pt, idx) => {
      const px = toX(pt.ev_below_clip);
      const py = toY(pt.snr_db);
      if (idx === 0) ctx.moveTo(px, py);
      else ctx.lineTo(px, py);
    });
    ctx.stroke();

    ctx.fillStyle = col;
    for (const pt of pts) {
      ctx.beginPath();
      ctx.arc(toX(pt.ev_below_clip), toY(pt.snr_db), 2.5, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  ctx.fillStyle = "#9aa3b5";
  ctx.font = "11px system-ui, sans-serif";
  ctx.textAlign = "center";
  ctx.fillText("Exposure Below Clip (EV)", pad.l + pw / 2, h - 5);
  ctx.save();
  ctx.translate(13, pad.t + ph / 2);
  ctx.rotate(-Math.PI / 2);
  ctx.fillText("SNR (dB)", 0, 0);
  ctx.restore();
}

function renderTables(data) {
  // 1. Model table
  const modelBody = document.getElementById("noise-model-tbody");
  if (modelBody) {
    modelBody.innerHTML = (data.channels || [])
      .map((ch) => {
        const col = CHANNEL_COLORS[ch.name] || "#e5e7eb";
        return `
          <tr>
            <td style="color:${col};font-weight:700">${escapeHtml(ch.name)}</td>
            <td>${Number(ch.read_noise_dn ?? 0).toFixed(3)}</td>
            <td>${Number(ch.gain_dn_per_e ?? 0).toFixed(5)}</td>
            <td>${ch.full_well_e > 0 ? formatNumber(Math.round(ch.full_well_e)) : "—"}</td>
            <td><strong>${Number(ch.dynamic_range_ev ?? 0).toFixed(2)}</strong></td>
            <td>${Number(ch.snr_shadow_db ?? 0).toFixed(1)} / ${Number(ch.snr_midtone_db ?? 0).toFixed(1)} / ${Number(ch.snr_highlight_db ?? 0).toFixed(1)} dB</td>
            <td>${Number(ch.fit_r2 ?? 0).toFixed(4)}</td>
          </tr>`;
      })
      .join("");
  }

  // 2. Hot pixels table
  const out = data.outliers || {};
  const sumEl = document.getElementById("noise-hot-summary");
  if (sumEl) {
    sumEl.textContent = `${formatNumber(out.hot_pixel_count ?? 0)} hot (> +${Number(out.hot_threshold_dn ?? 0).toFixed(0)} DN) · ${formatNumber(out.dead_pixel_count ?? 0)} dead`;
  }
  const hotBody = document.getElementById("noise-hot-tbody");
  if (hotBody) {
    const rows = out.top_hot_pixels || [];
    if (rows.length === 0) {
      hotBody.innerHTML = `<tr><td colspan="4" class="muted-sm" style="text-align:center;padding:14px">No isolated hot-pixel outliers detected above threshold</td></tr>`;
    } else {
      hotBody.innerHTML = rows
        .map((hp) => {
          const col = CHANNEL_COLORS[hp.channel] || "#e5e7eb";
          return `
            <tr class="clickable-row" data-hx="${hp.x}" data-hy="${hp.y}" title="Inspect patch around (${hp.x}, ${hp.y})">
              <td>(${hp.x}, ${hp.y})</td>
              <td style="color:${col};font-weight:700">${escapeHtml(hp.channel)}</td>
              <td>${formatNumber(hp.raw_dn)}</td>
              <td>+${formatNumber(Math.round(hp.excess_dn))} DN</td>
            </tr>`;
        })
        .join("");

      hotBody.querySelectorAll("tr.clickable-row").forEach((tr) => {
        tr.addEventListener("click", () => {
          const x = Number(tr.dataset.hx);
          const y = Number(tr.dataset.hy);
          inspectPatchAt(x, y);
        });
      });
    }
  }
}

function renderPresets(data) {
  const bar = document.getElementById("noise-presets-bar");
  if (!bar) return;
  const presets = data.presets || [];
  if (!presets.length) {
    bar.innerHTML = `<span class="muted-sm">Click any region on the heatmap to inspect local raw noise</span>`;
    return;
  }
  bar.innerHTML =
    `<span class="control-label">Quiet Patches</span>` +
    presets
      .map(
        (p) => `
        <button class="btn btn-sm btn-secondary noise-preset-btn" type="button" data-px="${p.x}" data-py="${p.y}">
          ${escapeHtml(p.label)} <span class="mono muted-sm">(σ=${Number(p.noise_std_dn).toFixed(1)})</span>
        </button>`
      )
      .join("");

  bar.querySelectorAll(".noise-preset-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      inspectPatchAt(Number(btn.dataset.px), Number(btn.dataset.py));
    });
  });
}

function refreshNoiseMap() {
  const img = document.getElementById("noise-map-img");
  if (!img || !noiseState.fileId) return;
  img.src =
    `/api/dng/raw/noise-map?file=${encodeURIComponent(noiseState.fileId)}` +
    `&metric=${encodeURIComponent(noiseState.metric)}&out_w=640`;
}

function updateMapMarker() {
  const marker = document.getElementById("noise-map-marker");
  if (!marker || !noiseState.data) return;
  const w = noiseState.data.width || 1;
  const h = noiseState.data.height || 1;
  const leftPct = (noiseState.patchX / w) * 100;
  const topPct = (noiseState.patchY / h) * 100;
  const boxW = Math.max(3.5, (noiseState.patchSize / w) * 100);
  const boxH = Math.max(3.5, (noiseState.patchSize / h) * 100);
  marker.style.left = `${Math.max(0, Math.min(100 - boxW, leftPct - boxW / 2)).toFixed(2)}%`;
  marker.style.top = `${Math.max(0, Math.min(100 - boxH, topPct - boxH / 2)).toFixed(2)}%`;
  marker.style.width = `${boxW.toFixed(2)}%`;
  marker.style.height = `${boxH.toFixed(2)}%`;
  marker.classList.remove("hidden");
}

async function inspectPatchAt(cx, cy) {
  if (!noiseState.fileId || !noiseState.data) return;
  const w = noiseState.data.width || 1;
  const h = noiseState.data.height || 1;
  noiseState.patchX = Math.max(0, Math.min(w - 1, Math.round(cx)));
  noiseState.patchY = Math.max(0, Math.min(h - 1, Math.round(cy)));
  updateMapMarker();

  const token = ++noiseState.patchToken;
  try {
    const patch = await apiGet(
      `/api/dng/raw/noise-patch?file=${encodeURIComponent(noiseState.fileId)}` +
        `&x=${noiseState.patchX}&y=${noiseState.patchY}&size=${noiseState.patchSize}`
    );
    if (token !== noiseState.patchToken) return;

    document.getElementById("noise-patch-coords").textContent =
      `(${patch.x}, ${patch.y}) · ${patch.width}×${patch.height} px`;
    document.getElementById("noise-patch-img").src = patch.residual_data_url;
    document.getElementById("noise-residual-scale").textContent =
      `95th |residual| = ±${Number(patch.residual_scale_dn ?? 0).toFixed(1)} DN`;

    const tbody = document.getElementById("noise-patch-tbody");
    tbody.innerHTML = (patch.channels || [])
      .map((ch) => {
        const col = CHANNEL_COLORS[ch.name] || "#e5e7eb";
        return `
          <tr>
            <td style="color:${col};font-weight:700">${escapeHtml(ch.name)}</td>
            <td>${Number(ch.mean_signal_dn ?? 0).toFixed(1)}</td>
            <td>${Number(ch.raw_std_dn ?? 0).toFixed(2)}</td>
            <td><strong>${Number(ch.noise_std_dn ?? 0).toFixed(2)}</strong></td>
            <td>${Number(ch.snr_db ?? 0).toFixed(1)} dB</td>
            <td>${ch.min_dn} / ${ch.max_dn}</td>
          </tr>`;
      })
      .join("");
  } catch (err) {
    if (token === noiseState.patchToken) {
      showToast(`Patch noise inspection failed: ${err.message}`, "error", 4000);
    }
  }
}

export function initNoiseTab() {
  if (noiseState.initialized) return;
  noiseState.initialized = true;

  // Channel visibility toggles
  document.querySelectorAll("#noise-ptc-channels .ch-toggle").forEach((btn) => {
    btn.addEventListener("click", () => {
      const ch = btn.dataset.ch;
      noiseState.visible[ch] = !noiseState.visible[ch];
      btn.classList.toggle("active", noiseState.visible[ch]);
      drawPtcChart();
      drawSnrChart();
    });
  });

  // Spatial noise map metric switcher
  document.querySelectorAll("#noise-map-metric .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#noise-map-metric .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      noiseState.metric = btn.dataset.metric;
      refreshNoiseMap();
    });
  });

  // Patch size selector
  document.querySelectorAll("#noise-patch-size .seg-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#noise-patch-size .seg-btn").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      noiseState.patchSize = Number(btn.dataset.size) || 64;
      inspectPatchAt(noiseState.patchX, noiseState.patchY);
    });
  });

  // Click on spatial noise map to pick patch
  const mapInner = document.getElementById("noise-map-inner");
  if (mapInner) {
    mapInner.addEventListener("click", (e) => {
      if (!noiseState.data) return;
      const img = document.getElementById("noise-map-img");
      const rect = img.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;
      const u = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
      const v = Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height));
      inspectPatchAt(u * noiseState.data.width, v * noiseState.data.height);
    });
  }

  window.addEventListener(
    "resize",
    debounce(() => {
      if (noiseState.data) {
        drawPtcChart();
        drawSnrChart();
      }
    }, 150)
  );
}

export async function loadNoiseTab(fileId, fileCache) {
  noiseState.fileId = fileId;
  const badge = document.getElementById("noise-loading-badge");

  if (!fileCache.noiseData) {
    badge?.classList.remove("hidden");
    try {
      fileCache.noiseData = await apiGet(`/api/dng/raw/noise?file=${encodeURIComponent(fileId)}`);
    } catch (err) {
      badge?.classList.add("hidden");
      showToast(`Noise analysis failed: ${err.message}`, "error", 5000);
      return;
    } finally {
      badge?.classList.add("hidden");
    }
  }

  noiseState.data = fileCache.noiseData;
  const ptcChEl = document.getElementById("noise-ptc-channels");
  if (ptcChEl) ptcChEl.classList.toggle("hidden", Boolean(noiseState.data.is_monochrome));
  document.getElementById("noise-analysis-ms").textContent =
    `Analyzed in ${Number(noiseState.data.analysis_ms ?? 0).toFixed(1)} ms`;

  renderSummaryCards(noiseState.data);
  drawPtcChart();
  drawSnrChart();
  renderPresets(noiseState.data);
  renderTables(noiseState.data);
  refreshNoiseMap();

  // Auto-inspect the quietest midtone (or shadow/center) patch on load
  const presets = noiseState.data.presets || [];
  const initial = presets.find((p) => p.id === "midtone") || presets[0];
  const ix = initial ? initial.x : Math.floor((noiseState.data.width || 0) / 2);
  const iy = initial ? initial.y : Math.floor((noiseState.data.height || 0) / 2);
  await inspectPatchAt(ix, iy);
}
