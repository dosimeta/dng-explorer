[← Docs Index](README.md) · [← Tab 2: IFD & Tag Explorer](02-ifd-and-tag-explorer.md) · [Tab 4: Raw Sensor Inspector →](04-raw-sensor-inspector.md)

# Tab 3 — Previews & Calibration

**Tab 3 brings together two things that raw converters normally hide: every JPEG preview embedded inside the DNG, and the complete DNG Specification Chapter 6 color-calibration model.** At the top you can view and download each embedded preview directly from the file bytes without re-encoding. Below that, DngExplorer solves the camera's white balance, correlated color temperature (CCT) and tint, plots the `ProfileToneCurve`, derives the calibrated 3×3 color matrices for CIE XYZ (D50), Linear sRGB, and Display P3, and decodes `OpcodeList1/2/3`. Photographers use it to inspect in-camera JPEGs, check white-balance temperature/tint, and see whether a lens relies on software distortion correction. Color engineers use it to audit `ColorMatrix1/2`, `ForwardMatrix1/2`, Bradford chromatic adaptation, and row-normalized output transforms.

**Contents:** [UI anatomy](#ui-anatomy--controls) · [Interpreting calibration & opcodes](#how-to-interpret-the-visualizations--numbers) · [Practical examples](#practical-examples--diagnostic-tips)

---

## UI Anatomy & Controls

![Tab 3 — Previews, White Balance & ProfileToneCurve on Leica Q3](images/03-previews-calibration.png)
*Top of Tab 3 on Leica Q3 (`Q1002754.DNG`): all three direct-extracted embedded JPEG previews (`720×480`, `1620×1080`, and `9520×6336` Full-Size), White Balance & Photometry panel (`5166 K`, `Tint +0.0041`, `BlackLevel [512, 512, 512, 512]`, `WhiteLevel 16,383`), and the `ProfileToneCurve` SVG plot.*

Tab 3 is organized into four stacked sections (the middle two sit side by side on wide screens): **Embedded Previews & Thumbnails**, **White Balance & Photometry** + **ProfileToneCurve**, **Color Calibration Matrices (DNG Ch. 6)**, and **DNG Opcode Lists**.

### 1. Embedded Previews & Thumbnails

Header: **Embedded Previews & Thumbnails** with a count badge (`0`, `1`, `3`, `4`, …).

Each preview IFD is rendered as a card in the gallery:

| Element | What it shows / does |
|---|---|
| **Thumbnail image** | Served directly from the DNG's embedded bytes. Clicking opens the **Lightbox** at full resolution |
| **Top-left badge** | Source IFD path (e.g. `IFD0/SubIFD[1]`) |
| **Top-right `Full-Size` badge** | Shown when the preview's long edge is ≥ 85% of the raw sensor's long edge (or ≥ 2000 px if raw dimensions are unavailable) |
| **Footer metadata** | Pixel dimensions (`W × H`), extracted byte size, and file offset (`0x…`) |
| **Download** button | Saves the exact extracted bytes as `<filename>_<ifd_path>.jpg` (or `.png` for non-JPEG RGB previews) |

**Lightbox modal:** clicking any preview card opens a full-screen viewer with a header showing `<ifd_path> · W×H · size @ 0xoffset`, a **Download JPEG** button, and **Close (Esc)**.

### 2. White Balance & Photometry card

| Element | Meaning |
|---|---|
| **Subtitle** | `<Camera Model> · Profile: <ProfileName or Embedded> · DNG v<version>` |
| **CCT / Tint pill** (top right, amber) | Estimated Correlated Color Temperature in Kelvin and Planckian tint `Duv`, e.g. `5420 K · Tint +0.0018` |
| **Red / Green / Blue gain bars** | Horizontal bars scaled to `max(2.5, max(gains))`. Right-hand readout shows the white-balance multiplier **`×gain`** followed in parentheses by the raw **`(AsShotNeutral)`** coordinate, both to 3 decimal places |
| **8 Photometry & Geometry boxes** | `BlackLevel (2×2)` · `WhiteLevel` · `BaselineExposure` (signed EV) · `Interp Weight` (`0.000`–`1.000`) · `CFA / Bit Depth` · `DefaultCrop` (`W×H @ (x, y)` or `Full sensor`) · `ActiveArea` (`[top, left, bottom, right]`) · `Linearization LUT` (`Present` or `None (Linear)`) |

### 3. ProfileToneCurve card

- **Subtitle:** reports either `N control knots embedded in DNG ProfileToneCurve` or `Linear identity (no custom ProfileToneCurve embedded)`.
- **SVG plot** (`0.00` to `1.00` on both axes, with `0.25` grid lines):
  - **Dashed gray diagonal:** linear identity $y = x$.
  - **Red curve with shaded area:** the embedded `ProfileToneCurve` (`0xC6FC`) piecewise-linear response.
  - **Red knot dots:** drawn at each `(x, y)` control point when the curve has ≤ 40 knots (omitted on dense LUT-like curves so the line stays readable).

### 4. Color Calibration Matrices (DNG Ch. 6) card

- **Subtitle:** `Illuminant 1: <name> (<CCT> K) · Illuminant 2: <name> (<CCT> K)`.
- **3×3 Matrix Grid:** renders a card for every available matrix in this order (absent matrices are skipped):
  1. **ColorMatrix1** (`<Illum 1> · XYZ → Cam`)
  2. **ColorMatrix2** (`<Illum 2> · XYZ → Cam`)
  3. **Camera → Linear sRGB** (`Calibrated 3×3 (D65)`)
  4. **Camera → Display P3** (`Calibrated 3×3 (D65)`)
  5. **Camera → XYZ (D50)** (`PCS Interpolated`)
  6. **ForwardMatrix1** (`<Illum 1>`)
  7. **ForwardMatrix2** (`<Illum 2>`)

Values are formatted to 4 decimal places; **positive entries are tinted green** and **negative entries are tinted red/pink**, making diagonal dominance and off-diagonal crosstalk easy to spot at a glance.

### 5. DNG Opcode Lists card

- **Header:** `DNG Opcode Lists` with the total opcode count across all three lists.
- **Three cards:** `OpcodeList1` (Raw), `OpcodeList2` (Post-Linearization), `OpcodeList3` (Post-Demosaic), each with a per-list count badge.
- Empty lists show `Empty (0 opcodes)`. Populated lists show one block per opcode with `#<id> <Name>`, a `v<version> · <param_bytes> B` badge, `Flags: <n>`, and a formatted JSON block of the decoded binary parameters.

![Tab 3 — DNG Chapter 6 Color Matrices & Decoded OpcodeList3 on Leica Q3](images/03-calibration-matrices-opcodes.png)
*Lower half of Tab 3 on Leica Q3 (`Q1002754.DNG`): `ColorMatrix1` (StdA 2856 K), `ColorMatrix2` (D65 6504 K), interpolated `Camera → XYZ (D50)`, Bradford-adapted `Camera → Linear sRGB` and `Camera → Display P3`, and the decoded 164-byte `OpcodeList3` `#1 WarpRectilinear` parameters.*

---

## How to Interpret the Visualizations & Numbers

### Direct zero-reencoding preview extraction

When you view or download a preview in Tab 3, DngExplorer does **not** decode and re-compress the JPEG. It locates every IFD classified as `preview_jpeg` or `thumbnail_jpeg`, reads the raw byte stream via `JPEGInterchangeFormat` / `JPEGInterchangeFormatLength` (or `StripOffsets`/`TileOffsets`), and — when the stream starts with JPEG SOI (`0xFF 0xD8`) — walks the JPEG marker segments (handling EXIF APP1 thumbnails, progressive multi-scan `SOS`, `0xFF00` byte stuffing, and `RST0`–`RST7` restart markers) to find the exact `EOI` (`0xFF 0xD9`) and trim any trailing TIFF padding. The downloaded file is byte-for-byte identical to the JPEG the camera wrote.

Why this matters: comparing the camera's own `Full-Size` embedded JPEG with your own render in [Tab 5](05-conversion-pipeline.md) shows the exact effect of the camera's in-body tone curve, sharpening, noise reduction, and optical distortion correction.

### `AsShotNeutral` vs. `wb_gains`, and CCT / Tint (`Duv`)

- **`AsShotNeutral`** (`0xC628`) is a 3-element vector $(n_R, n_G, n_B)$ representing the un-balanced **camera-space RGB response of a neutral gray/white surface** under the scene's lighting. Because Bayer sensors have higher quantum efficiency in green than in red or blue, $n_G$ is typically the largest component (often $1.0$), while $n_R$ and $n_B$ are smaller (e.g. `0.50, 1.00, 0.65`).
- **`wb_gains`** is the inverse, normalized so green = `1.0`:
  $$g_R = \frac{n_G}{n_R}, \qquad g_G = 1.0, \qquad g_B = \frac{n_G}{n_B}$$
  A warm tungsten scene has lots of red light and little blue light, so $n_R$ is relatively large and $n_B$ is small — meaning **$g_B$ is high** (often `×2.0–3.0`) and **$g_R$ is low**. Under cool shade or overcast sky, the opposite holds.
- If `AsShotNeutral` is absent, DngExplorer falls back to `AsShotWhiteXY` (`0xC629`) and projects that chromaticity through `AnalogBalance · CameraCalibration · ColorMatrix` to derive `AsShotNeutral`.
- **CCT & `Duv` Tint:** using the DNG Spec Ch. 6 fixed-point loop (starting at `5003 K`, up to 30 iterations until convergence `< 0.05 K`), DngExplorer maps `AsShotNeutral` back to CIE $(x, y)$, transforms it to CIE 1960 UCS $(u, v)$, and solves the correlated color temperature (Kelvin) and signed Planckian distance `Duv` using **Robertson's (1968) 31-point isotemperature table** (the same table used by the Adobe DNG SDK).
  - **Positive `Duv`** (`+`) lies *above* the Planckian locus (**greenish** cast, common under fluorescent or mixed LED lighting).
  - **Negative `Duv`** (`-`) lies *below* the Planckian locus (**magenta** cast).

### DNG Spec Ch. 6 color pipeline

DNG files calibrate a camera sensor at one or two reference illuminants — typically **Standard Light A** (`2856 K`, tungsten) and **D65** (`6504 K`, daylight). Turning white-balanced camera RGB into linear sRGB or Display P3 follows four steps:

```mermaid
flowchart LR
    A["White-balanced<br/>Camera RGB"] --> B["Interpolated<br/>FM or inv(CM)<br/>at weight w (1/T)"]
    B --> C["CIE XYZ (D50)<br/>DNG PCS"]
    C --> D["Bradford<br/>D50 → D65"]
    D --> E["XYZ_D65 → sRGB / P3<br/>+ Row Normalize<br/>M·[1,1,1] = [1,1,1]"]
```

1. **Inverse-temperature (`1/T`) interpolation (`Interp Weight`):**
   Color temperature along the blackbody locus is much more linear in reciprocal temperature (mireds, $10^6 / T$) than in Kelvin. Given `CalibrationIlluminant1` ($T_1$), `CalibrationIlluminant2` ($T_2$), and the solved scene temperature $T$:
   $$w = \operatorname{clamp}\!\left(\frac{\frac{1}{T} - \frac{1}{T_1}}{\frac{1}{T_2} - \frac{1}{T_1}},\; 0,\; 1\right), \qquad M(T) = (1 - w)\,M_1 + w\,M_2$$
   - `Interp Weight = 0.000` means the scene is at or beyond Illuminant 1 (clamped to $M_1$).
   - `Interp Weight = 1.000` means at or beyond Illuminant 2 (clamped to $M_2$).
   - Values in between blend the two matrices linearly in $1/T$.

2. **Camera RGB → CIE XYZ (D50) (DNG's Profile Connection Space):**
   - **When `ForwardMatrix1` (and optionally `ForwardMatrix2`) is present (preferred):** the camera profile supplies a direct forward transform that already includes the camera's intended chromatic adaptation to D50. DngExplorer computes $\mathbf{r}_{\text{ref}} = (\text{AB}\cdot\text{CC})^{-1}\,\mathbf{n}_{\text{shot}}$ and $D = \operatorname{diag}(1 / \mathbf{r}_{\text{ref}})$, then forms:
     $$M_{\text{Cam}\to\text{XYZ}_{D50}} = \text{FM}(w)\cdot D \cdot (\text{AB}\cdot\text{CC}(w))^{-1}\cdot \operatorname{diag}(\mathbf{n}_{\text{shot}})$$
     scaled so that white-balanced neutral $[1, 1, 1]^T$ has luminance $Y = 1.0$.
   - **When only `ColorMatrix1/2` is present:** `ColorMatrix` maps $\text{XYZ}\to\text{Camera}$ (note the direction!). DngExplorer inverts $\text{AB}\cdot\text{CC}(w)\cdot\text{CM}(w)$, multiplies by $\operatorname{diag}(\mathbf{n}_{\text{shot}})$, computes the scene white point $\mathbf{w}_{\text{scene}} = M_{\text{scene}}[1,1,1]^T$ (normalized to $Y=1$), and applies **Bradford chromatic adaptation** from $\mathbf{w}_{\text{scene}}$ to CIE D50 (`[0.96422, 1.0, 0.82521]`).

3. **Bradford D50 → D65 chromatic adaptation:**
   DNG's PCS white point is **D50**, whereas sRGB and Display P3 are defined with a **D65** white point (`[0.95047, 1.0, 1.08883]`). DngExplorer adapts from D50 to D65 in Bradford cone-response space:
   $$M_{\text{Bradford}}(\mathbf{s}\to\mathbf{d}) = M_B^{-1}\,\operatorname{diag}\!\left(\frac{M_B\,\mathbf{d}}{M_B\,\mathbf{s}}\right)\,M_B$$
   giving $M_{\text{Cam}\to\text{XYZ}_{D65}} = M_{\text{Bradford}}(\text{D50}\to\text{D65}) \cdot M_{\text{Cam}\to\text{XYZ}_{D50}}$.

4. **Output gamut & neutral-white row normalization:**
   Multiplying by the standard $\text{XYZ}_{D65}\to\text{Linear sRGB}$ or $\text{XYZ}_{D65}\to\text{Display P3}$ matrix yields the output transform. Finally, each row is divided by its row sum so that:
   $$M \cdot \begin{bmatrix}1\\1\\1\end{bmatrix} = \begin{bmatrix}1\\1\\1\end{bmatrix}$$
   This guarantees that a perfectly white-balanced neutral gray maps to equal $R = G = B$ with zero residual cast.

**Reading the 3×3 numbers:** in `Camera → Linear sRGB`, expect strong positive diagonal entries (often `1.2` to `2.2`) and smaller negative off-diagonals (colored pink/red) that cancel spectral overlap between the Bayer color filters. Stronger off-diagonals boost saturation at the cost of amplifying chroma noise in shadows. Notice also that `Camera → Display P3` has slightly gentler off-diagonals than `Linear sRGB` because Display P3's wider primaries sit closer to the sensor's native spectral response.

### `ProfileToneCurve` and how it feeds Tab 5

The `ProfileToneCurve` tag (`0xC6FC`) stores pairs of `(input, output)` knots in `[0, 1]` defining the camera profile's contrast S-curve (lifting midtones/shadows slightly or rolling off highlights). When you select **DNG ProfileToneCurve** in [Tab 5](05-conversion-pipeline.md), DngExplorer resamples these knots into a **4,096-entry Float32 lookup table (LUT)** via piecewise-linear interpolation, applies it to linear exposure-scaled RGB, and then applies the sRGB OETF. If no custom curve is embedded, the plot shows the flat `y = x` identity line.

### DNG Opcode Lists

DNG Specification Chapter 7 defines three ordered lists of geometric and photometric corrections — always stored **big-endian** even in Little-Endian (`II`) files:

| List | Tag | Applied when (per DNG Spec) | Common opcodes |
|---|---|---|---|
| **`OpcodeList1`** | `0xC740` | Directly on raw mosaic data (before linearization) | `FixBadPixelsConstant` (`#4`), `FixBadPixelsList` (`#5`), `TrimBounds` (`#6`) |
| **`OpcodeList2`** | `0xC741` | After linearization & black-level subtraction, before demosaic | `GainMap` (`#9` — lens shading / flat-field), `MapTable` (`#7`), `MapPolynomial` (`#8`), `DeltaPerRow/Column` (`#10–11`), `ScalePerRow/Column` (`#12–13`) |
| **`OpcodeList3`** | `0xC74E` | After demosaicing (on RGB image) | `WarpRectilinear` (`#1`), `WarpRectilinear2` (`#14`), `WarpFisheye` (`#2`), `FixVignetteRadial` (`#3`) |

DngExplorer decodes all 14 standard DNG opcodes (`#1`–`#14`), displaying their version, payload byte size, flags (bit 0 = optional, bit 1 = can be skipped for preview), and structured parameters. For `WarpRectilinear` (`#1`), each color plane (`plane: 0, 1, 2` for R, G, B) carries 4 radial distortion polynomial coefficients `kr` and 2 tangential coefficients `kt`, plus the normalized optical `center` (`[cx, cy]`). When the three planes have slightly different `kr` values, the opcode is correcting **both geometric barrel/pincushion distortion and lateral chromatic aberration** in a single warp.

### Warp Vector Field & Chromatic Δ (R−B) Visualization

Whenever an opcode list contains a geometric warp (`#1 WarpRectilinear` or `#2 WarpFisheye`), DngExplorer expands that card and renders an interactive **Vector Field** diagram alongside the raw decoded JSON parameters (click the canvas to inspect full-size in the lightbox, or click **Download PNG**):

- **White arrows (`source → target`):** At `1× (True)` scale, each arrow's tail sits at the pre-warp sensor coordinate `(x_src, y_src)` and its arrowhead lands directly on the corrected output coordinate `(x_dst, y_dst)`. Outward arrows indicate **barrel distortion correction** (corners pulled outward); inward arrows indicate **pincushion correction**.
- **Solid white rectangle (Target border):** The resulting upright image frame after applying the transform.
- **Dashed cyan curve (Source footprint):** The curved boundary on the raw sensor that maps onto the target border. Any sensor pixels lying *outside* the dashed curve are pushed outside the resulting image (cropped away by the rectilinear straightening).
- **Backdrop selector:** Switch between **Black (Vectors Only)**, **Source Image (Unwarped)** (lazy-loaded unwarped render underneath the arrows so you can see curved lines at the arrow tails), and **Target Image (Warped)** (warped render underneath so you can see straightened features landing on the arrowheads).
- **Plane & Scale selectors:** Inspect individual color planes (`Plane 0 (R)`, `Plane 1 (G)`, `Plane 2 (B)`) at `1× (True)` through `50×` amplification, or switch to **`Chromatic Δ (R−B)`**.

#### Reading `Chromatic Δ (R−B)` (Lateral Chromatic Aberration)

Because `WarpRectilinear` encodes three separate radial polynomials (one per R, G, B plane), a single opcode corrects two very different effects at once:

1. **Shared geometric distortion** (often hundreds of pixels near the corners), which is nearly identical across R, G, and B.
2. **Lateral chromatic aberration (LCA)** — the small magnification mismatch between wavelengths (typically ~0.5–3 px) that causes colored fringes on high-contrast edges.

Because a ~1 px color shift is completely invisible next to a ~500 px barrel warp, **`Chromatic Δ (R−B)`** subtracts the Red and Blue warp maps (`x_src(B) − x_src(R)`), canceling out the shared geometric distortion and isolating **only the relative pixel shift between Red and Blue** (automatically boosted to `50×` scale so sub-pixel shifts are clearly visible):

- **Arrow length** shows how far apart Red and Blue land on the sensor for the same scene point — i.e., how wide red/cyan-blue color fringing would be on high-contrast edges without software CA correction.
- **Arrow direction (inward vs. outward)** shows which color is magnified slightly more in that zone of the frame:
  - **Outward arrows (`B − R > 0`):** Blue is imaged slightly wider than Red.
  - **Inward arrows (`B − R < 0`):** Red is imaged slightly wider than Blue.
  - **Sign reversals across radius** reveal the multi-element / aspherical "S-curve" dispersion balance of the lens.

> [!TIP]
> You can also apply the decoded warp opcode live to the displayed image in [Tab 4](04-raw-sensor-inspector.md) (all non-Bayer views: `Raw Gray`, `R`, `G1`, `G2`, `B`) and in [Tab 5](05-conversion-pipeline.md) via **Apply DNG Lens Warp** (post-demosaic Stages 3–5, 1:1–400% zoom, `LibRaw` comparison, and full-res export). Toggling it ON while comparing against **Embedded Camera JPEG** in Tab 5 brings the pure-Julia render into pixel-level geometric alignment with the camera's in-camera JPEG.

---

## Practical Examples & Diagnostic Tips

### Example 1 — 4 SubIFD previews (~19 MB) & `PROFILE M11` (Leica M EV1)

1. Open the M EV1 DNG on Tab 3. The **Embedded Previews & Thumbnails** badge reads `4`, showing `160×120`, `720×480`, `2112×1408`, and `9504×6320` (tagged **`Full-Size`**). Together they account for ~19 MB of the file.
2. Click the `9504×6320` card to inspect it at full resolution in the lightbox, or download it directly as an untouched camera JPEG.
3. In **White Balance & Photometry**, note `Profile: PROFILE M11`, `BlackLevel (2×2): [1023, 1023, 1023, 1023]`, `WhiteLevel: 16383`, and `Linearization LUT: None (Linear)`.

### Example 2 — `OpcodeList3` `WarpRectilinear` & 4-value `BlackLevel` (Leica Q3)

1. Open the Q3 DNG. The preview gallery shows 3 JPEGs (`720×480`, `1620×1080`, and `9520×6336` marked `Full-Size`).
2. **White Balance & Photometry** shows `CFA / Bit Depth: RGGB · 14-bit` and a 4-value per-channel `BlackLevel (2×2)`.
3. Scroll to **DNG Opcode Lists**: `OpcodeList3` contains **`#1 WarpRectilinear`** with decoded `planes` (`kr`, `kt`), `center`, and the live **Vector Field**:
   - On `Plane 1 (G)` at `1× (True)`, the outward arrows reach **~519 px (9.1% of the half-diagonal)** at the corners — showing the substantial barrel distortion correction of the Summilux 28mm f/1.7 ASPH. Switch the backdrop between **Source Image (Unwarped)** and **Target Image (Warped)** to see exactly which outer sensor pixels fall outside the dashed cyan source footprint and get cropped away.
   - Switch the plane dropdown to **`Chromatic Δ (R−B)`** (`50×`): the relative Red–Blue shift peaks at only **~1.1 px** (at `r ≈ 0.85–0.90` on a `9536×6344` sensor) and exhibits an aspherical S-curve dispersion reversal — slightly inward (`−0.4 px`) in the inner zone (`r ≈ 0.25–0.50`), reversing outward (`+1.1 px`) in the outer ring (`r ≈ 0.75–0.90`), and curling back inward (`−0.2 px`) in the extreme corners (`r ≈ 1.0`). This shows the lens is very well corrected for lateral CA optically, while relying on the opcode mainly for geometric barrel straightening.
   - In [Tab 5](05-conversion-pipeline.md), toggle **Apply DNG Lens Warp** while comparing against **Embedded Camera JPEG** to verify the rectilinear straightening against Leica's in-camera rendering.

### Example 3 — Minimal thumbnail & early saturation ceiling (Leica M240)

1. Open the M240 DNG. Only **1** preview is embedded (`160×120`, no `Full-Size` badge), keeping preview overhead tiny.
2. `BlackLevel (2×2)` is `[0, 0, 0, 0]` and `WhiteLevel` is `15000` (below the 16-bit container maximum of 65,535), with `CFA / Bit Depth: BGGR · 16-bit`.

### What to look for

- **Unexpectedly warm or cool colors?** Check the **CCT / Tint pill** and **Interp Weight**. If `Interp Weight` is pinned at `0.000` or `1.000`, the scene lighting sits outside the `[Illuminant1, Illuminant2]` range (e.g. deep shade > 6504 K or candlelight < 2856 K).
- **Greenish or magenta tint?** Look at the sign and magnitude of `Tint` (`Duv`). Values beyond `±0.005` indicate strong fluorescent/LED spike lighting or an unusual camera WB pick.
- **Does the file rely on `BaselineExposure`?** A non-zero `BaselineExposure` (e.g. `+0.50 EV`) means the raw file is intentionally exposed darker than nominal to protect highlights; toggle **Apply DNG BaselineExposure** in [Tab 5](05-conversion-pipeline.md) to match the camera's intended brightness.
- **Missing `ForwardMatrix1/2`?** Completely normal — DngExplorer automatically falls back to the `ColorMatrix1/2` + Bradford D50 adaptation path.
- **Large `DefaultCrop` margin vs. `ActiveArea`?** The camera reserves border pixels for demosaic padding or optical distortion warp margins (which `WarpRectilinear` pulls in from the edges).

---

[← Docs Index](README.md) · [← Tab 2: IFD & Tag Explorer](02-ifd-and-tag-explorer.md) · [Tab 4: Raw Sensor Inspector →](04-raw-sensor-inspector.md)
