// Tab 7: C2PA Content Credentials Inspector (JUMBF, CBOR Claim, Assertions, Data Hash & X.509 Chain)

import { apiGet, escapeHtml, formatBytes, formatHex, formatNumber, showToast } from "./utils.js";

const c2paState = {
  initialized: false,
  fileId: null,
  data: null,
};

export function initC2paTab() {
  if (c2paState.initialized) return;
  c2paState.initialized = true;
}

function statusPill(ok, okLabel = "VERIFIED", failLabel = "FAILED") {
  if (ok === true) return `<span class="c2pa-badge ok">✓ ${escapeHtml(okLabel)}</span>`;
  if (ok === false) return `<span class="c2pa-badge fail">✕ ${escapeHtml(failLabel)}</span>`;
  return `<span class="c2pa-badge neutral">— N/A</span>`;
}

function renderAbsentState(fileId) {
  const emptyEl = document.getElementById("c2pa-empty-state");
  const contentEl = document.getElementById("c2pa-content");
  if (emptyEl) {
    emptyEl.classList.remove("hidden");
    const fnEl = document.getElementById("c2pa-empty-filename");
    if (fnEl) fnEl.textContent = fileId || "this DNG";
  }
  if (contentEl) contentEl.classList.add("hidden");
}

function renderVerificationHeader(data, onJumpToHex) {
  const banner = document.getElementById("c2pa-status-banner");
  const grid = document.getElementById("c2pa-verify-cards");
  const ver = data.verification || {};
  const clm = data.claim || {};
  const sig = data.signature || {};
  const dh = data.data_hash || {};
  const certs = data.certificates || [];
  const leaf = certs[0] || {};
  const leafSub = leaf.subject_fields || {};

  const ok = Boolean(ver.verified_locally);
  banner.className = `c2pa-banner ${ok ? "is-ok" : "is-fail"}`;
  banner.innerHTML = `
    <div class="c2pa-banner-main">
      <div class="c2pa-banner-title">
        ${statusPill(ok, "LOCAL CRYPTOGRAPHIC INTEGRITY VERIFIED", "CRYPTOGRAPHIC VERIFICATION FAILED")}
        <strong>${escapeHtml(clm.generator || "C2PA Manifest")}</strong>
      </div>
      <p class="c2pa-banner-note">${escapeHtml(ver.trust_anchor_note || "")}</p>
    </div>
    <div class="c2pa-banner-meta mono">
      <button class="offset-link" id="c2pa-jump-store" type="button" title="Inspect C2PA JUMBF store in Hex Viewer">
        ${escapeHtml(data.ifd_path || "IFD0")} · Tag ${escapeHtml(data.tag_id || "0xCD41")} @ ${formatHex(data.offset)}
      </button>
      <span>${formatBytes(data.byte_length)} · Verified in ${Number(data.parse_ms || 0).toFixed(1)} ms</span>
    </div>
  `;

  const jumpBtn = document.getElementById("c2pa-jump-store");
  if (jumpBtn && onJumpToHex) {
    jumpBtn.addEventListener("click", () => {
      onJumpToHex(data.offset, Math.min(2048, data.byte_length), "C2PA JUMBF Manifest Store", {
        start: data.offset,
        end: data.offset + data.byte_length,
      });
    });
  }

  const cards = [
    {
      label: "File Data Hash (c2pa.hash.data)",
      ok: ver.data_hash_ok,
      value: ver.data_hash_ok ? "SHA-256 Match" : "Hash Mismatch",
      sub: dh.alg
        ? `${String(dh.alg).toUpperCase()} · ${(dh.exclusions || []).length} exclusion(s) (${formatBytes(dh.excluded_bytes_total || 0)})`
        : "No data hash assertion",
    },
    {
      label: "Claim Assertions (c2pa.claim)",
      ok: ver.assertions_ok,
      value: `${ver.assertions_verified ?? 0} / ${ver.assertions_total ?? 0} Matched`,
      sub: `Hash: ${String(clm.alg || "sha256").toUpperCase()} · ${data.manifest_count || 1} manifest(s)`,
    },
    {
      label: "Hardware Signature (COSE_Sign1)",
      ok: ver.signature_ok,
      value: ver.signature_ok ? "Verified OK" : "Invalid Signature",
      sub: `${sig.alg_name || "Unknown"} · ${sig.signature_bytes || 0} B`,
    },
    {
      label: "X.509 Certificate Chain",
      ok: ver.cert_chain_ok,
      value: ver.cert_chain_ok ? `${certs.length} Cert(s) Linked` : "Chain Invalid",
      sub: leafSub.CN
        ? `${leafSub.CN}${leafSub.serialNumber ? ` (S/N ${leafSub.serialNumber})` : ""}`
        : ver.cert_chain_message || "—",
    },
  ];

  grid.innerHTML = cards
    .map(
      (c) => `
      <div class="stat-card c2pa-check-card ${c.ok ? "is-ok" : "is-fail"}">
        <div class="stat-card-label" style="display:flex;justify-content:space-between;align-items:center;gap:6px">
          <span>${escapeHtml(c.label)}</span>
          ${statusPill(c.ok, "OK", "FAIL")}
        </div>
        <div class="stat-card-value">${escapeHtml(c.value)}</div>
        <div class="stat-card-sub" title="${escapeHtml(c.sub)}">${escapeHtml(c.sub)}</div>
      </div>`
    )
    .join("");
}

