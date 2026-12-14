// Tab 3: Embedded Previews Gallery, 3x3 Color Matrices, WB Bars, SVG ProfileToneCurve & Opcodes

import { apiPost, escapeHtml, formatBytes, formatHex } from "./utils.js";

export function initCalibrationTab() {
  // Stateless render driven by app.js
}

function renderPreviewsGallery(fileId, previews, onOpenLightbox) {
  const gallery = document.getElementById("previews-gallery");
  const badge = document.getElementById("preview-count-badge");
  badge.textContent = String(previews.length);

  if (!previews.length) {
    gallery.innerHTML = `<div class="loading-inline">No embedded JPEG/RGB previews found in this DNG.</div>`;
    return;
  }

  gallery.innerHTML = previews
    .map((p, idx) => {
      const dlName = `${(fileId || "dng").split("/").pop().replace(/\.dng$/i, "")}_${p.ifd_path.replace(/[^A-Za-z0-9_-]/g, "_")}.${p.is_jpeg ? "jpg" : "png"}`;
      return `
        <div class="preview-card">
          <div class="preview-thumb-wrap" data-preview-idx="${idx}" title="Click to inspect full resolution">
            <img src="${escapeHtml(p.image_url)}" alt="${escapeHtml(p.ifd_path)} preview" loading="lazy" />
            <span class="preview-badge-top">${escapeHtml(p.ifd_path)}</span>
            ${p.is_full_size ? `<span class="preview-badge-full">Full-Size</span>` : ""}
          </div>
          <div class="preview-card-footer">
            <div>
              <div class="preview-dims">${p.width} × ${p.height}</div>
              <div class="preview-size mono">${formatBytes(p.byte_length)} · ${formatHex(p.offset)}</div>
            </div>
            <a class="btn btn-xs btn-secondary" href="${escapeHtml(p.image_url)}" download="${escapeHtml(dlName)}">Download</a>
          </div>
        </div>`;
    })
    .join("");

  gallery.querySelectorAll(".preview-thumb-wrap").forEach((wrap) => {
    wrap.addEventListener("click", () => {
      const p = previews[Number(wrap.dataset.previewIdx)];
      if (!p || !onOpenLightbox) return;
      const dlName = `${(fileId || "dng").split("/").pop().replace(/\.dng$/i, "")}_${p.ifd_path.replace(/[^A-Za-z0-9_-]/g, "_")}.${p.is_jpeg ? "jpg" : "png"}`;
      const caption = `${p.ifd_path} · ${p.width}×${p.height} · ${formatBytes(p.byte_length)} @ ${formatHex(p.offset)}`;
      onOpenLightbox(p.image_url, caption, dlName);
    });
  });
}

