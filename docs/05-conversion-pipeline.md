# Tab 5 — Conversion Pipeline

[← Docs Index](README.md) · [← Tab 4: Raw Sensor Inspector](04-raw-sensor-inspector.md) · [Tab 6: Noise Analysis →](06-noise-analysis.md)

**Tab 5 turns the raw Bayer mosaic into a viewable RGB image, one stage at a time, with a pure-Julia, multithreaded pipeline (`src/pipeline.jl`).** You can stop the pipeline after any of its five stages and look at the intermediate result. You can swap between five demosaicing algorithms. You can compare the result against LibRaw's reference renderer or the camera's embedded JPEG, inspect pixels at up to 400%, and export a full-resolution file when you are happy with it.

Everything on this tab is re-rendered by the Julia server on demand. The preview is a PNG produced by the same code that does the full-resolution export.

**Contents**

1. [Layout at a glance](#layout-at-a-glance)
2. [The 5-stage stepper](#the-5-stage-stepper)
3. [Demosaicing algorithms explained and compared](#demosaicing-algorithms-explained-and-compared)
4. [Parameters guide](#parameters-guide)
5. [Detail inspection toolkit](#detail-inspection-toolkit)
6. [Split-screen compare vs. amplified difference view](#split-screen-compare-vs-amplified-difference-view)
7. [Per-stage timing bar](#per-stage-timing-bar)
8. [Output RGB histogram](#output-rgb-histogram)
9. [Full-resolution export](#full-resolution-export)
10. [Tips and gotchas](#tips-and-gotchas)

---

## Layout at a glance

![Tab 5 — Conversion Pipeline 200% Split-Screen RCD vs Bilinear on Leica Q3](images/05-pipeline-split-200.png)
*Tab 5 on Leica Q3 (`Q1002754.DNG`) at `200%` native 1:1 sensor ROI (`446×268` crop of `6336×9520`, rendered in `10.4 ms`): Split-Screen comparison between `Pure-Julia (bilinear)` on the left and `Pure-Julia (rcd)` on the right, with the corner Navigator Minimap and 5-stage stepper above.*

| Area | What it holds |
|---|---|
| **Stepper** (top card) | Five buttons: `1 Raw Norm` → `2 White Balance` → `3 Demosaic` → `4 Color Matrix` → `5 Final`. The active stage is highlighted. `5 Final` is selected when the tab first opens. |
| **Pipeline Parameters** (left sidebar) | `Demosaic Algorithm`, `White Balance` (+ `Red Gain` / `Blue Gain` sliders in custom mode), `Exposure Compensation`, `Apply DNG BaselineExposure`, `Apply DefaultCrop`, `Apply DNG Lens Warp`, `Output Color Space`, `Tone Curve / OETF`, `Interactive Preview Size`, `Compare Against`, and the `Export Full-Resolution Image…` button. A `Reset` button sits in the header. |
| **Pipeline Output** (main card) | Header shows the rendered size badge (e.g. `1400 × 933 (full: 6000 × 4000)`) and a `Julia Pipeline: … ms` pill. Below it are the `Zoom` toolbar, the `Compare` toolbar (only visible while a comparison is active), the image stage, a HUD line, and the per-stage timing bar. |
| **Output RGB Histogram** | 256-bin R/G/B histogram of the rendered output, with a `Linear` / `Log` switch. |

A translucent badge (`Running Julia pipeline…`) appears over the image while a render is in flight. Slider drags are debounced (≈130 ms). Other controls re-render immediately. If you change something while a render is running, the older result is discarded.

---

## The 5-stage stepper

Each button re-runs the pipeline **up to and including** that stage and shows the result. The later stages never run, which is why the timing bar gets shorter when you pick an early stage.

```mermaid
flowchart LR
    A["Raw DNs<br/>(UInt16 Bayer)"] --> S1["1 Raw Norm<br/>linearize, subtract black, normalize"]
    S1 --> S2["2 White Balance<br/>per-channel gains"]
    S2 --> S3["3 Demosaic<br/>Bayer to camera RGB"]
    S3 --> S4["4 Color Matrix<br/>camera RGB to sRGB / P3"]
    S4 --> S5["5 Final<br/>exposure, tone curve, crop, orientation"]
```

### Which parameter affects which stage

| Parameter | 1 Raw Norm | 2 White Balance | 3 Demosaic | 4 Color Matrix | 5 Final |
|---|:-:|:-:|:-:|:-:|:-:|
| Apply DefaultCrop, Interactive Preview Size | ✔ | ✔ | ✔ | ✔ | ✔ |
| White Balance mode / gains | | ✔ | ✔ | ✔ | ✔ |
| Demosaic Algorithm, Apply DNG Lens Warp | | | ✔ | ✔ | ✔ |
| Output Color Space | | | | ✔ | ✔ |
| Exposure EV, BaselineExposure, Tone Curve | | | | | ✔ |

If you change a parameter and the stage you are viewing does not move, this table tells you why. For example, the `Tone Curve` dropdown does nothing at stage 3. EXIF `Orientation` (1–8) is applied to every stage, so all five views are upright.

### Stage 1 — Raw Norm

*Linearize & Black/White.*

**What the code does**
1. If the DNG has a `LinearizationTable`, each digital number (DN) is mapped through it.
2. The per-phase `BlackLevel` (one value for each of the four positions of the 2×2 CFA tile) is subtracted.
3. The result is divided by `WhiteLevel − BlackLevel` and clamped to `[0, 1]`.
4. The DefaultCrop region (if enabled) is cut out here, aligned to an even sensor coordinate so the 2×2 Bayer phase is preserved.

**What you see.** A *colored mosaic*, not a normal photo. Each photosite is painted only in its own filter color: red pixels are pure red, green pixels pure green, blue pixels pure blue. The viewer applies an sRGB curve so the mosaic is visible. At **Fit** the mosaic blends into a strongly **green-tinted** image. At **200% / 400%** you can see the individual R/G/B dots.

**Why it looks like this**
- **Green cast.** The green filter passes more light than the red and blue filters. Green photosites also outnumber red and blue 2:1. A neutral gray card therefore produces a larger normalized value in green photosites than in red or blue ones. The sensor has not been told yet that the scene is neutral.
- **Single-channel pixels.** Nothing has been interpolated. The other two channels of each pixel are simply zero in this visualization.
- **Histogram spike at 0.** Because of that, the R channel is 0 in about 75% of pixels, and G is 0 in about 50%. See [Output RGB Histogram](#output-rgb-histogram).

### Stage 2 — White Balance

*AsShot / Custom Gains.*

**What the code does.** Multiplies every photosite by its channel's gain and clamps to `[0, 1]`. The three modes are described under [White Balance](#white-balance).

**What you see.** The same colored mosaic, but the green cast is gone for the as-shot case. In a neutral area the red, green and blue dots now have about equal brightness, so the area reads as neutral gray when the eye averages them. With `None (Unity 1, 1, 1)` the picture stays identical to stage 1 (green cast). With `Custom R / B Multipliers`, the Red Gain and Blue Gain sliders change how warm or cool the picture looks.

**Why highlights matter.** The `As Shot` gains are rescaled so the smallest gain is exactly 1.0 (green for normal Bayer sensors). R and B are multiplied up, never G down. This is *highlight-safe* and avoids lowering the white point. The clamp at 1.0 means that a red or blue photosite pushed over 1.0 is clipped permanently. Bright, warm-lit highlights can therefore lose R or B channel information at this stage.

### Stage 3 — Demosaic

*Bayer → Camera RGB.*

**What the code does.** Runs the selected algorithm (see the [next section](#demosaicing-algorithms-explained-and-compared)) to estimate the two missing channels at every pixel. The output is a true three-channel image in the **camera's native RGB primaries**, still in **linear light**.

**What you see.** A full-color picture that is **dark, flat in the shadows and contrasty, with a muted, tinted color rendering**.

**Why it looks like this**
- **Dark.** The values are linear light, but they are stored into an 8-bit PNG without a transfer function. Mid-gray scene brightness (about 18% reflectance) is shown at about 18% of full scale, i.e. quite dark. The sRGB OETF is only applied at stage 5.
- **Odd color.** The color is expressed in the *camera's* RGB, whose spectral sensitivities are not the sRGB primaries. Typical symptoms are desaturated or hue-shifted colors, such as yellowish greens or muddy blues.
- **Demosaic artifacts become visible here** at 200–400%, because no later processing hides them. The demosaic selector is the main parameter that changes this view.

### Stage 4 — Color Matrix

*Camera → Working RGB.*

**What the code does.** Multiplies every pixel by the 3×3 matrix computed from the DNG's color calibration (`ColorMatrix1/2`, `ForwardMatrix1/2`, `AsShotNeutral`), interpolated for the scene's color temperature. See [Tab 3](03-previews-and-calibration.md) for how this matrix is derived. The matrix goes to Linear sRGB or Linear Display P3. With **Camera Raw** no matrix is applied. At this stage values are clamped to `[0, 1]`.

**What you see.** Still **dark and linear**, but the **hues are now correct**: skies are blue, foliage is green rather than yellow-olive, skin tones sit where they should. Compare with stage 3 by clicking back and forth.

**With `Camera Raw (No Matrix)`** stage 4 is identical to stage 3 apart from the clamp, which is exactly why this option exists. It lets you see what the color matrix contributes.

### Stage 5 — Final

*Exposure & Tone Curve.*

**What the code does**
1. Applies a gain of `2^(Exposure Compensation + BaselineExposure)`. BaselineExposure is included only if its checkbox is on.
2. Applies the chosen tone curve / OETF.
3. Crops to DefaultCrop if that was not already done in stage 1, then applies EXIF orientation.

At stage 5 the color-matrix output is **not** clamped at 1.0 before the tone curve, so the curve (especially `Filmic Shoulder`) can compress values that went above 1.0.

**What you see.** The finished, display-ready picture: correct brightness, contrast and color. This is the image that [export](#full-resolution-export) produces.

| Stage | Data | Brightness | Color |
|---|---|---|---|
| 1 Raw Norm | single-channel mosaic, linear (visualized with sRGB curve) | visible | strong green tint, R/G/B dots |
| 2 White Balance | single-channel mosaic, WB-corrected | visible | neutral on average, R/G/B dots |
| 3 Demosaic | RGB, linear, camera primaries | dark | desaturated or hue-shifted |
| 4 Color Matrix | RGB, linear, sRGB or P3 primaries | dark | correct hues |
| 5 Final | RGB, tone-mapped and gamma-encoded | correct | final look |

---

## Demosaicing algorithms explained and compared

A Bayer sensor records only **one** color per photosite. Demosaicing estimates the other two colors at each pixel from neighbors. Every algorithm below is implemented in pure Julia and is selectable in **Demosaic Algorithm** (the default is `Malvar-He-Cutler 5×5`). Two further options (LibRaw and the embedded JPEG) are reference renderers that you can only choose under **Compare Against**.

### Comparison table

| Algorithm | Neighborhood | Edge-aware? | Output size | Relative speed | Best for | Typical artifacts |
|---|---|---|---|---|---|---|
| **Half-Res 2×2 (Ultra-Fast)** | one 2×2 CFA tile → 1 pixel | n/a | **½ width × ½ height** | fastest | Instant previews, artifact-free color reference | Resolution loss only |
| **Bilinear 3×3 (Educational)** | 3×3 | no | full | very fast | Learning, baseline for comparison | Zippering, false color, soft edges |
| **Malvar-He-Cutler 5×5 (Fast Sharp)** | 5×5 fixed filters | gradient-corrected, not directional | full | fast | Good general default | Mild zippering and color fringing on fine detail |
| **Hamilton–Adams + Median (Adobe ACR Style)** | 5-pixel taps + 3×3 median | yes (H/V and diagonal) | full | medium | Clean edges, suppressed false color | Slight softening / chroma smoothing of tiny colored detail |
| **RCD Ratio-Corrected (Capture One Style)** | up to 7-pixel taps, 3 passes | yes (V/H, N/S/E/W, diagonal) | full | slowest of the five | Crispest edges and fine texture | Over-sharpening or "maze" cells in very noisy or very fine textures (rare) |

### How each algorithm works

#### Half-Res 2×2
Takes each 2×2 CFA tile and collapses it into a **single RGB pixel**. R is the red photosite, B is the blue photosite, and G is the average of the two greens. **No interpolation happens**, so there is no demosaic error at all. The price is that the output has half the linear resolution (¼ of the pixels). In the 1:1 / 200% / 400% ROI views this mode is shown at the matching 1:1 sensor footprint by replicating each superpixel 2×2 (nearest-neighbor), so each color block is visibly twice as big as one photosite. **Look for:** chunky blocks at 200–400%. Use it as the ground truth for color and the baseline for "how much resolution did the others recover?"

#### Bilinear 3×3
At each photosite, the missing channels are the plain average of the nearest photosites that carry them. For example, at a red site the green estimate is the average of the 4 axial neighbors, and the blue estimate is the average of the 4 diagonal neighbors. At a green site, R and B each come from their 2 axial neighbors. It uses a parity-preserving mirror at the image border. **Look for:** soft edges everywhere, **zippering** (alternating light/dark stair-steps along diagonal edges), and **false color** (colored fringes on black/white detail, such as fences, text and power lines).

#### Malvar–He–Cutler 5×5 (ICASSP 2004)
Linear interpolation with a **gradient correction**: the neighbors' average is nudged by the Laplacian of the channel that *is* measured at that site. This is done with five small fixed 5×5 filters, one per site type. The correction uses the idea that edges in R, G and B are correlated, so it recovers sharper edges than bilinear at nearly the same cost. **Look for:** much less blur than bilinear, but some residual zippering and color fringing on one-pixel-wide lines, because the filters are the same in every direction and do not adapt to edge direction.

#### Hamilton–Adams + Median (Adobe ACR style)
A classic *directional* approach in three passes (`_ha_green_pass!`, `_ha_chroma_pass!`, `_ha_median_assemble!`):
1. **Green** at each R/B site is interpolated both horizontally and vertically, using the second derivative of the site's own color as a correction (a 5-pixel kernel). The two estimates are blended with weights `1/(gradient + ε)²`, so the direction with *less* variation dominates.
2. **Color differences** `R − G` and `B − G` are computed. Missing R/B are interpolated along the better of the two diagonals (at R/B sites) or from axial neighbors (at G sites).
3. A **3×3 median** is applied to the color-difference planes, and `R = G + median(R − G)` and `B = G + median(B − G)` are reconstructed.

The median step removes isolated color outliers. **Look for:** very clean edges and notably less false color than Malvar. The median can slightly smooth tiny colored details (such as a one-pixel red wire) and can leave a faint desaturation on single-pixel colored speckles.

#### RCD — Ratio-Corrected Demosaicing (Sanz Rodriguez 2017, Capture One / RawTherapee style)
A multi-pass method tuned for detail:
1. A 3×3 low-pass `[1 2 1; 2 4 2; 1 2 1]/16` of the mosaic is computed and a **vertical/horizontal discrimination map** (`VH`) is built from second-order directional energy over a 5×5 window, then smoothed.
2. **Green** at R/B sites is estimated in four directions (N, S, E, W). **One-sided gradients** weight each estimate (this prevents halos across sharp silhouettes). A **ratio correction** from the low-pass image keeps the estimate consistent with local brightness trends, with clamping in the shadows for stability.
3. **R at B sites and B at R sites** are filled using diagonal (NW–SE vs. NE–SW) gradients.
4. **R and B at green sites** use horizontal/vertical color differences, blended by the `VH` map.

**Look for:** the sharpest results of the five, fine textures such as foliage, fabric and feathers retained, and low false color. Because it relies on local statistics, extremely noisy, very-high-ISO files may show subtle *maze*-like cell patterns in flat gray areas. Compare against Hamilton–Adams there.

#### LibRaw Reference (AHD) *(Compare Against only)*
LibRaw's built-in `dcraw_process` pipeline, run through the bundled `LibRaw_jll`. It is labelled **AHD** (Adaptive Homogeneity-Directed) and is the standard of reference in the open-source world. Auto-brightness is turned off, and camera white balance is used unless Tab 5's White Balance is `None`. Color is output as sRGB, or camera space if `Output Color Space` is `Camera Raw`. It is a *whole-pipeline* reference: LibRaw applies its **own** color science and gamma. The difference you see against a Pure-Julia render therefore includes color and tone differences as well as demosaic differences (see [the diff section](#interpreting-mae-rmse-and-max-δ)). The preview crops it to the same DefaultCrop and orientation, so Fit-mode images line up.

#### Embedded Camera JPEG *(Compare Against only)*
The **largest embedded preview** from the DNG (see [Tab 3](03-previews-and-calibration.md)), oriented upright and, when zoomed, cropped to the same region and resampled with smoothing to match your ROI. If a DNG has no embedded preview, a toast says so and no comparison appears. If the largest preview is not full-size, a toast tells you its dimensions. This is the camera's own look: its tone curve, color rendering, sharpening and noise reduction. It is a *look* reference, not a pixel-accurate one, so expect large diffs from tone and color alone.

### Pixel-level comparison guide (200%–400%)

Always evaluate demosaicers at **200% or 400%**. At **Fit** the preview is built by averaging Bayer blocks down to your preview size, which hides demosaic differences entirely.

| Artifact | What it looks like | Where to find it | Worst offenders |
|---|---|---|---|
| **Softness** | Edges lack bite and fine texture is smeared | Foliage, fabric weave, text edges, hair | Half-Res (by design), Bilinear |
| **Zippering** | Alternating bright/dark "teeth" along near-horizontal or diagonal edges | High-contrast edges at shallow angles (roof lines, window frames) | Bilinear, Malvar |
| **False color** | Magenta / cyan / green / orange fringes on neutral detail | Black text on white paper, wires against sky, fences, specular highlights | Bilinear, Malvar |
| **Maze / worm patterns** | Wavy, labyrinth-like cells in flat or finely textured areas | Fine repetitive textures, near the Nyquist limit, noisy flat regions | Over-aggressive directional choices (RCD / Hamilton–Adams in noise) or G1/G2 imbalance |
| **Halos / overshoot** | A bright or dark ring along silhouettes | Backlit edges | Sharpening-prone kernels |
| **Chroma smoothing** | Tiny colored details turn gray | One-pixel colored lines (red wire on sky) | Hamilton–Adams median |

**A good test recipe:** pick a stage (`5 Final`), choose `Compare Against → Pure-Julia: Bilinear (3×3)`, and zoom to 400% on a high-contrast diagonal edge. Drag the split handle across it. Repeat with each algorithm as the *primary* in the sidebar.

---

## Parameters guide

All parameters are in the **Pipeline Parameters** sidebar. `Reset` returns the stage to `5 Final`, Demosaic to `Malvar-He-Cutler 5×5`, white balance to `As Shot`, custom gains to the file's as-shot R/B values, exposure to `+0.00 EV`, `BaselineExposure` and `DefaultCrop` on, `Apply DNG Lens Warp` off, `sRGB` color space and `sRGB` tone curve, and zoom to Fit. It does **not** change `Interactive Preview Size` or `Compare Against`.

### Demosaic Algorithm
`Malvar-He-Cutler 5×5 (Fast Sharp)` (default), `RCD Ratio-Corrected (Capture One Style)`, `Hamilton–Adams + Median (Adobe ACR Style)`, `Bilinear 3×3 (Educational)`, `Half-Res 2×2 (Ultra-Fast)`. See the [algorithm section](#demosaicing-algorithms-explained-and-compared).

### White Balance
| Option | Gains `(R, G, B)` | Use it to |
|---|---|---|
| **As Shot (DNG Neutral)** | From the DNG's `AsShotNeutral`, rescaled so the smallest gain is 1.0 | Reproduce the camera's intended white balance. Falls back to unity gains if the DNG's values are missing or invalid. |
| **None (Unity 1, 1, 1)** | `(1, 1, 1)` | See the raw, un-balanced response (green cast). Teaching and diagnosis. |
| **Custom R / B Multipliers** | `(Red Gain, 1.0, Blue Gain)` | Hand-tune the balance. Selecting this reveals two sliders, **Red Gain** and **Blue Gain** (range 0.40–3.50, step 0.02). Green is fixed at 1.0. |

The custom sliders start at the file's as-shot R and B gains (clamped to the slider range) whenever you open a file. Switch to `Custom` and nudge them to make a small correction. Raising Red Gain warms the image. Raising Blue Gain cools it.

### Exposure Compensation (EV)
Slider from **−3.0 to +3.0 EV** in 0.1 steps, displayed as e.g. `+0.70 EV`. It multiplies linear light by `2^EV` in **stage 5 only**, before the tone curve. Positive values brighten. Because white balance and demosaic already clamped data to 1.0, raising EV cannot restore clipped highlights. It can lift shadows (with more noise).

### Apply DNG BaselineExposure
Checked by default. Adds the DNG tag's `BaselineExposure` (the manufacturer's recommended exposure offset for this camera model) to your EV. Uncheck it to see the "un-offset" rendering. If the file has no `BaselineExposure`, this has no effect. It applies to every tone curve, including `Linear`.

### Apply DefaultCrop
Checked by default. Crops the output to the DNG's `DefaultCropOrigin` / `DefaultCropSize`, which removes the non-image border and lens-correction margins. Uncheck it to see the full active sensor area, including the border pixels. The crop is applied at stage 1, so all stages show the same framing, and it is rounded to an even coordinate to keep the Bayer phase. If the file has no DefaultCrop, nothing changes.

### Apply DNG Lens Warp
Unchecked by default. Applies any embedded DNG geometric warp opcode (`WarpRectilinear` or `WarpFisheye`, per DNG Spec Chapter 7) **post-demosaic in linear camera RGB** (immediately after Stage 3, matching `OpcodeList3`):

- **Active on Stages 3–5** (`Demosaic`, `Color Matrix`, `Final`), in both **Fit** mode and native **1:1 / 200% / 400% ROI** zoom (the server automatically inverse-maps the zoomed tile's bounding box back to the required raw sensor patch before demosaicing), as well as in **Full-Resolution Export**.
- **Disabled on Bayer Stages 1–2** (`Raw Norm`, `White Balance`) because raw Bayer mosaics cannot be geometrically warped without destroying the CFA, and disabled on DNGs that have no warp opcode.
- **Comparison behavior:** When enabled, the warp is applied to both Pure-Julia comparison algorithms and **LibRaw Reference** (which does not apply DNG warp opcodes natively), while **Embedded Camera JPEG** is left untouched because the camera already baked the correction into its JPEG. Turning this on for files like the Leica Q3 brings Pure-Julia and LibRaw into pixel-level geometric alignment with the embedded camera JPEG (inspect the warp vector field and lateral CA in [Tab 3](03-previews-and-calibration.md#warp-vector-field--chromatic-δ-rb-visualization)).

### Output Color Space
| Option | Matrix | Notes |
|---|---|---|
| **sRGB (Rec.709 Primaries)** | `camera_to_srgb` | Safe for any screen and the web. |
| **Display P3 (Wide Gamut)** | `camera_to_p3` | Wider gamut. The same sRGB-style transfer function is applied. **No ICC profile is embedded in the preview PNG or exported files**, so on a color-managed viewer that assumes sRGB the picture can look oversaturated. |
| **Camera Raw (No Matrix)** | none | Skips stage 4. Colors look muted and tinted. Useful for seeing the effect of the matrix. |

### Tone Curve / OETF
Applied in stage 5, after the exposure gain.

| Option | What it does | Look |
|---|---|---|
| **sRGB OETF (Standard)** | The standard piecewise sRGB transfer function. | Neutral, faithful, bright highlights clip at 1.0. |
| **Filmic Shoulder (ACES-like)** | A rational ACES "filmic" curve (`x(2.51x+0.03) / (x(2.43x+0.59)+0.14)`) followed by the sRGB OETF. | More contrast, rolled-off highlights, deeper blacks. Can recover highlight detail above 1.0. |
| **DNG ProfileToneCurve** | The camera profile's embedded tone curve (4096-entry LUT), then sRGB OETF. | The manufacturer's intended contrast. **If the DNG has no ProfileToneCurve, the code silently falls back to the plain sRGB OETF.** See the curve in [Tab 3](03-previews-and-calibration.md). |
| **Linear (No Gamma)** | Just the exposure gain, clamped to `[0, 1]`. | Dark and flat. Useful to inspect linear data or to export linear-light images. |

### Interactive Preview Size
`900 px (Fast)`, `1400 px (Balanced, default)`, `2048 px (High Detail)`: the longest side of the preview image **when the view is at Fit**.

- **At Fit** the pipeline downsamples *inside the Bayer domain* (averaging whole 2×2 tiles, so the CFA phase stays valid) and then demosaics the smaller mosaic. It is fast even for 60 MP files, but it also means a Fit-view demosaic is **not** the same as a full-resolution demosaic downsampled afterwards. Only when the DNG is already smaller than this size does the preview run at native resolution. The server never upscales.
- **When zoomed (1:1, 200%, 400%)** the preview size setting is **ignored**. The server renders a **native-resolution region of interest (ROI)** with `preview_max_dim = 0`. This ROI is at most 2048 px on a side and sized to fill the viewport (roughly viewport width / zoom). The HUD reports the exact region, e.g. `200% Native Sensor ROI · (2100, 1400) 420×268 px · Drag to pan`. The ROI is rendered with an 8 px even-aligned margin so the 5×5 / 7×7 demosaic kernels have **no edge artifacts**, and the margin is trimmed away afterwards.
- Changing the setting re-renders at Fit and has no visible effect while you are zoomed.

### Compare Against
`Single View (Pure-Julia)` (default), `Pure-Julia: RCD`, `Pure-Julia: Hamilton–Adams`, `Pure-Julia: Malvar-He-Cutler (5×5)`, `Pure-Julia: Bilinear (3×3)`, `Pure-Julia: Half (2×2 Superpixel)`, `LibRaw Reference (AHD)`, `Embedded Camera JPEG`. Choosing anything other than `Single View` reveals the `Compare` toolbar. Details [below](#split-screen-compare-vs-amplified-difference-view).

---

## Detail inspection toolkit

### Zoom modes

The `Zoom` segmented control has four states:

| Button | Meaning | Rendering |
|---|---|---|
| **Fit** | Whole image scaled to the viewport, built from the `Interactive Preview Size` preview | Smooth scaling |
| **1:1** | One output pixel per screen pixel | Native ROI |
| **200%** | Each output pixel shown as 2×2 screen pixels | Native ROI, **crisp pixelated** (nearest-neighbor) |
| **400%** | Each output pixel shown as 4×4 screen pixels | Native ROI, **crisp pixelated** |

At 200% and 400% the browser's smoothing is turned off, so you see true pixels, not interpolated blur. The HUD line at the bottom of the stage always tells you where you are (`Fit · Click image to inspect 200% detail`, or the ROI coordinates and size when zoomed).

### Ways to navigate

| Action | Result |
|---|---|
| **Click the image while at Fit** | Jumps to **200%**, centered on the point you clicked (click-to-inspect). |
| **Scroll wheel over the stage** | Steps through `Fit → 1:1 → 200% → 400%` (scroll up = zoom in, scroll down = zoom out), centered on the pointer position. The page does not scroll. |
| **Click-drag the image (when zoomed)** | **Pans.** The image follows your mouse immediately using the pixels already on screen. When you release, the server renders the newly uncovered region. The drag is clamped to the image bounds. |
| **Drag the split handle** (compare mode) | Moves the split position (see below). Works in both Fit and zoomed views. |
| **Click or drag the Navigator Minimap** | Recenters the detail region (see below). |
| **Zoom buttons** | Jump straight to a zoom level, keeping the current center. |

### Navigator Minimap

A small thumbnail of the whole frame appears in the **bottom-right** corner of the stage whenever you are zoomed (1:1 or more). A rectangle marks the region you are currently viewing (its size reflects the zoom). **Click** anywhere in the minimap to move the view there. **Drag** inside it to scroll continuously. The new region renders when you release the mouse. While you drag the image itself, the rectangle moves live. The minimap is built from the last Fit render, so it appears once a Fit preview of the current file has been rendered.

### Switching files or tabs
Opening a different DNG resets the view to Fit and resets the custom R/B gain sliders to the new file's as-shot values. Your other parameter choices carry over.

---

## Split-screen compare vs. amplified difference view

Pick anything other than `Single View` in **Compare Against** and a **Compare** toolbar appears, with two modes.

### Split

The reference (`LibRaw`, `Embedded JPEG` or the other Julia demosaic) is drawn on the **left** and the primary Pure-Julia render (using the demosaic you chose in the sidebar) on the **right**. Each half has a label tag. A vertical divider with a **⇄** handle separates them. **Drag the handle** left and right to wipe between the two. It works at Fit and at every zoom level. Because both images share the same ROI, details line up pixel-for-pixel, so the best technique is to park the divider on an edge and watch what changes as you move it.

### Diff |A−B|

Replaces the picture with a **per-pixel absolute difference** image `|reference − Pure-Julia|`, computed separately for R, G and B, multiplied by a gain, and clamped at 255. A dropdown next to the toggle sets the amplification: **×1, ×5 (default), ×10, ×20**. The top-left tag reads like `|LibRaw Reference (AHD) − Pure-Julia (rcd)| × 5`. A black pixel means "identical". Brighter means "more different".

> [!NOTE]
> The difference is computed in the browser from the two **8-bit PNG images** as they are displayed. It is a measure of the *visible* difference, in 0–255 code values, for exactly the region on screen (the full Fit image, or the zoomed ROI).

![Tab 5 — 400% Amplified Difference View (|Bilinear − RCD| × 10) on Leica Q3](images/05-pipeline-diff-400.png)
*Tab 5 at `400%` in `Diff |A−B| × 10` mode (`4.8 ms`): `|Pure-Julia (bilinear) − Pure-Julia (rcd)| × 10` exposes bilinear's magenta/blue false-color zippering along high-contrast diagonal statue edges (`MAE 1.12 · RMSE 2.78 · Max Δ 47`).*

### Interpreting MAE, RMSE and Max Δ

A pill next to the gain dropdown shows `MAE … · RMSE … · Max Δ …`, all in 8-bit levels (0–255).

| Metric | Definition | How to read it |
|---|---|---|
| **MAE** | Mean absolute difference over all pixels and all three channels | Typical size of the difference. `< 1` means near-identical; a few levels means a clearly visible but modest difference; tens of levels means big tone or color disagreement. |
| **RMSE** | Square root of the mean squared difference | Like MAE but punishes large errors. **RMSE much greater than MAE** means the error is concentrated in a few strong spots (edges, fringes). RMSE ≈ MAE means a uniform offset (such as a global tone difference). |
| **Max Δ** | Largest single-channel difference anywhere in the region | Worst-case outlier. A large Max Δ with a small MAE points to a few badly wrong pixels (false-color speckle or a hot pixel). |

All three are computed on the on-screen region. They will change as you pan or zoom, and a zoomed ROI that lands on a high-detail area scores worse than the full Fit view.

### Reading the diff image: sharpness vs. false color

The **color** of the diff is the most useful diagnostic, because it tells you *which* channels disagree.

| What the diff looks like | What it means |
|---|---|
| **Neutral gray / white outlines** along edges (R≈G≈B) | **Luminance / sharpness difference.** One algorithm renders the edge crisper or softer than the other. All three channels disagree by the same amount, so the diff is colorless. |
| **Colored fringes: magenta, cyan, green, orange, red or blue** along edges | **Chroma / false-color difference.** At least one channel disagrees more than the others, which is the signature of color interpolation errors, such as false color or zippering in one image. |
| **Fine, regular grid or checkerboard of dots** | **Pattern-level interpolation differences.** The two demosaicers disagree on a per-photosite basis. Typical when comparing against `Bilinear` or `Half` on very fine detail. |
| **Faint uniform tint across flat areas** (any color) | **Global color or tone mismatch.** Different white balance, color matrix, or tone curve. Typical against `LibRaw` and almost certain against the `Embedded Camera JPEG`. |
| **Nearly black, with bright dots at edges only** | The two algorithms agree in smooth regions and differ only on edges. This is the expected pattern for Julia-vs-Julia comparison. |

Tips:
- **Raise the gain** (×10 or ×20) to see subtle differences. Lower it (×1) to judge whether a difference is *actually visible*.
- The cleanest demosaic comparison is **Julia vs. Julia** with the same White Balance, Color Space, Exposure and Tone Curve. Everything but the demosaic matches. Comparing against **LibRaw** adds LibRaw's own color science and tone curve to the difference, and **Embedded JPEG** adds the camera's whole imaging pipeline and a different resolution.
- If you compare the *same* algorithm against itself, the diff is completely black (`MAE 0.00 · RMSE 0.00 · Max Δ 0`).
- The `LibRaw` reference always renders its final output. It ignores the stage stepper, exposure, tone-curve and demosaic selections. Julia comparison renders follow the current stage and every sidebar parameter.

---

## Per-stage timing bar

Under the image is a horizontal bar made of one colored segment per stage that was actually executed, with a legend such as:

`normalize: 12.3 ms` · `white_balance: 4.1 ms` · `demosaic (malvar): 38.7 ms` · `color_matrix (srgb): 6.0 ms` · `tone_curve (srgb): 9.8 ms`

- Segment width is proportional to that stage's share of the *sum* of the stage times (with a small minimum width so tiny stages stay visible). Hover for a tooltip.
- The pill in the card header, `Julia Pipeline: … ms`, shows the total for the render.
- Selecting an earlier stage in the stepper shortens the bar, because later stages are skipped.
- Use it to compare algorithm costs: pick `Half-Res` and then `RCD` and watch the demosaic segment grow. In ROI renders (zoomed) the times are for the ROI plus its small padding, not for the full frame.
- **The first render after launching the server may be much slower** than later ones, because Julia compiles the pipeline code on first use. Run it twice before judging performance.

---

## Output RGB Histogram

A 256-bin histogram of the **image currently rendered by the Julia pipeline**: red, green and blue curves with filled areas, over a 0–255 axis (ticks at `0`, `128`, `255`). When you are zoomed in, it reflects the **zoomed ROI only**, not the whole frame.

The `Linear` / `Log` toggle changes only the vertical scale:

| Mode | Vertical axis | Use it for |
|---|---|---|
| **Linear** | Pixel count | Seeing where most of the tonal mass is. A huge spike dominates the chart and hides everything else. |
| **Log** | `log10(1 + count)` | Seeing the long tails, sparse highlights and shadows, and small spikes at 0 or 255 that indicate clipping. |

What to look for:
- **Spike at 255** (rightmost bin) in one or more channels means clipped highlights in the *output*. Lower the EV or switch to `Filmic Shoulder`. A spike in one channel only (say red) means that channel clipped before the others, which often happens after white-balance multiplication.
- **Spike at 0** means crushed blacks. At stages **1 and 2** this is expected: each photosite exists in only one channel, so about 75% of the red and blue values and about 50% of the green values are zero.
- **Stages 3 and 4** are linear, so the histogram is bunched toward the left. At **stage 5** with the sRGB curve the histogram spreads across the range.
- With `Linear (No Gamma)` at stage 5, the histogram also bunches at the left, like stage 4.

---

## Full-resolution export

`Export Full-Resolution Image…` (bottom of the sidebar) opens the **Export Full-Resolution Image** modal. (`Esc`, the **×**, **Close** or clicking the dark backdrop dismisses it.)

| Field | Options | Notes |
|---|---|---|
| **Conversion Engine** | `Pure-Julia Pipeline` (default), `LibRaw Reference` | Julia uses the current sidebar settings. LibRaw is a separate renderer (see below). |
| **Output Format** | `TIFF (16-bit Archival)` (default), `PNG (Lossless)`, `JPEG (Web / Share)` | Choosing TIFF sets the bit depth to 16; choosing JPEG forces 8-bit and replaces the bit-depth field with a quality slider. |
| **Bit Depth** | `16-bit per channel` (default), `8-bit per channel` | Available for TIFF and PNG. |
| **JPEG Quality** | slider **50–100**, default **92** | Visible only for JPEG. |
| **Output Path** | free text, may be blank | Blank → `exports/<name>_<engine>_<demosaic>.<ext>` under the server's workspace folder (`--dir`). A relative path is resolved against that folder, `~` is expanded, and missing directories are created. |

Click **Run Full-Res Export**. While it runs the button reads `Exporting full resolution…`. On success a green summary shows the **absolute path, dimensions, format and bit depth, file size, and time**, plus a toast. On failure, the error is shown in the modal.

### What is exported

- The export **always renders stage 5 (Final) at full resolution**: `Interactive Preview Size`, zoom and ROI do not matter, and the **stage you have selected in the stepper is ignored**.
- With **Pure-Julia Pipeline**, every sidebar parameter is honored: demosaic, white balance (including custom gains), EV, BaselineExposure, DefaultCrop, DNG Lens Warp, color space and tone curve. A 16-bit export keeps much more tonal precision than the 8-bit preview, which makes it suitable for archival grading.
- With **LibRaw Reference**, only the **white balance on/off** (`None` turns off camera WB, any other mode uses the camera's multipliers), **Camera Raw vs. sRGB output**, **DNG Lens Warp**, and **bit depth** have an effect. LibRaw ignores your demosaic choice, EV, BaselineExposure, tone curve and custom gains, and uses its own output geometry. The default file name still contains the sidebar's demosaic name, but that is cosmetic. `Display P3` is treated as sRGB by LibRaw.
- **No ICC profile is embedded** in any exported file. Remember which color space you chose (`sRGB`, `Display P3`, `Camera Raw`) and tag the file in your editor.
- Full-resolution renders of large sensors can take seconds and use plenty of memory. Launch the server with `julia -t auto` to use all cores.

The same export is available from the command line (`bin/dng-explorer.jl convert …`). See the [root README](../README.md#3-convert-a-dng-from-the-command-line).

---

## Tips and gotchas

- **Evaluate demosaicing at 200–400%, never at Fit.** At Fit the Bayer data is block-averaged first.
- **Clicking through the stepper is the fastest way to build intuition** for what each processing step contributes. Try it with `White Balance → None` and `Output Color Space → Camera Raw` to see the raw, uncorrected rendering.
- **Julia vs. LibRaw ≠ pure demosaic difference.** Use Julia-vs-Julia to isolate demosaic quality.
- **Highlights:** WB gains and the demosaic clamp to 1.0. Exposure and tone curves cannot bring those clipped channels back, though `Filmic Shoulder` can compress color-matrix overshoot.
- **Checkboxes and the Fit preview:** `Apply DefaultCrop` changes the framing of every stage, not just the final image, so toggling it changes the pixel coordinates in the HUD.
- If a render fails, an error toast appears (`Pipeline render error: …`) and the view stays on the last good image.

---

[← Docs Index](README.md) · [← Tab 4: Raw Sensor Inspector](04-raw-sensor-inspector.md) · [Tab 6: Noise Analysis →](06-noise-analysis.md)