function renderClaimAndThumbnail(data, fileId, { onOpenLightbox, onJumpToHex }) {
  const el = document.getElementById("c2pa-claim-panel");
  const clm = data.claim || {};
  const cw = data.creative_work;
  const thumb = data.thumbnail;

  let authorStr = "—";
  let copyrightStr = "—";
  if (cw && typeof cw === "object") {
    if (Array.isArray(cw.author)) {
      authorStr = cw.author.map((a) => (typeof a === "object" ? a.name : a)).filter(Boolean).join(", ") || "—";
    } else if (typeof cw.author === "string") {
      authorStr = cw.author;
    }
    const ch = cw.copyrightHolder;
    const holder = typeof ch === "object" && ch ? ch.name : ch;
    const yr = cw.copyrightYear ? ` (${cw.copyrightYear})` : "";
    copyrightStr = cw.copyrightNotice || (holder ? `${holder}${yr}` : "—");
  }

  const thumbHtml =
    data.thumbnail_url && thumb
      ? `
      <div class="c2pa-thumb-box">
        <img id="c2pa-thumb-img" src="${escapeHtml(data.thumbnail_url)}" alt="C2PA Signed Claim Thumbnail" title="Click to inspect full size" />
        <div class="c2pa-thumb-meta mono">
          <span>${escapeHtml(thumb.label || "c2pa.thumbnail")}</span>
          <span>${formatBytes(thumb.byte_length)} · ${escapeHtml(thumb.mime || "image/jpeg")}</span>
        </div>
      </div>`
      : `<div class="c2pa-thumb-empty muted-sm">No signed claim thumbnail embedded</div>`;

  el.innerHTML = `
    <div class="c2pa-claim-layout">
      ${thumbHtml}
      <div class="kv-compact-list">
        <div class="metric-kv"><span>Claim Generator</span><strong class="mono">${escapeHtml(clm.generator || "—")}</strong></div>
        <div class="metric-kv"><span>Asset Title</span><strong class="mono">${escapeHtml(clm.title || "—")}</strong></div>
        <div class="metric-kv"><span>MIME Format</span><strong class="mono">${escapeHtml(clm.format || "—")}</strong></div>
        <div class="metric-kv"><span>Author (CreativeWork)</span><strong class="mono">${escapeHtml(authorStr)}</strong></div>
        <div class="metric-kv"><span>Copyright</span><strong class="mono">${escapeHtml(copyrightStr)}</strong></div>
        <div class="metric-kv"><span>Manifest Label</span><strong class="mono c2pa-wrap">${escapeHtml(data.active_manifest_label || "—")}</strong></div>
        <div class="metric-kv"><span>Instance ID</span><strong class="mono c2pa-wrap">${escapeHtml(clm.instance_id || "—")}</strong></div>
        <div class="metric-kv">
          <span>Claim CBOR Box</span>
          <button class="offset-link" id="c2pa-jump-claim" type="button">${formatHex(clm.offset)} (${formatBytes(clm.size)})</button>
        </div>
      </div>
    </div>
  `;

  const thumbImg = document.getElementById("c2pa-thumb-img");
  if (thumbImg && onOpenLightbox) {
    thumbImg.addEventListener("click", () => {
      const base = (fileId || "dng").split("/").pop().replace(/\.dng$/i, "");
      onOpenLightbox(data.thumbnail_url, `C2PA Signed Thumbnail · ${thumb?.label || ""} (${formatBytes(thumb?.byte_length)})`, `${base}_c2pa_thumb.jpg`);
    });
  }
  const jumpClaim = document.getElementById("c2pa-jump-claim");
  if (jumpClaim && onJumpToHex && clm.size > 0) {
    jumpClaim.addEventListener("click", () => {
      onJumpToHex(clm.offset, Math.min(2048, clm.size), "c2pa.claim", {
        start: clm.offset,
        end: clm.offset + clm.size,
      });
    });
  }
}