function renderWbAndPhotometry(c) {
  const sub = document.getElementById("calib-profile-subtitle");
  const cctBadge = document.getElementById("calib-cct-badge");
  const container = document.getElementById("calib-wb-content");
  const isMono = Boolean(c.is_monochrome);

  sub.textContent = `${c.camera_model || "Camera"} · Profile: ${c.profile_name || (isMono ? "Monochrome LinearRaw" : "Embedded")} · DNG v${c.dng_version || "?"}`;
  if (isMono) {
    cctBadge.textContent = "Monochrome · LinearRaw";
  } else {
    const cct = Number.isFinite(c.estimated_cct) ? `${Math.round(c.estimated_cct)} K` : "— K";
    const tint = Number.isFinite(c.estimated_tint)
      ? `Tint ${c.estimated_tint >= 0 ? "+" : ""}${c.estimated_tint.toFixed(4)}`
      : "";
    cctBadge.textContent = tint ? `${cct} · ${tint}` : cct;
  }

  const gains = c.wb_gains || [1, 1, 1];
  const neutral = c.as_shot_neutral || [1, 1, 1];
  const maxGain = Math.max(2.5, ...gains.map((g) => Number(g) || 0));

  const channels = [
    { name: "Red", g: gains[0], n: neutral[0], color: "#ef4444" },
    { name: "Green", g: gains[1], n: neutral[1], color: "#22c55e" },
    { name: "Blue", g: gains[2], n: neutral[2], color: "#3b82f6" },
  ];

  const topBlockHtml = isMono
    ? `<div class="mono-banner">
        <strong>Monochrome LinearRaw Sensor</strong> (Photometric=${escapeHtml(c.photometric ?? 34892)}, SamplesPerPixel=${escapeHtml(c.samples_per_pixel ?? 1)}) — No Bayer CFA filter array, White Balance multipliers, or RGB ColorMatrix apply.
      </div>`
    : `<div class="wb-bars">${channels
        .map((ch) => {
          const pct = Math.min(100, Math.max(4, ((Number(ch.g) || 0) / maxGain) * 100));
          return `
            <div class="wb-bar-row">
              <span class="mono" style="color:${ch.color};font-weight:600">${ch.name}</span>
              <div class="wb-bar-track">
                <div class="wb-bar-fill" style="width:${pct.toFixed(1)}%;background:${ch.color}"></div>
              </div>
              <span class="mono" style="text-align:right">×${Number(ch.g || 0).toFixed(3)} <span class="muted-sm">(${Number(ch.n || 0).toFixed(3)})</span></span>
            </div>`;
        })
        .join("")}</div>`;

  const bl = c.black_level || [[0, 0], [0, 0]];
  const blFlat = Array.isArray(bl[0]) ? [...bl[0], ...(bl[1] || [])] : bl;
  const blStr = blFlat.map((v) => Number(v).toFixed(0)).join(", ");
  const cropStr =
    c.default_crop_size && c.default_crop_origin
      ? `${c.default_crop_size[0]}×${c.default_crop_size[1]} @ (${c.default_crop_origin[0]}, ${c.default_crop_origin[1]})`
      : "Full sensor";
  const activeStr = c.active_area ? `[${c.active_area.join(", ")}]` : "—";

  container.innerHTML = `
    ${topBlockHtml}
    <div class="calib-kv-grid">
      <div class="kv-box"><div class="k">BlackLevel (2×2)</div><div class="v">[${escapeHtml(blStr)}]</div></div>
      <div class="kv-box"><div class="k">WhiteLevel</div><div class="v">${Number(c.white_level ?? 0).toLocaleString()}</div></div>
      <div class="kv-box"><div class="k">BaselineExposure</div><div class="v">${Number(c.baseline_exposure ?? 0) >= 0 ? "+" : ""}${Number(c.baseline_exposure ?? 0).toFixed(2)} EV</div></div>
      <div class="kv-box"><div class="k">${isMono ? "Colorimetry" : "Interp Weight"}</div><div class="v">${isMono ? "N/A (Monochrome)" : Number(c.interp_weight ?? 0).toFixed(3)}</div></div>
      <div class="kv-box"><div class="k">${isMono ? "Sensor / Bit Depth" : "CFA / Bit Depth"}</div><div class="v">${escapeHtml(isMono ? "Mono (LinearRaw)" : c.cfa_string || "?")} · ${c.bits_per_sample || "?"}-bit</div></div>
      <div class="kv-box"><div class="k">DefaultCrop</div><div class="v">${escapeHtml(cropStr)}</div></div>
      <div class="kv-box"><div class="k">ActiveArea</div><div class="v">${escapeHtml(activeStr)}</div></div>
      <div class="kv-box"><div class="k">Linearization LUT</div><div class="v">${c.has_linearization_table ? "Present" : "None (Linear)"}</div></div>
    </div>
  `;
}

