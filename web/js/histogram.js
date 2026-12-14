// HiDPI Canvas Histogram Renderer for Raw 4-Channel (R, G1, G2, B) & Output RGB Histograms

function setupCanvas(canvas) {
  const rect = canvas.getBoundingClientRect();
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const w = Math.max(240, Math.floor(rect.width || 480));
  const h = Math.max(120, Math.floor(rect.height || 180));
  if (canvas.width !== Math.floor(w * dpr) || canvas.height !== Math.floor(h * dpr)) {
    canvas.width = Math.floor(w * dpr);
    canvas.height = Math.floor(h * dpr);
  }
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return { ctx, w, h };
}

const RAW_CHANNEL_STYLE = {
  R:    { stroke: "#ef4444", fill: "rgba(239, 68, 68, 0.16)" },
  G1:   { stroke: "#22c55e", fill: "rgba(34, 197, 94, 0.14)" },
  G2:   { stroke: "#10b981", fill: "rgba(16, 185, 129, 0.12)" },
  B:    { stroke: "#3b82f6", fill: "rgba(59, 130, 246, 0.16)" },
  Mono: { stroke: "#e5e7eb", fill: "rgba(229, 231, 235, 0.20)" },
};

export function drawRawHistogram(canvas, stats, { scale = "log", visible = { R: true, G1: true, G2: true, B: true } } = {}) {
  if (!canvas || !stats) return;
  const { ctx, w, h } = setupCanvas(canvas);

  const padL = 10;
  const padR = 10;
  const padT = 18;
  const padB = 22;
  const plotW = w - padL - padR;
  const plotH = h - padT - padB;

  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = "#14161b";
  ctx.fillRect(0, 0, w, h);

  // Subtle horizontal & vertical grid
  ctx.strokeStyle = "#222630";
  ctx.lineWidth = 1;
  for (let i = 1; i < 4; i++) {
    const y = padT + (plotH * i) / 4;
    ctx.beginPath();
    ctx.moveTo(padL, y);
    ctx.lineTo(padL + plotW, y);
    ctx.stroke();
  }
  for (let i = 1; i < 4; i++) {
    const x = padL + (plotW * i) / 4;
    ctx.beginPath();
    ctx.moveTo(x, padT);
    ctx.lineTo(x, padT + plotH);
    ctx.stroke();
  }

  const histSource = scale === "log" ? stats.hist_log : stats.hist_linear;
  if (!histSource) return;

  const activeChannels =
    stats.is_monochrome || Array.isArray(histSource.Mono)
      ? ["Mono"].filter((ch) => Array.isArray(histSource[ch]))
      : ["R", "G1", "G2", "B"].filter((ch) => visible[ch] && Array.isArray(histSource[ch]));
  let maxVal = 0;
  for (const ch of activeChannels) {
    for (const v of histSource[ch]) {
      if (v > maxVal) maxVal = v;
    }
  }
  if (maxVal <= 0) maxVal = 1;

  // Draw each visible channel curve
  for (const ch of activeChannels) {
    const arr = histSource[ch];
    const n = arr.length;
    if (n < 2) continue;
    const style = RAW_CHANNEL_STYLE[ch];

    ctx.beginPath();
    ctx.moveTo(padL, padT + plotH);
    for (let i = 0; i < n; i++) {
      const x = padL + (i / (n - 1)) * plotW;
      const y = padT + plotH - (Math.max(0, arr[i]) / maxVal) * plotH;
      ctx.lineTo(x, y);
    }
    ctx.lineTo(padL + plotW, padT + plotH);
    ctx.closePath();
    ctx.fillStyle = style.fill;
    ctx.fill();

    ctx.beginPath();
    for (let i = 0; i < n; i++) {
      const x = padL + (i / (n - 1)) * plotW;
      const y = padT + plotH - (Math.max(0, arr[i]) / maxVal) * plotH;
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.strokeStyle = style.stroke;
    ctx.lineWidth = 1.6;
    ctx.stroke();
  }

  // BlackLevel & WhiteLevel vertical markers
  const edges = stats.hist_edges || [];
  const minEdge = edges.length ? edges[0] : 0;
  const maxEdge = edges.length > 1 ? edges[edges.length - 1] : Math.max(1, stats.white_level || 16383);
  const span = Math.max(1, maxEdge - minEdge);

  const bl = stats.black_level;
  let blMean = 0;
  if (Array.isArray(bl)) {
    const flat = Array.isArray(bl[0]) ? [...bl[0], ...(bl[1] || [])] : bl;
    blMean = flat.reduce((a, b) => a + Number(b || 0), 0) / Math.max(1, flat.length);
  }
  const wl = Number(stats.white_level || maxEdge);

  const drawMarker = (val, label, color, alignRight = false) => {
    const t = Math.max(0, Math.min(1, (val - minEdge) / span));
    const x = padL + t * plotW;
    ctx.save();
    ctx.setLineDash([4, 3]);
    ctx.strokeStyle = color;
    ctx.lineWidth = 1.25;
    ctx.beginPath();
    ctx.moveTo(x, padT - 2);
    ctx.lineTo(x, padT + plotH);
    ctx.stroke();
    ctx.setLineDash([]);
    ctx.fillStyle = color;
    ctx.font = "10px ui-monospace, SFMono-Regular, Menlo, monospace";
    ctx.textAlign = alignRight ? "right" : "left";
    ctx.fillText(label, alignRight ? x - 4 : x + 4, padT + 9);
    ctx.restore();
  };

  drawMarker(blMean, `Black ${Math.round(blMean)}`, "#f59e0b", false);
  drawMarker(wl, `White ${Math.round(wl)}`, "#e04f3e", true);

  // Bottom DN axis ticks
  ctx.fillStyle = "#687082";
  ctx.font = "10px ui-monospace, SFMono-Regular, Menlo, monospace";
  ctx.textAlign = "left";
  ctx.fillText(String(Math.round(minEdge)), padL, h - 6);
  ctx.textAlign = "center";
  ctx.fillText(String(Math.round((minEdge + maxEdge) / 2)), padL + plotW / 2, h - 6);
  ctx.textAlign = "right";
  ctx.fillText(`${Math.round(maxEdge)} DN`, padL + plotW, h - 6);
}

export function drawRgbHistogram(canvas, hist, { scale = "linear", isMonochrome = false } = {}) {
  if (!canvas || !hist) return;
  const { ctx, w, h } = setupCanvas(canvas);

  const padL = 8;
  const padR = 8;
  const padT = 10;
  const padB = 18;
  const plotW = w - padL - padR;
  const plotH = h - padT - padB;

  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = "#14161b";
  ctx.fillRect(0, 0, w, h);

  ctx.strokeStyle = "#222630";
  ctx.lineWidth = 1;
  for (let i = 1; i < 4; i++) {
    const x = padL + (plotW * i) / 4;
    ctx.beginPath();
    ctx.moveTo(x, padT);
    ctx.lineTo(x, padT + plotH);
    ctx.stroke();
  }

  const channels = isMonochrome
    ? [{ arr: hist.g || hist.r, stroke: "#e5e7eb", fill: "rgba(229, 231, 235, 0.24)" }].filter(
        (c) => Array.isArray(c.arr) && c.arr.length > 1
      )
    : [
        { arr: hist.r, stroke: "#ef4444", fill: "rgba(239, 68, 68, 0.22)" },
        { arr: hist.g, stroke: "#22c55e", fill: "rgba(34, 197, 94, 0.20)" },
        { arr: hist.b, stroke: "#3b82f6", fill: "rgba(59, 130, 246, 0.22)" },
      ].filter((c) => Array.isArray(c.arr) && c.arr.length > 1);

  const transform = (v) => (scale === "log" ? Math.log10(1 + Math.max(0, v)) : Math.max(0, v));

  let maxVal = 0;
  for (const c of channels) {
    for (const v of c.arr) {
      const tv = transform(v);
      if (tv > maxVal) maxVal = tv;
    }
  }
  if (maxVal <= 0) maxVal = 1;

  for (const c of channels) {
    const n = c.arr.length;
    ctx.beginPath();
    ctx.moveTo(padL, padT + plotH);
    for (let i = 0; i < n; i++) {
      const x = padL + (i / (n - 1)) * plotW;
      const y = padT + plotH - (transform(c.arr[i]) / maxVal) * plotH;
      ctx.lineTo(x, y);
    }
    ctx.lineTo(padL + plotW, padT + plotH);
    ctx.closePath();
    ctx.fillStyle = c.fill;
    ctx.fill();

    ctx.beginPath();
    for (let i = 0; i < n; i++) {
      const x = padL + (i / (n - 1)) * plotW;
      const y = padT + plotH - (transform(c.arr[i]) / maxVal) * plotH;
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.strokeStyle = c.stroke;
    ctx.lineWidth = 1.5;
    ctx.stroke();
  }

  ctx.fillStyle = "#687082";
  ctx.font = "10px ui-monospace, SFMono-Regular, Menlo, monospace";
  ctx.textAlign = "left";
  ctx.fillText("0", padL, h - 4);
  ctx.textAlign = "center";
  ctx.fillText("128", padL + plotW / 2, h - 4);
  ctx.textAlign = "right";
  ctx.fillText("255", padL + plotW, h - 4);
}