function renderCertificates(data) {
  const el = document.getElementById("c2pa-certs-panel");
  const certs = data.certificates || [];
  if (!certs.length) {
    el.innerHTML = `<div class="loading-inline">No X.509 certificates embedded in COSE_Sign1 header.</div>`;
    return;
  }

  el.innerHTML = certs
    .map((cert) => {
      const sf = cert.subject_fields || {};
      const ifd = cert.issuer_fields || {};
      return `
        <div class="c2pa-cert-card">
          <div class="c2pa-cert-head">
            <span class="c2pa-cert-idx mono">#${cert.index}</span>
            <strong>${escapeHtml(sf.CN || cert.subject || "Certificate")}</strong>
            <span class="count-badge">${escapeHtml(cert.role || "")}</span>
          </div>
          <div class="kv-compact-list">
            <div class="metric-kv"><span>Organization</span><strong class="mono">${escapeHtml(sf.O || "—")}${sf.L ? ` · ${escapeHtml(sf.L)}` : ""}${sf.C ? `, ${escapeHtml(sf.C)}` : ""}</strong></div>
            ${sf.serialNumber ? `<div class="metric-kv"><span>Device / Cert Serial</span><strong class="mono">${escapeHtml(sf.serialNumber)}</strong></div>` : ""}
            <div class="metric-kv"><span>Issued By</span><strong class="mono">${escapeHtml(ifd.CN || cert.issuer || "—")}${ifd.O ? ` (${escapeHtml(ifd.O)})` : ""}</strong></div>
            <div class="metric-kv"><span>Key Algorithm</span><strong class="mono">${escapeHtml(cert.key_algorithm || "—")} · ${formatBytes(cert.size_bytes)}</strong></div>
            <div class="metric-kv"><span>Validity (UTC)</span><strong class="mono">${escapeHtml(cert.not_before || "—")} → ${escapeHtml(cert.not_after || "—")}</strong></div>
            <div class="metric-kv"><span>SHA-256 Fingerprint</span><strong class="mono c2pa-wrap">${escapeHtml(cert.sha256_fingerprint || "—")}</strong></div>
          </div>
        </div>`;
    })
    .join("");
}

