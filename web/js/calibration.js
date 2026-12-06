// Tab 3: Embedded Previews Gallery, 3x3 Color Matrices, WB Bars, SVG ProfileToneCurve & Opcodes

import { escapeHtml, formatBytes, formatHex } from "./utils.js";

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

  sub.textContent = `${c.camera_model || "Camera"} · Profile: ${c.profile_name || "Embedded"} · DNG v${c.dng_version || "?"}`;
  const cct = Number.isFinite(c.estimated_cct) ? `${Math.round(c.estimated_cct)} K` : "— K";
  const tint = Number.isFinite(c.estimated_tint)
    ? `Tint ${c.estimated_tint >= 0 ? "+" : ""}${c.estimated_tint.toFixed(4)}`
    : "";
  cctBadge.textContent = tint ? `${cct} · ${tint}` : cct;

  const gains = c.wb_gains || [1, 1, 1];
  const neutral = c.as_shot_neutral || [1, 1, 1];
  const maxGain = Math.max(2.5, ...gains.map((g) => Number(g) || 0));

  const channels = [
    { name: "Red", g: gains[0], n: neutral[0], color: "#ef4444" },
    { name: "Green", g: gains[1], n: neutral[1], color: "#22c55e" },
    { name: "Blue", g: gains[2], n: neutral[2], color: "#3b82f6" },
  ];

  const barsHtml = channels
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
    .join("");

  const bl = c.black_level || [[0, 0], [0, 0]];
  const blFlat = Array.isArray(bl[0]) ? [...bl[0], ...(bl[1] || [])] : bl;
  const blStr = blFlat.map((v) => Number(v).toFixed(0)).join(", ");
  const cropStr =
    c.default_crop_size && c.default_crop_origin
      ? `${c.default_crop_size[0]}×${c.default_crop_size[1]} @ (${c.default_crop_origin[0]}, ${c.default_crop_origin[1]})`
      : "Full sensor";
  const activeStr = c.active_area ? `[${c.active_area.join(", ")}]` : "—";

  container.innerHTML = `
    <div class="wb-bars">${barsHtml}</div>
    <div class="calib-kv-grid">
      <div class="kv-box"><div class="k">BlackLevel (2×2)</div><div class="v">[${escapeHtml(blStr)}]</div></div>
      <div class="kv-box"><div class="k">WhiteLevel</div><div class="v">${Number(c.white_level ?? 0).toLocaleString()}</div></div>
      <div class="kv-box"><div class="k">BaselineExposure</div><div class="v">${Number(c.baseline_exposure ?? 0) >= 0 ? "+" : ""}${Number(c.baseline_exposure ?? 0).toFixed(2)} EV</div></div>
      <div class="kv-box"><div class="k">Interp Weight</div><div class="v">${Number(c.interp_weight ?? 0).toFixed(3)}</div></div>
      <div class="kv-box"><div class="k">CFA / Bit Depth</div><div class="v">${escapeHtml(c.cfa_string || "?")} · ${c.bits_per_sample || "?"}-bit</div></div>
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

function renderOpcodes(c) {
  const grid = document.getElementById("calib-opcodes-grid");
  const badge = document.getElementById("opcode-total-badge");
  const opcodes = c.opcodes || {};
  const lists = ["OpcodeList1", "OpcodeList2", "OpcodeList3"];

  let total = 0;
  for (const k of lists) total += (opcodes[k] || []).length;
  badge.textContent = String(total);

  grid.innerHTML = lists
    .map((key) => {
      const items = opcodes[key] || [];
      const body =
        items.length === 0
          ? `<div class="muted-sm" style="margin-top:8px">Empty (0 opcodes)</div>`
          : items
              .map(
                (op) => `
              <div class="opcode-item">
                <div style="display:flex;justify-content:space-between;align-items:center;gap:6px">
                  <strong class="mono">#${escapeHtml(op.id)} ${escapeHtml(op.name || "Unknown")}</strong>
                  <span class="count-badge">v${escapeHtml(op.version || "?")} · ${op.param_bytes ?? 0} B</span>
                </div>
                <div class="muted-sm mono" style="margin-top:3px">Flags: ${escapeHtml(op.flags ?? 0)}</div>
                ${
                  op.params && Object.keys(op.params).length > 0
                    ? `<pre class="opcode-params-pre">${escapeHtml(JSON.stringify(op.params, null, 2))}</pre>`
                    : ""
                }
              </div>`
              )
              .join("");

      return `
        <div class="opcode-list-card">
          <div style="display:flex;justify-content:space-between;align-items:center">
            <strong class="mono">${key}</strong>
            <span class="count-badge">${items.length}</span>
          </div>
          ${body}
        </div>`;
    })
    .join("");
}

export function renderCalibrationTab(fileId, previews, calib, { onOpenLightbox } = {}) {
  renderPreviewsGallery(fileId, previews, onOpenLightbox);
  renderWbAndPhotometry(calib);
  renderToneCurveSvg(calib);
  renderMatrices(calib);
  renderOpcodes(calib);
}
