# DngExplorer.jl — User & Technical Documentation

Welcome to the documentation for **DngExplorer.jl**, a scientific Julia package, CLI, and offline dark-studio Web UI for inspecting, analyzing, and converting Adobe Digital Negative (`.DNG`) raw files.

Start the local web UI with:

```bash
julia -t auto --project=. bin/dng-explorer.jl serve --port 8080
```

Then open **http://127.0.0.1:8080** in your browser.

![DngExplorer.jl Overview & Byte Map on Leica M EV1](images/01-overview-bytemap.png)
*Tab 1 (Overview & Byte Map) inspecting a 69.5 MB Leica M EV1 DNG — showing the 100%-coverage proportional byte map and click-to-inspect Hex + ASCII viewer.*

---

## Explorer Tabs

DngExplorer.jl organizes raw-file analysis into six tabs, progressing from raw file bytes up through metadata, color calibration, untouched CFA photosites, full RGB conversion, and statistical sensor noise characterization:

| Tab | Guide | Focus | Key Capabilities |
|---|---|---|---|
| **1. Overview & Byte Map** | [01-overview-and-bytemap.md](01-overview-and-bytemap.md) | File layout & raw bytes | Summary cards, 100% non-overlapping proportional byte layout bar, filterable segment table, and interactive Hex/ASCII inspector. |
| **2. IFD & Tag Explorer** | [02-ifd-and-tag-explorer.md](02-ifd-and-tag-explorer.md) | TIFF / EXIF / DNG metadata | Expandable IFD tree (`IFD0`, `SubIFDs`, `ExifIFD`, `GPSIFD`, `MakerNote`), live tag search/filter, click-through byte offsets to the Hex Inspector, and syntax-highlighted XMP XML. |
| **3. Previews & Calibration** | [03-previews-and-calibration.md](03-previews-and-calibration.md) | Embedded JPEGs & color science | Zero-reencoding embedded JPEG gallery with lightbox & download, 3×3 color matrices (`ColorMatrix1/2`, `ForwardMatrix1/2`, `Camera → sRGB / Display P3`), WB gains & CCT/Duv, SVG `ProfileToneCurve` plot, and decoded DNG `OpcodeList1/2/3` cards. |
| **4. Raw Sensor Inspector** | [04-raw-sensor-inspector.md](04-raw-sensor-inspector.md) | Pre-demosaic Bayer CFA data | Pan/zoom Bayer & single-channel (`R`, `G1`, `G2`, `B`) canvas with Navigator Minimap, stretch modes, automatic CFA grid overlay (`≥ 8×` zoom), live 5×5 DN pixel probe, raw channel histogram, and per-channel statistics. |
| **5. Conversion Pipeline** | [05-conversion-pipeline.md](05-conversion-pipeline.md) | Step-by-step raw → RGB & export | 5-stage educational stepper, 5 pure-Julia demosaicers (`Half`, `Bilinear`, `Malvar`, `Hamilton–Adams`, `RCD`), 1:1–400% native ROI zoom/pan + minimap, Split & amplified `Diff \|A−B\|` compare (`MAE`/`RMSE`/`Max Δ`), per-stage timings, output RGB histogram, and full-res TIFF/PNG/JPEG export. |
| **6. Noise Analysis** | [06-noise-analysis.md](06-noise-analysis.md) | Pre-demosaic sensor noise & DR | Log–log Photon Transfer Curve (PTC), Poisson–Gaussian read noise / gain / full-well / engineering DR fit, SNR vs. EV curve, spatial noise heatmap, interactive ±3σ Haar residual patch inspector, `G1`/`G2` balance, row/col banding, and isolated hot-pixel scan. |

For programmatic Julia API signatures and HTTP JSON/binary endpoints, see [API_CONTRACT.md](../API_CONTRACT.md).

---

## Persistent Top Bar & Global Controls