function renderAssertions(data, onJumpToHex) {
  const el = document.getElementById("c2pa-assertions-panel");
  const countBadge = document.getElementById("c2pa-assertions-count");
  const assertions = data.assertions || [];
  if (countBadge) countBadge.textContent = String(assertions.length);

  if (!assertions.length) {
    el.innerHTML = `<div class="loading-inline">No C2PA assertions found.</div>`;
    return;
  }

  el.innerHTML = assertions
    .map((a, idx) => {
      let bodyHtml = "";
      if (a.content_type === "thumbnail" && a.data) {
        bodyHtml = `<div class="muted-sm mono">Embedded ${escapeHtml(a.data.mime || "image/jpeg")} · ${formatBytes(a.data.byte_length)}</div>`;
      } else if (a.data && typeof a.data === "object" && !Array.isArray(a.data)) {
        const entries = Object.entries(a.data).filter(([k]) => k !== "@context" && k !== "pad");
        const rows = entries
          .map(([k, v]) => {
            const valStr = typeof v === "object" && v !== null ? JSON.stringify(v) : String(v);
            return `<tr><td class="mono muted-sm">${escapeHtml(k)}</td><td class="mono c2pa-wrap">${escapeHtml(valStr)}</td></tr>`;
          })
          .join("");
        bodyHtml = `
          <div class="table-scroll c2pa-mini-table">
            <table class="data-table"><tbody>${rows}</tbody></table>
          </div>`;
      } else if (a.data != null) {
        bodyHtml = `<pre class="c2pa-json-pre mono">${escapeHtml(String(a.data))}</pre>`;
      }

      return `
        <div class="c2pa-assertion-card">
          <div class="c2pa-assertion-head">
            <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
              <strong class="mono">${escapeHtml(a.label || "assertion")}</strong>
              ${statusPill(a.hash_verified, `${String(a.hash_alg || "sha256").toUpperCase()} OK`, "HASH MISMATCH")}
            </div>
            <div style="display:flex;align-items:center;gap:8px">
              <span class="count-badge">${escapeHtml(a.content_type)} · ${formatBytes(a.size)}</span>
              <button class="offset-link" data-jump-assertion="${idx}" type="button">${formatHex(a.offset)}</button>
            </div>
          </div>
          ${a.expected_hash_hex ? `<div class="c2pa-hash-line mono muted-sm">Digest: ${escapeHtml(a.expected_hash_hex)}</div>` : ""}
          ${bodyHtml}
        </div>`;
    })
    .join("");

  el.querySelectorAll("[data-jump-assertion]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const a = assertions[Number(btn.dataset.jumpAssertion)];
      if (!a || !onJumpToHex) return;
      onJumpToHex(a.offset, Math.min(2048, a.size), a.label || "C2PA Assertion", {
        start: a.offset,
        end: a.offset + a.size,
      });
    });
  });
}

function renderDataHashExclusions(data, onJumpToHex) {
  const el = document.getElementById("c2pa-exclusions-panel");
  const dh = data.data_hash;
  if (!dh) {
    el.innerHTML = `<div class="loading-inline">No c2pa.hash.data assertion present.</div>`;
    return;
  }

  const excls = dh.exclusions || [];
  const rows = excls
    .map(
      (ex, idx) => `
      <tr>
        <td>#${idx + 1}</td>
        <td><button class="offset-link" data-jump-excl="${idx}" type="button">${formatHex(ex.start)}</button></td>
        <td>${formatNumber(ex.length)} B <span class="muted-sm">(${formatBytes(ex.length)})</span></td>
        <td>${formatHex(ex.end)}</td>
        <td>${ex.matches_c2pa_tag ? `<span class="c2pa-badge ok">C2PA Tag 0xCD41</span>` : `<span class="muted-sm">Mutable TIFF/EXIF field</span>`}</td>
      </tr>`
    )
    .join("");

  el.innerHTML = `
    <div class="kv-compact-list" style="margin-bottom:12px">
      <div class="metric-kv"><span>Algorithm</span><strong class="mono">${escapeHtml(String(dh.alg || "sha256").toUpperCase())}</strong></div>
      <div class="metric-kv"><span>Verification</span>${statusPill(dh.verified, "EXACT MATCH", "MISMATCH")}</div>
      <div class="metric-kv"><span>Expected Digest</span><strong class="mono c2pa-wrap">${escapeHtml(dh.expected_hex || "—")}</strong></div>
      <div class="metric-kv"><span>Computed Digest</span><strong class="mono c2pa-wrap">${escapeHtml(dh.computed_hex || "—")}</strong></div>
    </div>
    <div class="section-mini-title" style="margin-bottom:6px">Excluded Byte Ranges (${excls.length})</div>
    <div class="table-scroll">
      <table class="data-table mono">
        <thead>
          <tr>
            <th>#</th>
            <th>Start Offset</th>
            <th>Length</th>
            <th>End Offset</th>
            <th>Role</th>
          </tr>
        </thead>
        <tbody>${rows}</tbody>
      </table>
    </div>
  `;

  el.querySelectorAll("[data-jump-excl]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const ex = excls[Number(btn.dataset.jumpExcl)];
      if (!ex || !onJumpToHex) return;
      onJumpToHex(ex.start, Math.min(1024, Math.max(64, ex.length)), `C2PA Hash Exclusion #${Number(btn.dataset.jumpExcl) + 1}`, {
        start: ex.start,
        end: ex.end,
      });
    });
  });
}