function renderToneCurveSvg(c) {
  const wrap = document.getElementById("calib-tone-svg-wrap");
  const sub = document.getElementById("calib-tone-subtitle");
  const pts = Array.isArray(c.profile_tone_curve) && c.profile_tone_curve.length >= 2
    ? c.profile_tone_curve
    : [[0, 0], [1, 1]];

  const isDefault = pts.length === 2 && pts[0][0] === 0 && pts[0][1] === 0 && pts[1][0] === 1 && pts[1][1] === 1;
  sub.textContent = isDefault
    ? "Linear identity (no custom ProfileToneCurve embedded)"
    : `${pts.length} control knots embedded in DNG ProfileToneCurve`;

  const W = 440;
  const H = 210;
  const padL = 34;
  const padR = 14;
  const padT = 12;
  const padB = 24;
  const plotW = W - padL - padR;
  const plotH = H - padT - padB;

  const toX = (v) => padL + Math.max(0, Math.min(1, v)) * plotW;
  const toY = (v) => padT + (1 - Math.max(0, Math.min(1, v))) * plotH;

  const polyPts = pts.map(([x, y]) => `${toX(x).toFixed(1)},${toY(y).toFixed(1)}`).join(" ");
  const areaPts = `${toX(0).toFixed(1)},${toY(0).toFixed(1)} ${polyPts} ${toX(1).toFixed(1)},${toY(0).toFixed(1)}`;

  const gridLines = [0, 0.25, 0.5, 0.75, 1.0]
    .map((v) => {
      const x = toX(v).toFixed(1);
      const y = toY(v).toFixed(1);
      return `
        <line x1="${x}" y1="${padT}" x2="${x}" y2="${padT + plotH}" stroke="#252932" stroke-width="1" />
        <line x1="${padL}" y1="${y}" x2="${padL + plotW}" y2="${y}" stroke="#252932" stroke-width="1" />
        <text x="${x}" y="${H - 6}" fill="#687082" font-size="9.5" text-anchor="middle" font-family="monospace">${v.toFixed(2)}</text>
        <text x="${padL - 6}" y="${Number(y) + 3}" fill="#687082" font-size="9.5" text-anchor="end" font-family="monospace">${v.toFixed(2)}</text>`;
    })
    .join("");

  const knotDots =
    pts.length <= 40
      ? pts
          .map(
            ([x, y]) =>
              `<circle cx="${toX(x).toFixed(1)}" cy="${toY(y).toFixed(1)}" r="2.4" fill="#e04f3e" />`
          )
          .join("")
      : "";

  wrap.innerHTML = `
    <svg viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="ProfileToneCurve plot">
      <defs>
        <linearGradient id="toneFillGrad" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="#e04f3e" stop-opacity="0.32" />
          <stop offset="100%" stop-color="#e04f3e" stop-opacity="0.02" />
        </linearGradient>
      </defs>
      ${gridLines}
      <line x1="${toX(0)}" y1="${toY(0)}" x2="${toX(1)}" y2="${toY(1)}" stroke="#4b5563" stroke-dasharray="4 4" stroke-width="1.2" />
      <polygon points="${areaPts}" fill="url(#toneFillGrad)" />
      <polyline points="${polyPts}" fill="none" stroke="#e04f3e" stroke-width="2.2" stroke-linejoin="round" />
      ${knotDots}
    </svg>`;
}

function matrixCardHtml(title, subtitle, mat) {
  if (!mat || !Array.isArray(mat) || mat.length === 0) return "";
  const rowsHtml = mat
    .map(
      (row) =>
        `<tr>${row
          .map((val) => {
            const num = Number(val);
            const cls = !Number.isFinite(num) ? "" : num < 0 ? "neg" : num > 0 ? "pos" : "";
            return `<td class="${cls}">${Number.isFinite(num) ? num.toFixed(4) : "—"}</td>`;
          })
          .join("")}</tr>`
    )
    .join("");

  return `
    <div class="matrix-card">
      <div class="matrix-card-head">
        <span class="matrix-card-title">${escapeHtml(title)}</span>
        <span class="matrix-card-sub">${escapeHtml(subtitle)}</span>
      </div>
      <table class="matrix-table"><tbody>${rowsHtml}</tbody></table>
    </div>`;
}

function renderMatrices(c) {
  const grid = document.getElementById("calib-matrices-grid");
  const sub = document.getElementById("calib-illuminant-subtitle");

  if (c.is_monochrome) {
    sub.textContent = "Monochrome sensor — no ColorMatrix / ForwardMatrix colorimetric transform";
    grid.innerHTML = `<div class="loading-inline">Monochrome LinearRaw DNGs contain a single achromatic luminance plane without RGB ColorMatrix or ForwardMatrix transforms.</div>`;
    return;
  }

  const il1 = c.illuminant1 || {};
  const il2 = c.illuminant2 || {};
  sub.textContent = `Illuminant 1: ${il1.name || "?"} (${Math.round(il1.cct || 0)} K) · Illuminant 2: ${il2.name || "?"} (${Math.round(il2.cct || 0)} K)`;

  const cards = [
    matrixCardHtml("ColorMatrix1", `${il1.name || "Illum 1"} · XYZ → Cam`, c.color_matrix1),
    matrixCardHtml("ColorMatrix2", `${il2.name || "Illum 2"} · XYZ → Cam`, c.color_matrix2),
    matrixCardHtml("Camera → Linear sRGB", "Calibrated 3×3 (D65)", c.camera_to_srgb),
    matrixCardHtml("Camera → Display P3", "Calibrated 3×3 (D65)", c.camera_to_p3),
    matrixCardHtml("Camera → XYZ (D50)", "PCS Interpolated", c.camera_to_xyz_d50),
    matrixCardHtml("ForwardMatrix1", il1.name || "Illum 1", c.forward_matrix1),
    matrixCardHtml("ForwardMatrix2", il2.name || "Illum 2", c.forward_matrix2),
  ].filter(Boolean);

  grid.innerHTML = cards.length
    ? cards.join("")
    : `<div class="loading-inline">No color calibration matrices available.</div>`;
}

