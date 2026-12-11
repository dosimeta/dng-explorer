# Tab 4 — Raw Sensor Inspector

[← Docs Index](README.md) · [← Tab 3: Previews & Calibration](03-previews-and-calibration.md) · [Tab 5: Conversion Pipeline →](05-conversion-pipeline.md)

---

**Tab 4 shows you the sensor's data exactly as it was recorded: one integer digital number (DN) per photosite, before demosaicing, white balance, color matrices or tone curves.** The raw Bayer mosaic is decoded with LibRaw (`libraw_unpack` + `libraw_raw2image`, deliberately **without** `libraw_subtract_black`), so every number you see in the probe, histogram, and statistics table is an untouched sensor value. You can pan and zoom across the whole active sensor area, hover to read the exact DN of any photosite plus its 5×5 neighbourhood, view each Bayer sub-channel (`R`, `G1`, `G2`, `B`) on its own, and judge exposure with a per-channel histogram that marks the `BlackLevel` floor and `WhiteLevel` clip point.

> **Jump to:** [Concepts](#1-concepts) · [Controls](#2-the-viewer-toolbar) · [Navigation](#3-pan-zoom--navigator-minimap) · [Probe](#4-live-pixel-probe) · [Sensor Info](#5-sensor-info-card) · [Histogram](#6-raw-sensor-channel-histogram) · [Statistics](#7-per-channel-statistics-table) · [Practical recipes](#8-practical-interpretation-tips) · [Technical notes](#9-technical-notes--faithful-details)

![Tab 4 — Raw Sensor Inspector at 16x Zoom on Leica Q3](images/04-raw-sensor-inspector.png)
*Tab 4 on Leica Q3 (`Q1002754.DNG`) at `16×` magnification: pixel-aligned `RGGB` Bayer photosite grid with `R`/`G1`/`G2`/`B` labels, bottom-right Navigator Minimap, Live Pixel Probe showing untouched `DN = 1571` (`BlackLevel 512.0`, `Black-Subtracted 1059.0`) at `(4770, 3172)`, and its 5×5 sensor neighborhood.*

---

## 1. Concepts

### 1.1 The Bayer CFA (Color Filter Array)

A sensor photosite only counts photons — it has no color of its own. A mosaic of red, green and blue filters (the CFA) sits over the photosites, and every 2×2 block repeats one pattern. The app reads the layout from LibRaw and shows it in **Sensor Info → CFA Pattern** as four letters in reading order — **top-left, top-right, bottom-left, bottom-right** of the 2×2 cell:

| CFA string | Row 0 (even rows) | Row 1 (odd rows) |
|---|---|---|
| `RGGB` | `R G R G …` | `G B G B …` |
| `BGGR` | `B G B G …` | `G R G R …` |
| `GRBG` | `G R G R …` | `B G B G …` |
| `GBRG` | `G B G B …` | `R G R G …` |

Demosaicing (Tab 5) later has to *invent* the two missing color values at every photosite. In Tab 4 nothing is invented: what you see is what was measured.

### 1.2 Why `G1` and `G2` are separate channels

There are twice as many green photosites as red or blue ones, and the app keeps the two greens apart:

- **`G1`** = the green photosite that shares a row with **red** (`R G R G…` rows).
- **`G2`** = the green photosite that shares a row with **blue** (`G B G B…` rows).

They are the same color filter, but they are *not guaranteed to behave identically*: they have different neighbours (a `G1` has red left/right and blue above/below; a `G2` the reverse), so optical/electrical crosstalk, black-level pedestal, per-phase gain, and noise can differ slightly. Keeping `G1` and `G2` separate lets you:

- compare their histograms and statistics (a visible `G1`/`G2` offset is the root cause of the "maze" artifact in some demosaicers — see [Tab 6 → Green Balance](06-noise-analysis.md));
- apply the per-phase `BlackLevel` (DNG stores up to four values, one per 2×2 phase) to the correct sites;
- analyse noise per true sub-channel (Tab 6).

### 1.3 Untouched DNs vs. rendered RGB

| | Raw DN (Tab 4) | Rendered RGB (Tab 5) |
|---|---|---|
| Values | Integers, typically 10–16 bit (`0…WhiteLevel`) | 8/16-bit display-referred |
| Samples per pixel | **1** (one color only) | 3 (two interpolated) |
| Black level | Still included (a non-zero pedestal) | Subtracted |
| White balance / color matrix | None | Applied |
| Tone curve / gamma | None (linear light) | Applied |
| Clipping | The true sensor clip (`WhiteLevel`) | Often hides raw clipping behind curves & JPEG-style roll-off |

The raw canvas is a **visualisation** of those DNs: the viewer normalizes each photosite as `(DN − BlackLevel_phase) / (WhiteLevel − BlackLevel_phase)`, clamps to `[0, 1]`, then applies the chosen **Stretch**. The numbers in the [Live Pixel Probe](#4-live-pixel-probe), however, are always the exact stored values.

> [!NOTE]
> The viewer draws the sensor array in its **native sensor orientation** (no EXIF rotation) and over the full **active sensor area** reported by LibRaw (`Active Sensor` in Sensor Info) — not the DNG `DefaultCrop`. Optical-black or masked border pixels, if present in the active area, therefore show up here.

---

## 2. The viewer toolbar

The toolbar sits above the canvas: **View**, **Stretch**, **Zoom**, **CFA Grid (≥8×)**, and **Apply Lens Warp**.

### 2.1 View modes

Pick one of six segmented buttons. Every mode shares the same black-subtract-and-normalize step and the same Stretch.

| Button | What it renders |
|---|---|
| **Bayer Mosaic** *(default)* | Every photosite drawn in **its own filter color only**: R sites show red intensity (G, B = 0), G sites show green, B sites show blue. Zoomed in, you see the raw mosaic dot pattern. Zoomed far out (below ≈1:1) each output pixel is a 2×2 super-cell: `R`, `(G1+G2)/2`, `B`, giving a coarse color preview of the whole sensor. |
| **Raw Gray** | One gray value per photosite — the normalized DN regardless of filter color. Zoomed in, a color-checkered texture appears wherever the scene is colored (R, G, B sites have different brightness). Zoomed out, the four samples of each 2×2 cell are averaged. |
| **R** | Only red photosites, shown as gray. |
| **G1** | Only green-on-red-row photosites, shown as gray. |
| **G2** | Only green-on-blue-row photosites, shown as gray. |
| **B** | Only blue photosites, shown as gray. |

In the four single-channel views each sampled photosite is replicated across its 2×2 block so the image keeps the sensor's geometry (it looks like a half-resolution, blocky image at 1:1). Single-channel views are the best way to see **how each filter absorbs light** — see [§8.4](#84-using-single-channel-views-to-see-color-filter-absorption).

### 2.2 Stretch modes

The dropdown controls how normalized values `t ∈ [0, 1]` become display brightness. It only affects the picture (and the navigator minimap), never the probe, histogram or statistics.

| Option | Behaviour |
|---|---|
| **Auto (p1–p99 + γ)** *(default)* | Samples about 4096 pixels spread across the **currently visible region**, finds the low/high percentile points, maps `lo…hi` to `0…1`, then applies a `1/2.2` gamma. Excellent for dark raws, but the stretch **re-estimates when you pan or zoom**, so absolute brightness is *not* comparable between views. (Implementation detail: the code uses the 0.5 % and 99.5 % points of the sample.) |
| **Gamma (2.2)** | Fixed mapping of `t` through the **sRGB OETF** (≈ γ 2.2). Same curve everywhere, so brightness is comparable across the sensor. |
| **Linear** | `display = t`. The honest linear-light view: shadows look nearly black, but 50 % gray means exactly half of the usable range. Use this for judging clipping. |

### 2.3 Zoom controls

| Control | Action |
|---|---|
| **Fit** | Fits the whole sensor into the viewport (98 % of the best-fit scale) and centers it. |
| **1:1** | One sensor photosite per screen pixel (zoom = 1). |
| **8×** / **16×** | Each photosite becomes an 8×8 or 16×16 pixel block. |
| **Scroll wheel** | Zooms in/out about the cursor by ×1.28 per notch (anchor point stays under the pointer). Zoom is clamped between half the "Fit" zoom and **48×**. |
| *zoom pill* | Right of the buttons: the current zoom as a percentage of 1:1 below 100 % (e.g. `12%` after **Fit** on a large sensor), or `1.0×`, `8.0×`, `16×`… at 1:1 and above. |

When zoomed in (`zoom ≥ 2`) the canvas draws with nearest-neighbour pixel replication, so each photosite stays razor sharp; below that it uses smooth scaling. Zoomed in on a region, the viewer asks the server for a Bayer-aligned (2-pixel aligned) sensor rectangle so the R/G/B phase never shifts.

### 2.4 CFA Grid (≥8×) overlay

A checkbox, **on by default**:

- At **zoom ≥ 8×** it draws a thin white grid line around **every photosite**.
- At **zoom ≥ 14×** (and when 2,500 or fewer photosites are visible) it also prints each photosite's channel label — `R`, `G1`, `G2` or `B` — inside the cell, colored red / green / blue.
- At **zoom ≥ 4×** the photosite under the cursor is outlined with a bold white box (independent of the checkbox).

The labels follow the same `G1`/`G2` rule as the server (green on the R row = `G1`), so they are the quickest way to **verify the CFA phase**: at 16×, read the four labels of any 2×2 cell.

### 2.5 Apply Lens Warp (non-Bayer views)

When the DNG contains a geometric warp opcode (`WarpRectilinear` or `WarpFisheye`, inspectable in [Tab 3 → DNG Opcode Lists](03-previews-and-calibration.md#warp-vector-field--chromatic-δ-rb-visualization)), the **Apply Lens Warp** checkbox lets you view the distortion-corrected geometry directly on any **non-Bayer** view:

- **Enabled on:** `Raw Gray`, `R`, `G1`, `G2`, and `B` (each color channel uses its own warp plane — Plane 0 for `R`, Plane 1 for `G1`/`G2`/`Raw Gray`, Plane 2 for `B`).
- **Disabled on:** `Bayer Mosaic` (warping an interleaved CFA mosaic would destroy the 2×2 Bayer grid) and on DNGs without a warp opcode.
- While active, the 1:1 **CFA Grid (≥8×)** overlay is hidden (since warped pixels no longer sit on the raw sensor lattice), the Navigator Minimap updates to match the warped frame, and the **Live Pixel Probe** inverse-maps your hovered coordinate back to the underlying raw sensor photosite.

---

## 3. Pan, zoom & Navigator Minimap

- **Pan:** click-and-drag the canvas (the cursor becomes a grab hand). The view is allowed to overshoot the sensor edges by ~15 % of the viewport so you can inspect border pixels.
- **Hover:** the bottom HUD reads `x=…, y=… · CFA=… · Zoom …`; the original hint is *"Drag to pan · Scroll to zoom · Hover to probe"*.
- **Navigator Minimap (bottom-right of the canvas):** appears automatically as soon as you are zoomed in (when less than ~96 % of the sensor is visible in either direction) and hides again at Fit. It is a 320-px-wide whole-sensor thumbnail rendered with your current **View** and **Stretch**, with a **box** showing the visible region (minimum 5 % of the width/height so it never disappears).
  - **Click** anywhere on the minimap to center the view there.
  - **Drag** inside it to pan continuously; the main canvas immediately re-positions the existing image and re-renders sharp detail for the new region (debounced while dragging, final render on release).
- While a new region renders, a small badge reads *"Rendering Bayer view…"*; the first load shows *"Decoding raw Bayer sensor (LibRaw_jll)…"*.

---

## 4. Live Pixel Probe

Hover anywhere on the canvas (updates are throttled to ≈ 18 per second). The card title reads **Live Pixel Probe — Exact untouched CFA digital number (DN)**, with a **CFA pill** (`R`, `G1`, `G2`, or `B`, color-coded) at the top-right. When a new file loads the probe initializes on the sensor's center pixel.

| Row | Meaning |
|---|---|
| **Coords (x, y)** | 0-based sensor coordinates (x = column, y = row), origin at the top-left of the active area. The same coordinate system is used by Tab 6's patch inspector and hot-pixel table. |
| **Raw DN** | The integer stored in the file for this photosite. |
| **Black Level** | `BlackLevel` of this photosite's 2×2 phase (from the DNG tags), shown with one decimal. |
| **Black-Subtracted** | `Raw DN − Black Level`. Negative when noise pushes a dark pixel below the pedestal. |
| **Normalized [0..1]** | `clamp((Raw DN − Black) / (WhiteLevel − Black), 0, 1)`, shown with five decimals. `1.00000` means *at or above* the clip point. |

Below the metrics, the **5×5 Sensor Neighborhood (DN)** grid shows the 25 raw DNs centered on the pixel (center cell outlined). Every cell carries its own CFA tag (`R`, `G1`, `G2`, `B`) and is tinted by color; cells outside the sensor show `-`.

How to use the 5×5 matrix:

- Same-channel neighbours are the cells with the **same label** (every second cell horizontally and vertically). Comparing them shows local noise and detail *without any interpolation*.
- A single cell much brighter than its same-channel neighbours is a hot pixel; a much darker one is a dead pixel (Tab 6 searches for these automatically).
- At a sharp edge, notice how different-channel neighbours legitimately differ — a red object lights `R` cells far more than `G`/`B` cells.

---

## 5. Sensor Info card

Below the probe, **Sensor Info** summarizes the decoded frame (header shows `LibRaw: <n> ms`, the decode time):

| Row | Meaning |
|---|---|
| **Active Sensor** | `width × height` of the decoded image area (this is the area the viewer, probe, histogram and Tab 6 operate on). |
| **Raw Buffer** | `raw_width × raw_height` — the full buffer including masked/optical-black margins. |
| **CFA Pattern** | The 2×2 layout, e.g. `RGGB` / `BGGR` (see §1.1). |
| **Total Pixels** | Number of photosites in the active area. |
| **Black / White** | The per-phase black levels (up to four comma-separated values, rounded) / the white level, e.g. `512,512,512,512 / 16383`. |

`BlackLevel` and `WhiteLevel` come from the DNG tags (the same values listed in Tab 3). If the file has no usable `WhiteLevel`, the decoder's `color_maximum` is used instead.

---

## 6. Raw Sensor Channel Histogram

**Sub-channel DN distribution with BlackLevel & WhiteLevel markers.** Computed once over *every* photosite of the active sensor area (exact 16-bit DN frequency counts per channel), then binned into **256 equal-width bins spanning `0 … WhiteLevel` DN**.

Controls:

- **Channel toggles `R`, `G1`, `G2`, `B`** (all on by default) — show/hide each curve (red / green / emerald / blue).
- **`Log` / `Linear`** scale (Log is default).
  - **Linear** plots the raw per-bin pixel counts.
  - **Log** plots `log₁₀(1 + count)` per bin — it is the *count axis* that is logarithmic, **not** the DN axis (the horizontal axis is always linear DN). Log stretches the sparse tails so a small clipped spike or a deep-shadow tail becomes visible.
- Heights are normalized so the tallest *visible* curve fills the plot; hiding a dominant channel rescales the others.

Reading the plot:

- **Amber dashed line "Black `N`"** — the average of the per-phase black levels. The noise floor of the image starts here. A shadow cluster centered on the black line is a deep-shadow region with signal buried in read noise.
- **Red dashed line "White `N`"** — the sensor's white (clip) level.
- Bottom axis shows the min, midpoint and max in DN (`… DN`).
- **Pile-up against the White line** = raw clipping in that channel (a tall thin spike in the last bin; check the **Clipped** column of the statistics table for the exact percentage).
- **Curves separated horizontally** = different channel sensitivity (and a scene color cast) — normal for an un-white-balanced raw: greens usually sit furthest right, then red/blue depending on illuminant. White balance multipliers (Tab 5) later equalize them.
- `G1` and `G2` should overlap almost exactly; a visible offset indicates green imbalance (see Tab 6's G1/G2 card).

---

## 7. Per-Channel Statistics table

**Percentiles, black floor, and highlight clipping.** One row per channel (`R`, `G1`, `G2`, `B`), all values over the full active area, all in **raw DN** (no black subtraction):

| Column | Meaning |
|---|---|
| **Ch** | Channel name, colored. |
| **Min / Max** | Smallest / largest DN present. A `Max` equal to `WhiteLevel` means that channel touched the clip point. |
| **Mean** | Mean DN (1 decimal). |
| **Std** | Sample standard deviation over the *whole image* — this is **scene contrast, not sensor noise**. For noise, use [Tab 6](06-noise-analysis.md). |
| **p1 / p50 / p99** | 1st, 50th (median) and 99th percentile DN, interpolated from the exact histogram. `p99` near `WhiteLevel` signals nearly clipped highlights; `p1` near black says the shadows reach the floor. |
| **≤Black** | Percentage of this channel's photosites whose DN is **≤ their `BlackLevel`**. Includes noise-driven dips below the pedestal. |
| **Clipped** | Percentage of photosites with DN **≥ `WhiteLevel`**. |

---

## 8. Practical interpretation tips

### 8.1 True raw highlight clipping — and ETTR

The embedded JPEG preview and the rendered image both apply a tone curve and white balance that compress the top of the range, so a "blown" area in the JPEG may still hold recoverable raw data — and, conversely, *a perfectly fine-looking highlight can already be clipped in one channel*.

1. Switch **Stretch** to **Linear** and **View** to **Raw Gray**; clipped regions become flat full-white patches.
2. Read the **Clipped** column: any channel above ~0 % has lost highlight data. Look at the *per-channel* numbers — one channel (often `G1`/`G2`, the most sensitive) can clip first.
3. Check the **p99** values and the histogram's right edge. For **ETTR** (expose to the right), you want the brightest important highlights *just short* of the `White` line in **every** channel with `Clipped ≈ 0.00 %`. If the histogram ends far left of `White` (e.g. p99 ≈ 40 % of the range), you left an exposure stop or more of signal-to-noise on the table.
4. Remember that a camera may set `WhiteLevel` below the true saturation point; the exact threshold used here is whatever the DNG declares.

> [!TIP]
> Un-white-balanced raws clip in **green first** in daylight — the green channel reaches the limit while red and blue still have headroom. After white balance (Tab 5), that headroom disappears; a clipped green channel is why highlights shift magenta.

### 8.2 Inspecting the BlackLevel floor

- Zoom to a dark area, **Linear** stretch, and probe a few `G1` photosites: you should see **Raw DN** ≈ **Black Level** ± noise, **Black-Subtracted** values scattered around 0 with both signs.
- The `≤Black` column tells you how much of each channel sits at or below the pedestal. A small percentage (a few %) is typical for a normal scene; large numbers (tens of %) mean heavy underexposure or a lens-cap-like frame.
- Compare the amber **Black** marker with where the shadow population actually starts. A shadow cluster centered well above the marker is simply a dim-but-not-black scene; a hard wall of pixels right at the marker with almost nothing below it can indicate that the camera already clipped negative values at the pedestal before writing the file (which also biases shadow noise estimates in Tab 6).
- Different `BlackLevel` values per phase (Sensor Info shows up to four) are normal on some sensors; the viewer and probe already use the correct one for each site.

### 8.3 Spotting `RGGB` vs. `BGGR` (or `GRBG`, `GBRG`)

1. Read **Sensor Info → CFA Pattern**.
2. Confirm visually: zoom to **16×** with **CFA Grid** on and read the labels of any 2×2 block; the top-left label is the first letter of the pattern.
3. Or use the single-channel views in a red object: the **R** view will light up on the object, **B** will not — and the probe's CFA pill tells you which phase each pixel belongs to.

If an external tool shows swapped reds and blues, an off-by-one CFA phase (often after a crop with an odd offset) is the usual cause; this app keeps 2-pixel alignment throughout.

### 8.4 Using single-channel views to see color-filter absorption

Pick a strongly colored subject (a red flower, blue sky, a green leaf) and flip between **R**, **G1**, **G2**, **B** with **Linear** stretch:

- A **red object** is bright in **R**, dark in **B**, mid-dark in **G**.
- **Blue sky** is bright in **B**, medium in **G**, dark in **R**.
- A **neutral gray card** shows different overall brightness in each channel (green brightest, blue darkest under tungsten, etc.) — the per-channel sensitivity differences that white-balance multipliers later correct.
- **`G1` vs. `G2`** should look identical; flipping between them shouldn't reveal any pattern. Residual differences are the green imbalance Tab 6 quantifies.

### 8.5 Other quick checks

- **Hot/stuck pixels:** at 16× in a dark area, a lone bright photosite in an otherwise dark 5×5 neighbourhood is a hot pixel (see Tab 6's list).
- **Optical-black borders:** pan to the extreme edges of the sensor (the view may overshoot the edges by ~15 %). Strips whose probe values sit at the black level with low scatter are masked photosites; these are inside the *Active Sensor* area but outside the DNG `DefaultCrop`.

---

## 9. Technical notes & faithful details

- **Data path:** `GET /api/dng/raw/stats` (statistics + histograms, cached per file), `GET /api/dng/raw/view` (rendered PNG of a Bayer-aligned region, `mode`, `stretch`, `out_w`), `GET /api/dng/raw/probe` (one pixel + 5×5). A decoded sensor is held in a small server-side LRU cache.
- **Per-phase normalization:** every view uses `t = (DN − BL_phase) / max(WL − BL_phase, 1)` before the stretch; values `< 0` or `> 1` are clamped.
- **Auto stretch** is estimated from ~4096 evenly spaced samples of the requested rectangle (and of the full sensor for the minimap). If the sampled range is nearly flat the lower bound falls back to 0.
- **Zoomed-out vs. zoomed-in rendering:** when the requested region is wider than the output width the server downsamples on 2×2 Bayer cells (so colors don't alias); once the region fits within the output width, exact nearest-neighbour photosites are returned.
- **Probe coordinates are clamped** to the sensor, and the 5×5 neighbourhood is zero-filled (`-` label) outside it.

---

[← Docs Index](README.md) · [← Tab 3: Previews & Calibration](03-previews-and-calibration.md) · [Tab 5: Conversion Pipeline →](05-conversion-pipeline.md) · [Tab 6: Noise Analysis →](06-noise-analysis.md)
