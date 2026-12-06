# Tab 6 — Noise Analysis

[← Docs Index](README.md) · [← Tab 5: Conversion Pipeline](05-conversion-pipeline.md)

---

**Tab 6 measures your sensor's noise directly from the untouched raw Bayer data of a single DNG.** It estimates read noise, system gain, full-well capacity and engineering dynamic range by building a *Photon Transfer Curve* (PTC) out of hundreds of small, flat-ish patches that already exist inside an ordinary photograph — no dark frames, no flat-field series. It also reports signal-to-noise ratio (SNR) at shadow, midtone and highlight exposures, `G1`/`G2` green imbalance, row/column banding, hot and dead pixels, and lets you click anywhere on a spatial noise map to inspect a raw patch with its amplified high-pass noise residual. Everything is computed on the linear, pre-demosaic photosite values decoded by LibRaw, per Bayer sub-channel (`R`, `G1`, `G2`, `B`).

> **Jump to:** [Why raw?](#1-why-pre-demosaic-linear-raw-analysis-is-uniquely-accurate) · [Methodology](#2-methodology-what-srcnoisejl-actually-does) · [Caveats](#3-single-frame-estimation-caveats) · [KPI cards](#4-the-six-kpi-cards) · [PTC](#5-photon-transfer-curve-ptc-log-log) · [SNR vs. EV](#6-snr-vs-exposure-ev-below-clip) · [Heatmap](#7-spatial-noise-map) · [Patch Inspector](#8-raw-patch-inspector) · [Model table](#9-per-channel-poissongaussian-model-table) · [Hot pixels](#10-isolated-hot--outlier-pixels) · [Workflow](#11-suggested-workflow)

![Tab 6 — Raw Noise Analysis KPI Cards, PTC & SNR vs Exposure on Leica M EV1](images/06-noise-analysis-ptc.png)
*Top of Tab 6 on Leica M EV1 (`L1000291.DNG`): 6 KPI summary cards (`1.95 DN` G1 read noise, `12.95 EV` engineering DR, `46,420 e⁻` estimated FWC), log–log Photon Transfer Curve (`R² = 0.988`) with slope-`0.5` shot-noise guide, and SNR vs. Exposure (EV) with 20 dB and 30 dB thresholds.*

---

## 1. Why pre-demosaic linear raw analysis is uniquely accurate

Noise statistics are only meaningful if the numbers have not been processed. Raw photosite DNs are the *only* stage where:

| Rendered-image problem | Why raw avoids it |
|---|---|
| **Demosaic correlation** — interpolation averages neighbouring photosites, making noise spatially correlated and lowering apparent per-pixel σ (and smearing real detail into the noise estimate). | Each photosite is an independent measurement of exactly one filter color. The analysis only compares **same-channel** photosites (`stride = 2`), so no sample was ever interpolated. |
| **Tone curves / gamma / filmic shoulders** compress highlights and expand shadows, so σ no longer follows `√signal`. | Raw values are **linear** in photon count, so `σ²` is a straight line in signal (`σ² = σ_read² + g·μ`). |
| **White-balance and color-matrix gains** amplify each channel differently and mix channels, changing both signal and noise. | The analysis happens before either. Each channel is analysed separately with its own black level. |
| **Black-level subtraction & clipping** can truncate negative noise. | Black level is used only to *position* the signal axis; the noise estimator (Haar, below) is blind to constant offsets. |

The result is a measurement of the sensor + ADC chain itself, in the sensor's native units (DN), which can then be converted to electrons.

---

## 2. Methodology: what `src/noise.jl` actually does

All math below is the implemented behaviour of `analyze_noise` (default `tile_sub = 16`).

### 2.1 Sub-channel tiles

For each channel (`R`, `G1`, `G2`, `B`) the sensor is split into a regular grid of **16 × 16 sub-channel tiles**. Because a channel occupies every second photosite horizontally and vertically, one tile spans **32 × 32 sensor pixels** (`tile_sensor_px = 32`) and contains `n = 256` same-channel samples. Only whole tiles are used (grid = `⌊(h/2)/16⌋ × ⌊(w/2)/16⌋`). Black level is the per-phase value for that channel.

For every tile the code computes:

- **Mean signal** `μ = mean(DN − BlackLevel)` (DN above black).
- **Haar noise variance** (next section).

A tile is **discarded** if more than `max(2, n/20) = 12` of its 256 samples are at/near clipping (`DN ≥ WhiteLevel − 1`), i.e. more than ≈ 5 % saturated — clipped pixels have artificially tiny variance.

### 2.2 The 2D Haar diagonal detail stencil

Inside a tile, take each 2 × 2 group of **same-channel** neighbours `p00, p01, p10, p11` (these are 2 sensor pixels apart) and compute

$$d = \tfrac{1}{2}\,\bigl(p_{00} - p_{01} - p_{10} + p_{11}\bigr)$$

over all 15 × 15 = 225 overlapping positions in the tile, then

$$\sigma^2_{\text{Haar}} = \operatorname{mean}(d^2).$$

Why this is the right estimator:

- **Unbiased for white noise.** If the four samples are independent with variance σ², then `Var(d) = ¼·(σ²+σ²+σ²+σ²) = σ²`. So `E[d²] = σ²` exactly — no correction factor.
- **Cancels constant offsets.** The coefficients sum to zero (`+1 −1 −1 +1`), so any black-level pedestal or fixed offset vanishes.
- **Cancels linear gradients.** A ramp `a·x + b·y` contributes `0 − a − b + (a+b) = 0`, so vignetting, shading or a sky gradient across a tile does not inflate σ.
- It does **not** cancel fine texture, edges, or curvature, which is why tiles are selected as described next.

As an additional guard against edges and outliers inside a tile, the variance is limited to a robust cap based on the mean absolute detail (for Gaussian noise `E|d| = √(2/π)·σ ≈ 0.7979σ`):

`var_tile = min( σ²_Haar , 1.35 · ( mean|d| / 0.7979 )² )`

### 2.3 Lower-envelope selection (rejecting scene texture)

A real photograph is not a flat field: every tile contains some texture, which only *adds* variance. The true sensor noise is therefore the **lower envelope** of the variance-vs-signal cloud:

1. Tiles with `μ ≥ 1 DN` are sorted into **24 logarithmic signal bins** spanning `1 … (WhiteLevel − BlackLevel)` DN.
2. A bin is used only if it holds **at least 4 tiles**.
3. Within each bin, take the **quietest 25 %** of tiles by variance (never fewer than 3 tiles), and take the **median `μ`** and **median variance** of that quartile.

That gives at most 24 PTC points per channel (the dots in the PTC chart). Each point also stores its SNR (`20·log₁₀(μ/σ)`), its **EV below clip** (`log₂(μ / (WhiteLevel − BlackLevel))`) and the tile count behind it.

### 2.4 Iteratively reweighted Poisson–Gaussian fit

Raw noise follows

$$\sigma^2(\mu) = \sigma_{\text{read}}^2 + g\cdot\mu$$

where `μ` is signal above black in DN, `σ_read` is read noise in DN (the intercept) and `g` is the system gain in **DN per electron** (the slope — shot noise variance equals the electron count, `Var_DN = g²·N_e = g·μ`).

The fit is a weighted straight-line regression of bin variance against bin mean:

- **Weights** start at `√(tile count) / max(μ, 10)` — more tiles = more trust, and bright (high-variance) bins are down-weighted so the low-signal read-noise intercept isn't swamped.
- **4 iterations**, re-weighting bins by their residual; bins *above* the line (texture-contaminated) are penalized much more strongly than bins below it.
- **Physical constraints:** intercept ≥ 0 and slope ≥ 0 (if the slope would be negative, the fit degenerates to a constant variance).

Derived values (per channel, `max_sig = WhiteLevel − BlackLevel`):

| Quantity | Formula |
|---|---|
| Read noise (DN) | `σ_read = √intercept` — **if** that is ≤ 0.05 DN the lowest PTC bin's σ is used instead |
| Gain | `g` [DN/e⁻]; `e⁻/DN = 1/g` |
| Read noise (e⁻) | `σ_read / g` |
| Full-well capacity | `FWC = max_sig / g` [e⁻] |
| Engineering dynamic range | `DR = log₂(max_sig / σ_read)` [EV] |
| Shadow / Midtone / Highlight SNR | model evaluated at **2 % / 18 % / 65 %** of `max_sig`: `20·log₁₀( s / √(σ_read² + g·s) )` |
| **PTC R²** | coefficient of determination of `log₁₀(variance)` of the bins vs. `log₁₀(fit)` — a log-space fit-quality indicator, clamped to `[0, 1]` |

### 2.5 Additional diagnostics in the same pass

- **Presets** (quiet patches): from the `G1` tile grid, the single lowest-variance valid tile in each zone — *Shadow* `0.3–8 %`, *Midtone* `8–35 %`, *Highlight* `35–90 %` of `(White − Black)` — ignoring the outer ≈ 3 % border.
- **Banding, green balance and hot/dead pixels** — described under the corresponding cards below.

---

## 3. Single-Frame Estimation Caveats

> [!WARNING]
> **A single photograph is not a calibration target.** The numbers in Tab 6 are *estimates extracted from scene content*. They are usually good, but they can be biased in predictable ways. Use this box to decide how far to trust them.

### When the estimate is spot-on

- The scene contains **both deep, smooth shadows and bright, smooth areas** (blue sky, painted wall, out-of-focus background, fog) so the PTC has points spanning many of the 24 bins — from near the read-noise floor up to near clipping.
- The **PTC dots hug the fitted curve** across the whole range and `R²` is high (≳ 0.98).
- The shadows are **not** clipped at the black level, and the DNG is a genuine unprocessed raw with no noise reduction.
- `G1` and `G2` (and, in a neutral scene, `R` and `B`) give consistent gain and read-noise estimates.

### When it is biased

| Situation | Effect on the numbers |
|---|---|
| **No dark, flat shadows** (bright/high-key scene, shadows all textured) | The left side of the PTC is missing. The fit intercept is poorly constrained, and when it falls below 0.05 DN the app substitutes the *lowest measured bin's σ*. Read noise is then **overestimated** and DR (`log₂(max_sig/σ_read)`) **underestimated**. If the scene has almost no signal spread, gain shows *"Insufficient signal spread"* and FWC shows `—`. |
| **Only dark scene** (no highlights) | Slope (gain) is poorly determined, so gain, FWC, electrons-based read noise and highlight SNR are unreliable, even if the DN read-noise is fine. |
| **Heavy texture everywhere** (foliage, fabric, gravel) | Texture inflates variance in *every* tile; even the quietest 25 % is contaminated, so σ is **overestimated** and R² drops. |
| **Spatial noise reduction baked into the DNG** (some phone/ProRAW, computational, or "lossy"/NR-processed raws; multi-frame merges) | Neighbouring photosites become correlated, the Haar stencil sees *less* than the true σ: read noise and shot slope are **underestimated**, DR is **overestimated**, and the PTC may flatten or bend. The noise map and residual look unnaturally smooth or blotchy. |
| **Raw "stretching" or digital gain / HDR modes** | Values are scaled before storage; gain and FWC describe the *stored* DN scale, not a physical well. |
| **Shadows clipped at black by the camera** | Truncating negative noise biases low-signal σ downward. |
| **Black/white level wrong in the DNG** | Signal axis (`μ`), EV-below-clip, FWC and DR shift; the Haar σ itself is unaffected. |
| **Fine pixel-response non-uniformity (PRNU) at high signal** | Adds variance ∝ `μ²`; the linear model slightly *overestimates* gain from the brightest bins. |
| **Fixed-pattern signals within a tile** (hot pixels, banding, dust) | Hot pixels are partly suppressed by the robust cap; strong banding adds a small bias. |

> [!TIP]
> If the PTC chart says *"Not enough flat patches to construct Photon Transfer Curve"*, or only a few dots exist, shoot a flat, evenly lit surface (a wall or card, slightly defocused) at base and high ISO with exposures from very dark to just-below-clip, and analyse those frames individually. Compare cards across files: gain and read noise should repeat from scene to scene when the estimate is trustworthy.

---

## 4. The six KPI cards

The summary row at the top shows six cards. Unless noted, they are computed for the **`G1` channel**; header text on the SNR chart shows `Analyzed in <n> ms`.

| Card | Headline value | Sub-line | How to read it |
|---|---|---|---|
| **Est. Read Noise (G1)** | `σ_read` in **DN** | `≈ <e⁻> e⁻ · R² <value>` (or *"Poisson–Gaussian intercept"* when gain couldn't be fitted) | The noise floor with no light. Lower is better. In electrons it is comparable between cameras; in DN it depends on bit depth and gain. A modern CMOS sensor is typically a few electrons at high-gain ISOs. |
| **Est. Dynamic Range** | `log₂((White − Black) / σ_read)` in **EV** | the formula and `<bits>-bit` | **Engineering dynamic range**: the number of stops between the clip point and the point where the signal equals the read noise (SNR = 0 dB in the read-noise-only picture). It is bounded by bit depth (a 14-bit file cannot exceed ≈ 14 EV) and is more optimistic than a photographic DR at SNR ≥ 20–30 dB — see the SNR chart. |
| **Gain & Full-Well (G1)** | **FWC** in e⁻ (`—` if undefined) | `<g> DN/e⁻ (<1/g> e⁻/DN)` — or *"Insufficient signal spread"* | `g` converts DN to electrons; `FWC = (White − Black) / g` is the *effective* full well at the ADC clip point *for this ISO/gain setting*. FWC falls as ISO rises (higher gain), so compare files at the same ISO. |
| **Midtone SNR (18 %)** | SNR in dB at 18 % of the linear range (≈ −2.5 EV below clip) | `Shad: <dB> · Hi: <dB>` | From the **fitted model**: Shadow = 2 % of range (≈ −5.6 EV), Midtone = 18 % (≈ −2.5 EV), Highlight = 65 % (≈ −0.6 EV). Roughly: > 30 dB is clean, 20 dB acceptable, < 10 dB is visibly noisy. |
| **G1 / G2 Green Balance** | signed `+x.xxx %` (mean `G1 − G2` as % of mean green) | `Mean Δ <DN> DN · RMS <DN> DN` | Measures whether the two green sub-channels respond identically. Computed over a sparse grid of Bayer 2×2 blocks, skipping blocks where either green is within 20 DN of black or clip. See [§4.1](#41-reading-the-green-balance-card). |
| **Banding & Hot Pixels** | `<n> hot · <n> dead` | `Row/Col residual: <row> / <col> DN` | Counts of isolated outlier pixels (see [§10](#10-isolated-hot--outlier-pixels)) and estimated horizontal/vertical stripe amplitude. See [§4.2](#42-reading-row--column-banding). |

### 4.1 Reading the Green Balance card

`G1` and `G2` share one filter, so on a smooth area their means must match. A persistent non-zero offset means the two phases are processed differently (different crosstalk with red vs. blue neighbours, a per-row amplifier gain, or a black-level pedestal error). Demosaicers assume `G1 = G2`; when they don't, the interpolation turns the 2×2 checker difference into a **maze / labyrinth pattern** in flat areas, most visible in Bilinear/Malvar outputs and at higher ISOs.

- The **sign** tells you which green is brighter (`+` = `G1 > G2`).
- **Mean Δ** is the average `G1 − G2` offset in DN; **RMS** is the root-mean-square of the pair difference. RMS includes ordinary noise (≈ √2 × σ of a green), so it is *not* a pure imbalance measure — compare it against Mean Δ and the green σ.
- *Rule of thumb (not an app threshold):* below ≈ 0.3–0.5 % is generally invisible; larger values are worth checking in the maze-prone demosaicers of Tab 5.

### 4.2 Reading Row / Column banding

Banding is a fixed-pattern offset shared by whole rows (horizontal stripes) or columns (vertical stripes) — typically from readout electronics and most visible in lifted shadows.

- It is estimated on the **`G1` channel only**: row/column medians are computed from a sampled subset, then a **second-order high-pass** `r[i] − ½(r[i−1] + r[i+1])` suppresses slow shading; the robust amplitude is `median(|hp|) / 0.6745 · √(2/3)` — the effective standard deviation of the stripes in DN.
- Compare with the **read noise** on the first card: row/col residual of **≳ 25–50 %** of `σ_read` can already be visible as stripes in heavily lifted shadows (a rule of thumb, not an app threshold).
- Scene structure aligned with rows/columns (a picket fence, horizon, window frame) adds to the number. For a clean measurement use a smooth scene.

---

## 5. Photon Transfer Curve (PTC, log–log)

**Panel:** *Photon Transfer Curve (PTC) — Log–log raw signal (DN) vs. local Haar noise σ (DN) with Poisson–Gaussian fit.*

Controls: **`R` · `G1` · `G2` · `B`** toggle buttons (all on by default) show/hide each channel in **both** the PTC and the SNR chart.

What is drawn:

- **X axis:** `Mean Signal Above Black (DN, log₁₀)`, labelled `1, 10, 100, 1k…`.
- **Y axis:** `Noise σ (DN, log₁₀)`.
- **Dots:** the measured bins (quietest-quartile median per brightness bin, ≤ 24 per channel), colored per channel (`R` red, `G1` green, `G2` teal, `B` blue).
- **Solid, semi-transparent line:** the fitted `σ(μ) = √(σ_read² + g·μ)` for that channel.
- **Dashed white guide: "Shot noise slope = 0.5"** — a reference line of slope ½ in log–log space (noise ∝ √signal).

How to read it:

```
log σ
  │                                   ╱   ← slope ½ : photon shot noise dominates
  │                              ╱╱╱╱
  │ ───────────────────────╱╱╱             (σ = √(g·μ))
  │ ▲ flat floor
  │ │ read noise dominates (σ ≈ σ_read)
  └───────────────────────────────────── log signal
```

1. **Left, flat floor:** at low signal, `σ ≈ σ_read`. The height of the plateau is the read noise (DN).
2. **Right, slope ≈ 0.5:** at high signal the dots run parallel to the dashed guide — shot noise (`σ = √(g·μ)`). The *vertical position* of this line sets the gain: the higher it sits, the larger `g` (DN/e⁻) is.
3. **The knee** between the two regimes is where `g·μ = σ_read²`. A low knee (at few DN) means a very clean sensor.
4. **Steeper than 0.5 at the right end** indicates texture contamination, PRNU or an uncorrected nonlinearity; **shallower than 0.5** suggests noise reduction, or a clipped/limited top end.
5. **Channels** should have nearly parallel curves, offset vertically because of differing gain per channel.

**`R²`** (shown on the Read Noise card, `Per-Channel Model` table as *PTC R²*): a value close to 1 means the Poisson–Gaussian line explains the bins. It is calculated on `log₁₀(variance)`, so it rewards good agreement across the whole dynamic range. Important caveats:

- A **narrow signal range** (a scene without deep shadows or without flat bright areas) gives few, similar bins — R² can be misleadingly high *or* low, and tells you little about the intercept (read noise) or slope (gain) you can't see.
- A **high R² does not prove unbiased results** — a bright, flat scene can fit a line perfectly while the intercept is extrapolated far outside the data.
- With fewer than **2 bins** the fit degenerates (R² 0, gain 0, FWC `—`).
- Compare the *dots against the curve at both ends* rather than relying on the number alone.

If no channel has any valid bin, the chart prints **"Not enough flat patches to construct Photon Transfer Curve"**.

---

## 6. SNR vs. Exposure (EV below clip)

**Panel:** *Signal-to-Noise Ratio (SNR vs. Exposure)* — per-channel SNR in dB across exposure zones, with **20 dB / 30 dB guides**.

- **X axis:** `Exposure Below Clip (EV)` — `0 EV` is the clip point (`White − Black`); `−1 EV` is half of that, `−2 EV` a quarter, … down to as far as the data reach (at least −12 EV, at most −15).
- **Y axis:** `SNR (dB)` = `20·log₁₀(μ / σ)`.
- **Curves:** the **measured** PTC bins (not the model line), drawn left-to-right, one color per channel. The same `R/G1/G2/B` toggles from the PTC panel apply.
- **Dashed guides:** **`20 dB (Acceptable)`** (amber) and **`30 dB (Clean)`** (green).

| SNR (dB) | Linear ratio | Meaning |
|---|---|---|
| **0 dB** | 1 : 1 | Signal equals noise. This is the foot of the engineering dynamic range (Tab 6 DR card) — the image is pure noise here. |
| **20 dB** | 10 : 1 | **Acceptable**: noise is visible in flat areas but the image is usable (e.g. dark parts of a photo after lifting shadows). |
| **30 dB** | ≈ 31.6 : 1 | **Clean**: photographic-quality noise level, comfortable for midtones and shadows you want to print. |

Reading tips:

- In the **shot-noise regime** every EV you gain raises SNR by about **3 dB** (a doubling of signal ↑ √2 in SNR). In the **read-noise regime** it rises by about **6 dB per EV**. The point where the curve changes from steep to shallow marks the PTC knee.
- Find the EV where each curve crosses **20 dB** and **30 dB**; the distance from `0 EV` to those crossings is the *photographic* dynamic range at that quality, always smaller than the engineering DR.
- Parallel offsets between channels mostly reflect different gain/sensitivity per color before white balance; `G1` and `G2` should be nearly identical.

---

## 7. Spatial Noise Map

![Tab 6 — Spatial Noise Map, Raw Patch Residual Inspector & Per-Channel Model on Leica M EV1](images/06-noise-analysis-spatial.png)
*Lower half of Tab 6 on Leica M EV1 (`L1000291.DNG`): Inferno spatial noise heatmap with quiet-zone presets and active patch marker, `64×64` amplified ±3σ high-pass CFA grain residual, full 4-channel Poisson–Gaussian model table (`R² = 0.988–0.995`), and isolated hot-pixel detector.*

**Panel:** *Spatial Noise Map — Click anywhere on the sensor map to inspect local raw noise & grain residual.* A false-color heatmap of the whole active sensor, built from the **`G1`** tile grid (each map cell = one 32 × 32-pixel tile). It uses the **Inferno** palette (dark indigo → magenta → crimson → amber → pale yellow) with a **Low … High** color bar underneath.

**Metric selector** (default `Noise σ`):

| Button | Color encodes |
|---|---|
| **Noise σ** | `log₁₀` of each tile's local Haar σ (DN) — bright = noisier. |
| **SNR (dB)** | `20·log₁₀(μ/σ)` per tile — bright = cleaner. |
| **Signal** | `log₁₀` of the tile's mean signal above black — a raw exposure map. |

Reading it:

- The palette is **auto-stretched between the 2nd and 98th percentile** of valid tiles, so colors are relative to *this image and metric* — the color bar has no numbers and one map can't be compared with another by color alone. Use the patch inspector for real values.
- Overlay `Noise σ` vs `Signal`: if they look alike, noise follows the brightness (shot noise). Tiles brighter in `Noise σ` than in `Signal` reveal texture, edges, banding or hot spots.
- Tiles that were **excluded** (more than ≈ 5 % clipped) are still painted, but with a degenerate value (σ forced to a tiny number): they show as the extreme end of the scale — dark in `Noise σ`, bright in `SNR (dB)` — so treat blown-out areas as meaningless.
- Only the largest-whole-tile region is covered, with a rim of up to 31 sensor pixels unmeasured.

**Quiet Patches presets** (button row above the map): up to three buttons — **Quietest Shadow**, **Quietest Midtone**, **Quietest Highlight** — each labelled with its σ (e.g. `(σ=2.1)`). They jump the inspector to the lowest-noise flat tile in the 0.3–8 %, 8–35 % and 35–90 % signal zones. These are the best places to read honest noise values. If none exist, the bar says *"Click any region on the heatmap to inspect local raw noise"*.

**Click-to-inspect:** click any point on the map; a **white marker box** shows the patch location and the Raw Patch Inspector refreshes. On load the app auto-inspects the *Quietest Midtone* patch (falling back to the first available preset, or the sensor center).

While computing, a badge reads *"Analyzing raw sensor noise…"*.

---

## 8. Raw Patch Inspector

**Panel:** *Raw Patch Inspector (x, y) · w×h px — High-pass amplified CFA noise residual.* Header shows the **top-left** coordinate of the analysed patch (0-based sensor coordinates, snapped to even pixels so the Bayer phase is preserved) and its size.

**Patch size:** `32px`, `64px` (default), `128px` — the patch is a square of that many *sensor pixels* centered on the click (i.e. 16/32/64 samples per channel side). Larger patches average more samples (more stable σ) but may include structure; smaller patches isolate flat spots and hot pixels. Changing the size re-inspects the current spot.

### 8.1 The residual image

Each photosite's residual is its value **minus the mean of its four same-channel neighbours** (up/down/left/right in its own sub-channel; edges replicate). The picture is neutral gray (128) for zero residual, lighter for positive, darker for negative — so it is a pure high-pass *"noise grain"* picture of the CFA, with scene brightness removed.

- **Scaling:** the 95th-percentile of `|residual|` (minimum 1 DN) is mapped to ±115 gray levels; the caption reads **`95th |residual| = ±<x> DN`**. (The panel subtitle calls this "±3σ"; for Gaussian noise the 95th percentile of this residual is ≈ 2.2σ, so the scale is *approximately* ±2–3σ.)
- **Subtle color tint:** each photosite is tinted toward its own filter color for positive residuals and toward the complement for negative ones (R sites red/cyan, G sites green/magenta, B sites blue/yellow), at reduced strength, so **luma-like** (all channels in sync) vs. **chroma** noise can be told apart.
- **What to look for:**
  - A uniform salt-and-pepper grain = healthy, uncorrelated white noise.
  - **Horizontal/vertical streaks** = row/column banding.
  - **Checkerboard or 2×2 patterns** = G1/G2 or per-phase gain mismatch.
  - **Blotchy, soft clumps** instead of single-pixel grain = spatial noise reduction already applied in the file.
  - **A single bright/dark dot** on a flat gray field = hot or dead pixel (click rows in the [hot-pixel table](#10-isolated-hot--outlier-pixels) to centre on them).
  - **Structure** (edges, outlines) = the patch contains detail, so its numbers are not pure noise.

### 8.2 The patch table

| Column | Meaning |
|---|---|
| **Ch** | Channel (`R`, `G1`, `G2`, `B`). |
| **Mean DN** | Mean signal **above black** for this channel in the patch. |
| **Raw Std** | Plain standard deviation of the patch's samples — includes gradients, texture and structure. |
| **Haar σ** | The unbiased 2D Haar noise σ (same stencil as §2.2, over the patch; **bold**). The honest noise estimate for this patch. |
| **SNR (dB)** | `20·log₁₀(Mean / Haar σ)`. |
| **Min / Max** | Smallest / largest raw DN (not black-subtracted) in the patch. |

**`Raw Std` vs `Haar σ`:** in a truly flat region they are nearly equal. `Raw Std ≫ Haar σ` means the patch holds gradients or detail that the Haar stencil rejected. If `Haar σ` is also high there, the stencil is seeing real high-frequency content (or hot pixels). Note that the patch uses the plain Haar mean (without the per-tile robust cap used for the PTC), so a lone outlier raises it.

---

## 9. Per-Channel Poisson–Gaussian Model table

**Panel:** *Per-Channel Poisson–Gaussian Model — estimated read noise, conversion gain, full-well capacity, and engineering dynamic range.* One row per channel, each with its own black level:

| Column | Meaning |
|---|---|
| **Ch** | Channel. |
| **Read σ (DN)** | `σ_read` (3 decimals), per §2.4. |
| **Gain (DN/e⁻)** | `g`, 5 decimals. |
| **FWC (e⁻)** | `(White − Black)/g`, or `—` when the gain is unavailable. |
| **DR (EV)** | `log₂((White − Black)/σ_read)` (bold). |
| **SNR Shad / Mid / Hi** | Model SNR at 2 % / 18 % / 65 % of the linear range, in dB. |
| **PTC R²** | Fit quality on log-variance (4 decimals). |

Use it to compare channels: read noise and gain should agree between `G1` and `G2` (same filter); `R` and `B` differ because of their sensitivity and the black level assigned to them. Large `G1`/`G2` disagreements are a sign of poor estimates (check R² and the caveats) or of genuine green imbalance.

---

## 10. Isolated Hot / Outlier Pixels

**Panel:** *Isolated Hot / Outlier Pixels — Click any row to inspect that pixel's local patch & noise residual.* The header reads `<n> hot (> +<threshold> DN) · <n> dead`.

**Search area:** only inside the DNG **`DefaultCrop`** (excluding optical-black and junk border columns), and at least 2 pixels away from the crop edge. Each pixel is compared with its **four nearest same-channel neighbours** (2 pixels left/right/above/below).

**Hot pixel criteria (both must hold):**

1. `value − max(neighbours) > threshold` where `threshold = max(800 DN, 0.25 × (WhiteLevel − min(BlackLevel)))`.
2. **Neighbour smoothness:** `(max(neighbours) − min(neighbours)) < 0.35 × (value − max(neighbours))` — the surrounding area must be flat compared with the spike, so a sharp highlight edge or specular point on a textured area does not count.

**Dead pixel criteria (counted in the header only):** `DN ≤ 1`, with a neighbourhood that is well above black (`min(neighbours) > max(blackLevel₀₀ + 200, 400)`) and smooth (`max − min < 0.35 × min(neighbours)`).

The table lists up to the **12 strongest** hot pixels, sorted by excess:

| Column | Meaning |
|---|---|
| **Coords (x, y)** | 0-based sensor coordinates (same system as Tab 4's probe). |
| **Channel** | `R`, `G1`, `G2`, or `B` (colored). |
| **Raw DN** | Stored value. |
| **Excess above Neighbors** | `+` DN above the brightest of its four neighbours. |

Clicking a row centres the Patch Inspector (and the map marker) on that pixel. If nothing qualifies the table says *"No isolated hot-pixel outliers detected above threshold"*.

> [!NOTE]
> A small, sharp star or LED against dark sky can look like an isolated bright pixel and pass the smoothness test. Confirm with Tab 4: probe the pixel and read its 5×5 neighbourhood, or look for the same coordinates in a second frame. Real sensor hot pixels repeat at identical coordinates in every frame.

---

## 11. Suggested workflow

1. Open the tab and glance at the **cards**: read noise (G1), DR, gain/FWC. Check R² and whether *"Insufficient signal spread"* appears.
2. Look at the **PTC**: a flat floor on the left, slope-½ on the right, dots on the curve. If either end is missing, apply the [caveats](#3-single-frame-estimation-caveats).
3. Use the **SNR chart** to find the EV where each channel reaches 20 dB and 30 dB.
4. Check **Green Balance** and **banding**, then open the **Noise σ** map and click the **Quietest Shadow** preset to see the grain, banding or maze residual.
5. Click the hot-pixel rows to inspect any flagged pixel, then verify it in [Tab 4](04-raw-sensor-inspector.md) using the probe and the 5×5 neighbourhood.
6. Compare the numbers across ISOs of the same camera to see gain rise, FWC fall, and read noise (in electrons) change at dual-gain ISO steps.

---

[← Docs Index](README.md) · [← Tab 5: Conversion Pipeline](05-conversion-pipeline.md) · [Tab 4: Raw Sensor Inspector](04-raw-sensor-inspector.md)