The dark-studio header stays pinned above all six tabs so you can switch DNGs and read key file metadata at any time:

### File Selector (`DNG` Dropdown)
- Automatically discovers `.DNG` / `.dng` files by recursively scanning the server's workspace directory (`--dir`, defaulting to `.`). Hidden directories (starting with `.`) and `node_modules` are skipped.
- Entries are sorted alphabetically by relative path and show each file's size (e.g., `sample-images/q3/Q1002754.DNG  (71.4 MB)`).
- Switching files updates the top-bar metadata pills and reloads the active tab. Previously fetched structure, preview, calibration, and raw-stat payloads are cached per file in the browser session for instant tab switching.

### `Open Path…` Modal
- Click **Open Path…** (or **Open Local DNG Path…** on the empty state when no workspace DNGs are found) to open any `.DNG` / `.dng` file on the local machine—even outside the `--dir` workspace.
- Accepts an absolute path (e.g. `/Users/you/Photos/L1002699.DNG`), a `~`-expanded path, or a path relative to the workspace root.
- Successfully opened files are registered for the server session and added to the `DNG` dropdown so you can jump back to them later. Press `Esc` or click outside the dialog to dismiss any modal.

### `↻` Rescan Workspace Button
- Located to the right of **Open Path…** (`Rescan workspace directory`).
- Clears the browser's per-file cache and re-runs `/api/files` to pick up newly added, modified, or removed DNG files in the workspace without restarting the server.

### Live Metadata Pills
On the right side of the top bar, four status pills summarize the currently loaded DNG as soon as its TIFF/DNG structure is parsed (showing `No file loaded` when empty):

| Pill | Example | Meaning |
|---|---|---|
| **Camera Model** (accent) | `LEICA Q3` | Parsed from TIFF `Model` / `UniqueCameraModel`. |
| **Sensor & CFA** (mono) | `9528×6328 · RGGB · 14-bit` | Primary raw image dimensions (`width×height`), 2×2 Bayer CFA pattern, and `BitsPerSample`. |
| **Byte Order** (cyan mono) | `II (Little-Endian)` or `MM (Big-Endian)` | TIFF header magic (`0x4949` Little-Endian vs. `0x4D4D` Big-Endian). |
| **File Size** (mono) | `71.4 MB` | Total on-disk DNG size. |