function isWarpOpcode(op) {
  return (
    op &&
    (Number(op.id) === 1 || Number(op.id) === 2) &&
    op.params &&
    Array.isArray(op.params.planes) &&
    op.params.planes.length > 0 &&
    Array.isArray(op.params.center) &&
    op.params.center.length >= 2
  );
}

function evalWarpOpcodePoint(op, planeIdx, xd, yd, sw, sh) {
  const planes = op.params.planes;
  const pl = planes[Math.min(Math.max(0, planeIdx), planes.length - 1)] || planes[0];
  const center = op.params.center;
  const cx = Number(center[0]) * sw;
  const cy = Number(center[1]) * sh;
  const mx = Math.max(cx, sw - cx);
  const my = Math.max(cy, sh - cy);
  const m = Math.hypot(mx, my);
  if (m <= 0) return [xd, yd];

  const dx = (xd - cx) / m;
  const dy = (yd - cy) / m;
  const kr = pl.kr || [1, 0, 0, 0];
  const kr0 = Number(kr[0] ?? 1);
  const kr1 = Number(kr[1] ?? 0);
  const kr2 = Number(kr[2] ?? 0);
  const kr3 = Number(kr[3] ?? 0);

  if (Number(op.id) === 1) {
    // WarpRectilinear (DNG Spec Ch. 7)
    const kt = pl.kt || [0, 0];
    const kt0 = Number(kt[0] ?? 0);
    const kt1 = Number(kt[1] ?? 0);
    const r2 = dx * dx + dy * dy;
    const f = kr0 + r2 * (kr1 + r2 * (kr2 + r2 * kr3));
    const twoDxDy = 2 * dx * dy;
    const dxT = kt0 * twoDxDy + kt1 * (r2 + 2 * dx * dx);
    const dyT = kt1 * twoDxDy + kt0 * (r2 + 2 * dy * dy);
    return [cx + m * (f * dx + dxT), cy + m * (f * dy + dyT)];
  } else {
    // WarpFisheye (DNG Spec Ch. 7)
    const r = Math.hypot(dx, dy);
    if (r <= 1e-12) return [cx, cy];
    const t = Math.atan(r);
    const t2 = t * t;
    const rSrc = t * (kr0 + t2 * (kr1 + t2 * (kr2 + t2 * kr3)));
    const s = rSrc / r;
    return [cx + m * s * dx, cy + m * s * dy];
  }
}

const warpBgCache = new Map();

function fwdOrientPoint(x, y, w, h, orientation) {
  switch (orientation) {
    case 2: return [w - x, y];
    case 3: return [w - x, h - y];
    case 4: return [x, h - y];
    case 5: return [y, x];
    case 6: return [h - y, x];
    case 7: return [h - y, w - x];
    case 8: return [y, w - x];
    default: return [x, y];
  }
}

async function fetchWarpBackdropImage(fileId, kind) {
  const key = `${fileId}::${kind}`;
  if (warpBgCache.has(key)) return warpBgCache.get(key);

  const data = await apiPost("/api/dng/pipeline/render", {
    file: fileId,
    engine: "julia",
    stage: "final",
    demosaic: "half",
    wb_mode: "as_shot",
    exposure_ev: 0.0,
    apply_baseline_exposure: true,
    color_space: "srgb",
    tone_curve: "srgb",
    apply_crop: false,
    apply_warp: kind === "target",
    preview_max_dim: 900,
  });

  const img = await new Promise((resolve, reject) => {
    const el = new Image();
    el.onload = () => resolve(el);
    el.onerror = () => reject(new Error("Failed to decode preview image"));
    el.src = data.image_data_url;
  });

  if (warpBgCache.size > 12) warpBgCache.clear();
  warpBgCache.set(key, img);
  return img;
}