function renderJumbfTree(data, onJumpToHex) {
  const tbody = document.getElementById("c2pa-jumbf-tbody");
  const boxes = data.boxes || [];
  const flat = [];

  function walk(list, depth) {
    for (const b of list) {
      flat.push({ ...b, depth });
      if (Array.isArray(b.children) && b.children.length) {
        walk(b.children, depth + 1);
      }
    }
  }
  walk(boxes, 0);

  tbody.innerHTML = flat
    .map(
      (b, idx) => `
      <tr>
        <td style="padding-left:${10 + b.depth * 18}px">
          <span class="c2pa-box-type mono">${escapeHtml(b.type)}</span>
          ${b.label ? `<strong class="mono" style="margin-left:6px">${escapeHtml(b.label)}</strong>` : ""}
        </td>
        <td class="muted-sm">${escapeHtml(b.uuid_name || "—")}</td>
        <td class="mono"><button class="offset-link" data-jump-box="${idx}" type="button">${formatHex(b.offset)}</button></td>
        <td class="mono">${formatNumber(b.size)} B <span class="muted-sm">(${formatBytes(b.size)})</span></td>
      </tr>`
    )
    .join("");

  tbody.querySelectorAll("[data-jump-box]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const b = flat[Number(btn.dataset.jumpBox)];
      if (!b || !onJumpToHex) return;
      onJumpToHex(b.offset, Math.min(1024, b.size), `JUMBF [${b.type}] ${b.label || ""}`.trim(), {
        start: b.offset,
        end: b.offset + b.size,
      });
    });
  });
}

export async function loadC2paTab(fileId, fileCache, callbacks = {}) {
  c2paState.fileId = fileId;
  const loading = document.getElementById("c2pa-loading-badge");

  if (!fileCache.c2paData) {
    loading?.classList.remove("hidden");
    try {
      fileCache.c2paData = await apiGet(`/api/dng/c2pa?file=${encodeURIComponent(fileId)}`);
    } catch (err) {
      loading?.classList.add("hidden");
      showToast(`C2PA analysis failed: ${err.message}`, "error", 5000);
      return;
    } finally {
      loading?.classList.add("hidden");
    }
  }

  const data = fileCache.c2paData;
  c2paState.data = data;

  if (!data || !data.present) {
    renderAbsentState(fileId);
    return;
  }

  document.getElementById("c2pa-empty-state")?.classList.add("hidden");
  document.getElementById("c2pa-content")?.classList.remove("hidden");

  renderVerificationHeader(data, callbacks.onJumpToHex);
  renderClaimAndThumbnail(data, fileId, callbacks);
  renderCertificates(data);
  renderAssertions(data, callbacks.onJumpToHex);
  renderDataHashExclusions(data, callbacks.onJumpToHex);
  renderJumbfTree(data, callbacks.onJumpToHex);
}