### Cross-Tab Shortcuts
- Clicking any segment in Tab 1's Byte Map or any byte offset in Tab 2's IFD & Tag Explorer jumps straight to that exact offset in Tab 1's **Hex Inspector**.
- Pressing `Esc` closes open modals (`Open Local DNG File`, `Export Full-Resolution Image`, and Tab 3's **Preview Lightbox**).

---

## End-to-End Workflow Recipes

### 1. Inspecting DNG Structure & Embedded Preview Bloat
1. Select a DNG in the top bar and open **Tab 1 (Overview & Byte Map)**.
2. Check the **Proportional Byte Layout** bar to see what percentage of the file is `raw_data` versus `preview_data`, `padding`, `xmp`, or `makernote`.
3. Click any `preview_data` or `padding` segment in the bar or segment table to inspect its raw bytes in the **Hex Inspector** (look for JPEG SOI `FF D8` / EOI `FF D9` markers or zero-filled sector padding).
4. Switch to **Tab 2 (IFD & Tag Explorer)** and filter by `Subfile` or `Strip` to see how thumbnails and full-size previews are attached across `IFD0` and `SubIFDs`.
5. Open **Tab 3 (Previews & Calibration)** to view every extracted JPEG preview, compare their dimensions and byte sizes, inspect them in the lightbox, or download them losslessly without re-encoding.

### 2. Comparing Demosaicers on Fine Edges & Foliage
1. Open **Tab 5 (Conversion Pipeline)** at stage **5 Final** and make sure **Apply DefaultCrop** is checked.
2. Click directly on a high-contrast diagonal edge, fine foliage, or repeating texture in the **Fit** preview to jump to **200%** native sensor ROI (or step to **400%** with the Zoom toolbar or scroll wheel).
3. Select a primary algorithm in **Demosaic Algorithm** (e.g., `RCD Ratio-Corrected (Capture One Style)`) and choose a second pure-Julia algorithm under **Compare Against** (e.g., `Pure-Julia: Malvar-He-Cutler (5×5)` or `Pure-Julia: Hamilton–Adams (ACR Style)`).
4. In **Split** mode, drag the `⇄` handle across the edge to inspect sharpness, zippering, and color fringing side by side.
5. Toggle to **Diff |A−B|** (`×5` or `×10`) and check the `MAE`, `RMSE`, and `Max Δ` readout: neutral gray/white outlines indicate luminance sharpness differences, while magenta/cyan/green fringes reveal false-color interpolation artifacts.
6. Use the bottom-right **Navigator Minimap** to jump quickly to corners, specular highlights, and shadow detail.

### 3. Evaluating Sensor Read Noise, Dynamic Range & Highlight Clipping
1. Open **Tab 4 (Raw Sensor Inspector)** to inspect untouched pre-demosaic digital numbers (DNs).
2. Switch the **Raw Sensor Channel Histogram** to **Log** scale and check the **Per-Channel Statistics** table (`≤Black%` and `Clipped%`) to verify whether bright highlights are genuinely clipped in the raw sensor data or only clipped by a camera JPEG tone curve.
3. Zoom to `8×` or `16×` with the **CFA Grid** enabled and hover over shadows and highlights to inspect raw DNs, `BlackLevel`, and normalized values in the **Live Pixel Probe**.
4. Switch to **Tab 6 (Noise Analysis)** to read the pre-demosaic **Read Noise (DN & e⁻)**, **Engineering Dynamic Range (EV)**, **System Gain**, **Full-Well Capacity**, and **G1/G2 Green Balance** KPI cards.
5. Inspect the **Log–Log Photon Transfer Curve (PTC)** (flat read-noise floor on the left, slope-0.5 shot-noise regime on the right) and **SNR vs. Exposure (EV Below Clip)** (`0 dB` / `20 dB` / `30 dB` thresholds).
6. Click quiet shadow or midtone regions in the **Spatial Noise Heatmap** to inspect the ±3σ high-pass Haar grain residual in the **Raw Patch Inspector**, and check the **Isolated Hot/Outlier Pixels** table for sensor defects.

### 4. Exporting Calibrated 16-Bit Archival TIFFs
1. Open **Tab 3 (Previews & Calibration)** to verify the DNG's `AsShotNeutral` CCT, interpolated `Camera → Linear sRGB` / `Display P3` matrix, `BaselineExposure`, and whether an embedded `ProfileToneCurve` is present.
2. Switch to **Tab 5 (Conversion Pipeline)** and select your preferred **Demosaic Algorithm** (`RCD` for crispest detail or `Hamilton–Adams` for strongest false-color suppression), **White Balance**, **Exposure Compensation**, **Output Color Space** (`sRGB` or `Display P3`), and **Tone Curve / OETF** (`sRGB`, `Filmic Shoulder`, `DNG ProfileToneCurve`, or `Linear` for scene-referred grading).
3. Check the **Output RGB Histogram** in **Log** scale to confirm no unwanted highlight clipping at bin `255`.
4. Click **Export Full-Resolution Image…**, select **Pure-Julia Pipeline**, **TIFF (16-bit Archival)**, and **16-bit per channel**, optionally enter a custom output path (or leave blank to save under `exports/`), and click **Run Full-Res Export**.
5. For batch exports from the terminal, use the CLI with the same parameters:
   ```bash
   julia -t auto --project=. bin/dng-explorer.jl convert photo.DNG \
     -o photo_16bit.tiff --bits 16 --demosaic rcd --tone srgb --colorspace srgb
   ```