function drawWarpVectorField(
  canvas,
  op,
  calib,
  { planeMode = "1", scale = 1, bgMode = "black", bgImage = null } = {}
) {
  let sw = 3000;
  let sh = 2000;
  if (Array.isArray(calib.active_area) && calib.active_area.length === 4) {
    const aw = Number(calib.active_area[3]) - Number(calib.active_area[1]);
    const ah = Number(calib.active_area[2]) - Number(calib.active_area[0]);
    if (aw > 0 && ah > 0) {
      sw = aw;
      sh = ah;
    }
  } else if (Array.isArray(calib.default_crop_size) && calib.default_crop_size.length === 2) {
    const cw = Number(calib.default_crop_size[0]);
    const ch = Number(calib.default_crop_size[1]);
    if (cw > 0 && ch > 0) {
      sw = cw;
      sh = ch;
    }
  }

  const orient = Number(calib.orientation || 1);
  const rotated = orient >= 5 && orient <= 8;
  const uw = rotated ? sh : sw;
  const uh = rotated ? sw : sh;
  const aspect = uw / uh;

  const maxSide = 680;
  const cssW = aspect >= 1 ? maxSide : Math.max(320, Math.round(maxSide * aspect));
  const cssH = aspect >= 1 ? Math.max(300, Math.round(maxSide / aspect)) : maxSide;
  const dpr = Math.min(2, window.devicePixelRatio || 1);
  canvas.width = Math.round(cssW * dpr);
  canvas.height = Math.round(cssH * dpr);

  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

  // Pure black background
  ctx.fillStyle = "#000000";
  ctx.fillRect(0, 0, cssW, cssH);

  const pad = 34;
  const innerW = cssW - pad * 2;
  const innerH = cssH - pad * 2;
  const pxPerUX = innerW / uw;
  const pxPerUY = innerH / uh;

  const toCanvas = (sx, sy) => {
    const [ux, uy] = fwdOrientPoint(sx, sy, sw, sh, orient);
    return [pad + ux * pxPerUX, pad + uy * pxPerUY];
  };

  // Optional Source (unwarped) or Target (warped) image backdrop inside the frame
  const hasPhoto = (bgMode === "source" || bgMode === "target") && bgImage;
  if (hasPhoto) {
    ctx.drawImage(bgImage, pad, pad, innerW, innerH);
    ctx.fillStyle = "rgba(0, 0, 0, 0.28)";
    ctx.fillRect(pad, pad, innerW, innerH);
  }

  // Solid rectangle: Target (resulting) image border
  ctx.strokeStyle = hasPhoto ? "rgba(255, 255, 255, 0.72)" : "rgba(255, 255, 255, 0.34)";
  ctx.lineWidth = 1.25;
  ctx.strokeRect(pad + 0.5, pad + 0.5, innerW - 1, innerH - 1);

  const isCaDiff = planeMode === "ca_rb" && op.params.planes.length >= 3;
  const planeIdx = isCaDiff ? 1 : Math.min(Number(planeMode) || 0, op.params.planes.length - 1);

  // Dashed curve: Source footprint (where target border pixels originate before warping)
  if (!isCaDiff) {
    const segs = 48;
    ctx.save();
    ctx.strokeStyle = "#38bdf8";
    ctx.lineWidth = 1.4;
    ctx.setLineDash([5, 4]);
    ctx.beginPath();
    let started = false;
    const addEdgePt = (xd, yd) => {
      const [xs, ys] = evalWarpOpcodePoint(op, planeIdx, xd, yd, sw, sh);
      const [px, py] = toCanvas(xs, ys);
      if (!started) {
        ctx.moveTo(px, py);
        started = true;
      } else {
        ctx.lineTo(px, py);
      }
    };
    for (let i = 0; i <= segs; i++) addEdgePt((i / segs) * sw, 0);
    for (let i = 1; i <= segs; i++) addEdgePt(sw, (i / segs) * sh);
    for (let i = 1; i <= segs; i++) addEdgePt((1 - i / segs) * sw, sh);
    for (let i = 1; i <= segs; i++) addEdgePt(0, (1 - i / segs) * sh);
    ctx.closePath();
    ctx.stroke();
    ctx.restore();
  }

  // Subtle optical center crosshair
  const cxNorm = Number(op.params.center[0] ?? 0.5);
  const cyNorm = Number(op.params.center[1] ?? 0.5);
  const [cxPx, cyPx] = toCanvas(cxNorm * sw, cyNorm * sh);
  ctx.strokeStyle = hasPhoto ? "rgba(255, 255, 255, 0.55)" : "rgba(255, 255, 255, 0.32)";
  ctx.lineWidth = 1;
  ctx.beginPath();
  ctx.moveTo(cxPx - 8, cyPx);
  ctx.lineTo(cxPx + 8, cyPx);
  ctx.moveTo(cxPx, cyPx - 8);
  ctx.lineTo(cxPx, cyPx + 8);
  ctx.stroke();

  const cols = sw >= sh ? 17 : 11;
  const rawRows = Math.max(7, Math.round(cols * (sh / sw)));
  const rows = rawRows % 2 === 0 ? rawRows + 1 : rawRows;

  let maxSensorDisp = 0;
  let radialSignSum = 0;
  const vectors = [];

  for (let r = 0; r < rows; r++) {
    const vNorm = rows > 1 ? r / (rows - 1) : 0.5;
    const yd = vNorm * sh;
    for (let c = 0; c < cols; c++) {
      const uNorm = cols > 1 ? c / (cols - 1) : 0.5;
      const xd = uNorm * sw;

      if (isCaDiff) {
        const [xr, yr] = evalWarpOpcodePoint(op, 0, xd, yd, sw, sh);
        const [xb, yb] = evalWarpOpcodePoint(op, 2, xd, yd, sw, sh);
        const dxs = xb - xr;
        const dys = yb - yr;
        const mag = Math.hypot(dxs, dys);
        if (mag > maxSensorDisp) maxSensorDisp = mag;
        const [x0, y0] = toCanvas(xd, yd);
        const [x1, y1] = toCanvas(xd + dxs * scale, yd + dys * scale);
        vectors.push({ x0, y0, x1, y1 });
      } else {
        const [xs, ys] = evalWarpOpcodePoint(op, planeIdx, xd, yd, sw, sh);
        const dxs = xd - xs;
        const dys = yd - ys;
        const mag = Math.hypot(dxs, dys);
        if (mag > maxSensorDisp) maxSensorDisp = mag;
        radialSignSum += dxs * (xd - cxNorm * sw) + dys * (yd - cyNorm * sh);
        // Arrow runs source -> target (at 1x: tail is exact source (xs,ys), tip lands on target (xd,yd))
        const [x0, y0] = toCanvas(xd - dxs * scale, yd - dys * scale);
        const [x1, y1] = toCanvas(xd, yd);
        vectors.push({ x0, y0, x1, y1 });
      }
    }
  }

  // Draw crisp white vector arrows (with subtle shadow on photos for legibility)
  ctx.save();
  ctx.strokeStyle = "#ffffff";
  ctx.fillStyle = "#ffffff";
  ctx.lineWidth = hasPhoto ? 1.55 : 1.4;
  ctx.lineCap = "round";
  if (hasPhoto) {
    ctx.shadowColor = "rgba(0, 0, 0, 0.85)";
    ctx.shadowBlur = 3;
  }

  for (const vec of vectors) {
    const vx = vec.x1 - vec.x0;
    const vy = vec.y1 - vec.y0;
    const len = Math.hypot(vx, vy);
    if (len < 1.2) {
      ctx.beginPath();
      ctx.arc(vec.x1, vec.y1, 1.6, 0, Math.PI * 2);
      ctx.fill();
      continue;
    }

    const angle = Math.atan2(vy, vx);
    const headLen = Math.min(7.5, Math.max(3.5, len * 0.34));
    const headAngle = 0.48;

    const shaftEndX = vec.x1 - Math.cos(angle) * (headLen * 0.65);
    const shaftEndY = vec.y1 - Math.sin(angle) * (headLen * 0.65);
    ctx.beginPath();
    ctx.moveTo(vec.x0, vec.y0);
    ctx.lineTo(shaftEndX, shaftEndY);
    ctx.stroke();

    ctx.beginPath();
    ctx.moveTo(vec.x1, vec.y1);
    ctx.lineTo(
      vec.x1 - headLen * Math.cos(angle - headAngle),
      vec.y1 - headLen * Math.sin(angle - headAngle)
    );
    ctx.lineTo(
      vec.x1 - headLen * Math.cos(angle + headAngle),
      vec.y1 - headLen * Math.sin(angle + headAngle)
    );
    ctx.closePath();
    ctx.fill();
  }
  ctx.restore();

  const halfDiag = Math.hypot(sw * 0.5, sh * 0.5);
  const pctDiag = halfDiag > 0 ? (100 * maxSensorDisp) / halfDiag : 0;
  const kindLabel = isCaDiff
    ? "Lateral CA (R−B)"
    : maxSensorDisp < 0.5
      ? "Near-identity"
      : radialSignSum >= 0
        ? "Barrel correction (outward)"
        : "Pincushion correction (inward)";

  return {
    maxSensorDisp,
    pctDiag,
    kindLabel,
    sw,
    sh,
    cxNorm,
    cyNorm,
    isCaDiff,
  };
}

function renderOpcodes(c, fileId, onOpenLightbox) {
  const grid = document.getElementById("calib-opcodes-grid");
  const badge = document.getElementById("opcode-total-badge");
  const opcodes = c.opcodes || {};
  const lists = ["OpcodeList1", "OpcodeList2", "OpcodeList3"];

  let total = 0;
  for (const k of lists) total += (opcodes[k] || []).length;
  badge.textContent = String(total);

  const warpRefs = [];

  grid.innerHTML = lists
    .map((key) => {
      const items = opcodes[key] || [];
      const hasWarp = items.some(isWarpOpcode);
      const body =
        items.length === 0
          ? `<div class="muted-sm" style="margin-top:8px">Empty (0 opcodes)</div>`
          : items
              .map((op, opIdx) => {
                const paramsHtml =
                  op.params && Object.keys(op.params).length > 0
                    ? `<pre class="opcode-params-pre">${escapeHtml(JSON.stringify(op.params, null, 2))}</pre>`
                    : "";

                if (isWarpOpcode(op)) {
                  const wid = `warp-vis-${key}-${opIdx}`;
                  const nPlanes = op.params.planes.length;
                  const defaultPlane = nPlanes >= 2 ? "1" : "0";
                  warpRefs.push({ wid, op, key, defaultPlane });

                  const planeOpts =
                    nPlanes >= 3
                      ? `
                        <option value="1" selected>Plane 1 (G)</option>
                        <option value="0">Plane 0 (R)</option>
                        <option value="2">Plane 2 (B)</option>
                        <option value="ca_rb">Chromatic Δ (R−B)</option>
                      `
                      : `<option value="0" selected>${c.is_monochrome ? "Plane 0 (Mono)" : "Plane 0"}</option>`;

                  return `
                    <div class="opcode-item opcode-item-warp">
                      <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
                        <strong class="mono">#${escapeHtml(op.id)} ${escapeHtml(op.name || "Unknown")}</strong>
                        <span class="count-badge">v${escapeHtml(op.version || "?")} · ${op.param_bytes ?? 0} B · Flags ${escapeHtml(op.flags ?? 0)}</span>
                      </div>
                      <div class="opcode-warp-layout">
                        <div class="warp-vis-col">
                          <div class="warp-vis-toolbar">
                            <span class="control-label">Vector Field</span>
                            <select class="compact-select" id="${wid}-bg" aria-label="Vector field backdrop">
                              <option value="black" selected>Black (Vectors Only)</option>
                              <option value="source">Source Image (Unwarped)</option>
                              <option value="target">Target Image (Warped)</option>
                            </select>
                            <select class="compact-select" id="${wid}-plane" aria-label="Warp plane">${planeOpts}</select>
                            <select class="compact-select" id="${wid}-scale" aria-label="Vector arrow scale">
                              <option value="1" selected>1× (True)</option>
                              <option value="2">2×</option>
                              <option value="5">5×</option>
                              <option value="10">10×</option>
                              <option value="25">25×</option>
                              <option value="50">50×</option>
                            </select>
                            <button class="btn btn-xs btn-secondary" id="${wid}-dl" type="button">Download PNG</button>
                          </div>
                          <div class="warp-canvas-wrap" title="Click to inspect full-size in lightbox">
                            <canvas id="${wid}-canvas" class="warp-vector-canvas"></canvas>
                          </div>
                          <div id="${wid}-legend" class="warp-vis-legend muted-sm">
                            <span class="warp-legend-item"><span class="warp-swatch-solid"></span>Target (output) border</span>
                            <span class="warp-legend-item"><span class="warp-swatch-dashed"></span>Source footprint (pre-warp)</span>
                            <span class="warp-legend-item">→ Arrows: source → target</span>
                          </div>
                          <div id="${wid}-stats" class="warp-vis-stats mono muted-sm"></div>
                        </div>
                        <div class="warp-params-col">
                          <div class="muted-sm" style="margin-bottom:4px">Raw Decoded Parameters</div>
                          ${paramsHtml}
                        </div>
                      </div>
                    </div>`;
                }

                return `
                  <div class="opcode-item">
                    <div style="display:flex;justify-content:space-between;align-items:center;gap:6px">
                      <strong class="mono">#${escapeHtml(op.id)} ${escapeHtml(op.name || "Unknown")}</strong>
                      <span class="count-badge">v${escapeHtml(op.version || "?")} · ${op.param_bytes ?? 0} B</span>
                    </div>
                    <div class="muted-sm mono" style="margin-top:3px">Flags: ${escapeHtml(op.flags ?? 0)}</div>
                    ${paramsHtml}
                  </div>`;
              })
              .join("");

      return `
        <div class="opcode-list-card${hasWarp ? " has-warp" : ""}">
          <div style="display:flex;justify-content:space-between;align-items:center">
            <strong class="mono">${key}</strong>
            <span class="count-badge">${items.length}</span>
          </div>
          ${body}
        </div>`;
    })
    .join("");

  // Wire up and draw each warp vector field canvas
  for (const ref of warpRefs) {
    const canvas = document.getElementById(`${ref.wid}-canvas`);
    const bgSel = document.getElementById(`${ref.wid}-bg`);
    const planeSel = document.getElementById(`${ref.wid}-plane`);
    const scaleSel = document.getElementById(`${ref.wid}-scale`);
    const legendEl = document.getElementById(`${ref.wid}-legend`);
    const statsEl = document.getElementById(`${ref.wid}-stats`);
    const dlBtn = document.getElementById(`${ref.wid}-dl`);
    if (!canvas) continue;

    let drawToken = 0;

    const redraw = async () => {
      const token = ++drawToken;
      const bgMode = bgSel ? bgSel.value : "black";
      const planeMode = planeSel ? planeSel.value : ref.defaultPlane;
      const scale = Number(scaleSel ? scaleSel.value : 1) || 1;
      let bgImage = null;

      if ((bgMode === "source" || bgMode === "target") && fileId) {
        const key = `${fileId}::${bgMode}`;
        if (warpBgCache.has(key)) {
          bgImage = warpBgCache.get(key);
        } else {
          if (statsEl) {
            statsEl.textContent = `Rendering ${bgMode === "source" ? "unwarped source" : "warped target"} image…`;
          }
          try {
            bgImage = await fetchWarpBackdropImage(fileId, bgMode);
          } catch (err) {
            if (token !== drawToken) return;
            if (statsEl) statsEl.textContent = `Could not load ${bgMode} backdrop: ${err.message}`;
            bgImage = null;
          }
          if (token !== drawToken) return;
        }
      }

      const info = drawWarpVectorField(canvas, ref.op, c, { planeMode, scale, bgMode, bgImage });
      if (legendEl) {
        legendEl.classList.toggle("hidden", info.isCaDiff);
      }
      if (statsEl) {
        statsEl.textContent =
          `${info.kindLabel} · Max Δ ${info.maxSensorDisp.toFixed(1)} px (${info.pctDiag.toFixed(2)}% diag) · ` +
          `Center (${info.cxNorm.toFixed(3)}, ${info.cyNorm.toFixed(3)}) · Sensor ${info.sw}×${info.sh} · Scale ${scale}×`;
      }
    };

    if (bgSel) {
      bgSel.addEventListener("change", redraw);
    }
    if (planeSel) {
      planeSel.addEventListener("change", () => {
        // Auto-boost scale when viewing subtle chromatic aberration (R-B)
        if (planeSel.value === "ca_rb" && scaleSel && Number(scaleSel.value) < 25) {
          scaleSel.value = "50";
        } else if (planeSel.value !== "ca_rb" && scaleSel && Number(scaleSel.value) >= 25) {
          scaleSel.value = "1";
        }
        redraw();
      });
    }
    if (scaleSel) {
      scaleSel.addEventListener("change", redraw);
    }

    const baseName = (fileId || "dng").split("/").pop().replace(/\.dng$/i, "");
    if (dlBtn) {
      dlBtn.addEventListener("click", () => {
        const a = document.createElement("a");
        a.href = canvas.toDataURL("image/png");
        a.download = `${baseName}_${ref.op.name || "warp"}_vectors.png`;
        a.click();
      });
    }

    canvas.addEventListener("click", () => {
      if (!onOpenLightbox) return;
      const scale = Number(scaleSel ? scaleSel.value : 1) || 1;
      const planeLabel = planeSel ? planeSel.options[planeSel.selectedIndex]?.text || "" : "";
      const bgLabel = bgSel ? bgSel.options[bgSel.selectedIndex]?.text || "" : "";
      const caption = `${ref.op.name || "Warp"} Vector Field · ${bgLabel} · ${planeLabel} · ${scale}× scale`;
      onOpenLightbox(canvas.toDataURL("image/png"), caption, `${baseName}_warp_vectors.png`);
    });

    redraw();
  }
}

export function renderCalibrationTab(fileId, previews, calib, { onOpenLightbox } = {}) {
  renderPreviewsGallery(fileId, previews, onOpenLightbox);
  renderWbAndPhotometry(calib);
  renderToneCurveSvg(calib);
  renderMatrices(calib);
  renderOpcodes(calib, fileId, onOpenLightbox);
}
