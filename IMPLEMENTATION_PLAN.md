# DngExplorer.jl — Implementation Plan

## Goal Description

Build **`DngExplorer.jl`**, a portable, scientific Julia package, CLI, and local Web Explorer UI for exploring, analyzing, visualizing, and converting Adobe Digital Negative (DNG) files.

Read-only header inspection of the three sample DNGs in this workspace revealed key real-world structural variations that the architecture is designed around from day one:

| Sample File | Endianness | DNG Ver. | Raw Location & Specs | Embedded Previews | Notable Extras |
| :--- | :---: | :---: | :--- | :--- | :--- |
| `m240/L1002699.DNG` (27 MB) | **Big-Endian (`MM`)** | `1.3.0.0` | `SubIFD[0]`, `5984×4000`, 16-bit, **BGGR**, Black=`0`, White=`15000`, LJ92 | `IFD0` (`160×120` JPEG) | `XMP` (`10 KB`) at EOF, `ExifIFD` + Leica `MakerNote` |
| `mev1/L1000291.DNG` (69 MB) | **Little-Endian (`II`)** | `1.4.0.0` | **`IFD0` directly**, `9536×6336`, 16-bit, **RGGB**, Black=`1023`, White=`16383`, LJ92 | **4 SubIFDs** (`160×120`, `9504×6320`, `2112×1408`, `720×480` — ~19 MB total) | `ProfileName="PROFILE M11"`, `XMP`, `ExifIFD` + `MakerNote` |
| `q3/Q1002754.DNG` (83 MB) | **Little-Endian (`II`)** | `1.4.0.0` | `SubIFD[0]`, `9536×6344`, **14-bit**, **RGGB**, **4-channel BlackLevel**, White=`16383`, LJ92 | `IFD0` (`720×480`), `SubIFD[1]` (`1620×1080`), `SubIFD[2]` (`9520×6336`) | **`OpcodeList3` (`184 B`)**, `XMP`, `ExifIFD` + `MakerNote` |

### Architecture Overview

```mermaid
flowchart TB
    DNG["DNG File (.DNG)"]

    subgraph Core["DngExplorer.jl (Reusable Julia Package)"]
        Parser["parser.jl + tags.jl<br/>Custom TIFF/IFD/SubIFD/EXIF/XMP/<br/>MakerNote/Opcode & Byte-Span Parser"]
        Previews["previews.jl<br/>Direct Embedded JPEG Extraction"]
        Calib["calibration.jl<br/>ColorMatrix, Illuminant, WB,<br/>ToneCurve & Opcode Decoder"]
        RawDec["raw_decoder.jl<br/>ABI-Safe LibRaw_jll Wrapper<br/>(Raw CFA UInt16 + Ref Render)"]
        Analysis["analysis.jl<br/>Bayer Views, Per-Channel Split,<br/>Histograms, Stats & Pixel Probe"]
        Pipeline["pipeline.jl<br/>Educational Pure-Julia Pipeline<br/>(Black/Norm -> WB -> Demosaic -><br/>ColorMatrix -> Tone -> Export)"]
    end

    subgraph Interfaces["User Interfaces"]
        Server["server.jl<br/>HTTP.jl JSON + Binary API"]
        WebUI["web/<br/>Zero-Build Dark-Studio Web UI<br/>(Canvas/SVG Explorer + Pipeline)"]
        CLI["bin/dng-explorer.jl<br/>CLI (serve / inspect / convert)"]
        REPL["Julia REPL / Pluto<br/>Direct Scriptable API"]
    end

    DNG --> Parser
    DNG --> RawDec
    Parser --> Previews
    Parser --> Calib
    RawDec --> Analysis
    Calib --> Pipeline
    RawDec --> Pipeline
    Parser --> Server
    Previews --> Server
    Calib --> Server
    Analysis --> Server
    Pipeline --> Server
    Server --> WebUI
    Core --> CLI
    Core --> REPL
```

---

## Approved Architectural Decisions

> [!IMPORTANT]
> **Zero-Build Local Web UI (`web/`):** Rather than introducing a separate Node/Vite/React build toolchain, the browser explorer will be written in clean, modular vanilla ES Modules + HTML5 `<canvas>` + SVG, served directly by Julia's `HTTP.jl`. This keeps the entire project 100% self-contained in Julia (one command to run, instant startup, no JS build step) while delivering smooth pan/zoom Canvas inspection for 60 MP images.

> [!IMPORTANT]
> **ABI-Safe `LibRaw_jll` Integration (Hybrid Decoding):** We will install `LibRaw_jll` (BinaryBuilder precompiled `libraw_r`) and wrap only stable C API functions (`libraw_init`, `libraw_open_file`, `libraw_unpack`, `libraw_raw2image`, `libraw_get_*`, `libraw_COLOR`, `libraw_dcraw_process`, `libraw_dcraw_make_mem_image`). Reading `imgdata.image` at offset 0 of `libraw_data_t` (unchanged since LibRaw 0.7) avoids brittle C struct layouts while giving us both untouched raw `UInt16` Bayer sensor arrays and LibRaw's reference conversion for side-by-side comparison.

> [!NOTE]
> **Project Location & Dependencies:** The Julia project (`Project.toml`, `src/`, `web/`, `bin/`, `test/`) lives directly in `/Users/mpe/Projects/Playing-with-Antigravity/DNG/` alongside the sample folders (`m240/`, `mev1/`, `q3/`). Most required Julia packages (`HTTP`, `JSON`, `PNGFiles`, `TiffImages`, `JpegTurbo`, `ColorTypes`, `ImageCore`) are already in the local `~/.julia/packages` cache; `LibRaw_jll` (and any version alignments) will be resolved via `Pkg`.

---

## Proposed Changes

### 1. Project Manifest & Package Entrypoint

#### [NEW] `Project.toml`
Defines package `DngExplorer` (Julia `1.10+`) with dependencies:
- Core & Web: `HTTP`, `JSON`
- Raw Decoding & Image Export: `LibRaw_jll`, `PNGFiles`, `TiffImages`, `JpegTurbo`, `ColorTypes`, `ImageCore`, `FixedPointNumbers`
- Stdlibs: `Base64`, `Dates`, `LinearAlgebra`, `Mmap`, `Printf`, `Statistics`, `Test`

#### [NEW] `src/DngExplorer.jl`
Top-level module re-exporting the clean public API so the same functions work in the Web server, CLI, and interactive Julia REPL/Pluto sessions:
- `parse_dng(path)` → `DngDocument`
- `extract_previews(doc)` → `Vector{EmbeddedPreview}`
- `extract_calibration(doc)` → `ColorCalibration`
- `decode_raw(path)` → `RawSensorData`
- `analyze_raw(raw, calib)` → `RawAnalysis`
- `convert_dng(path; ...)` / `run_pipeline(raw, calib; ...)` → `PipelineResult`
- `export_image(img, out_path; ...)`
- `serve(; dir=pwd(), host="127.0.0.1", port=8080)`

---

### 2. Custom Byte-Level TIFF/DNG Parser & Tag Dictionary

#### [NEW] `src/tags.jl`
Complete lookup dictionaries and human-readable value formatters:
- **TIFF 6.0 / TIFF-EP tags** (`NewSubfileType`, `ImageWidth`, `ImageLength`, `BitsPerSample`, `Compression`, `PhotometricInterpretation`, `Orientation`, `StripOffsets/ByteCounts`, `TileWidth/Length/Offsets/ByteCounts`, `SubIFDs`, `CFARepeatPatternDim`, `CFAPattern`, `XMP`, etc.)
- **EXIF 2.3 & GPS tags** (`ExposureTime`, `FNumber`, `ISOSpeedRatings`, `DateTimeOriginal`, `FocalLength`, `LensModel`, `MakerNote`, etc.)
- **DNG 1.0–1.7 tags** (`50706`–`51125+`: `DNGVersion`, `UniqueCameraModel`, `LinearizationTable`, `BlackLevel`, `BlackLevelRepeatDim`, `WhiteLevel`, `DefaultScale`, `DefaultCropOrigin/Size`, `ColorMatrix1/2`, `CameraCalibration1/2`, `ForwardMatrix1/2`, `AsShotNeutral`, `AnalogBalance`, `BaselineExposure`, `CalibrationIlluminant1/2`, `ActiveArea`, `ProfileName`, `ProfileToneCurve`, `OpcodeList1/2/3`, etc.)
- **Leica MakerNote tags** (common Leica M/Q MakerNote sub-IFD entries: lens ID, approximate focus distance, image ID, user profile, camera temperature, etc., with safe fallback for unknown tags)
- **Enum decoders**: Compression (`1=Uncompressed`, `7=JPEG/Lossless JPEG`, `8=Deflate`, `52546=JXL`), Photometric (`2=RGB`, `6=YCbCr`, `32803=CFA`, `34892=LinearRaw`), LightSource/Illuminant (`17=Standard Light A`, `21=D65`, `23=D50`, etc.), CFA colors (`0=R, 1=G, 2=B`), DNG Opcode IDs (`1=WarpRectilinear`, `2=WarpFisheye`, `3=FixVignetteRadial`, `4=FixBadPixelsConstant`, `5=FixBadPixelsList`, `6=TrimBounds`, `7=MapTable`, `8=MapPolynomial`, `9=GainMap`, `10=DeltaPerRow`, `11=DeltaPerColumn`, `12=ScalePerRow`, `13=ScalePerColumn`).

#### [NEW] `src/parser.jl`
Zero-dependency, pure-Julia binary parser supporting both Little-Endian (`II`) and Big-Endian (`MM`) files:

```julia
struct ByteSpan
    offset::Int64        # 0-based byte offset in file
    length::Int64        # byte length
    category::Symbol     # :header, :ifd, :tag_data, :xmp, :makernote, :preview_data, :raw_data, :opcode, :padding
    label::String
    ifd_path::String     # e.g. "IFD0", "IFD0/SubIFD[0]", "IFD0/ExifIFD"
end

struct TagEntry
    id::UInt16
    name::String
    type_id::UInt16
    type_name::String
    count::UInt32
    entry_offset::Int64  # offset of the 12-byte IFD entry
    value_offset::Int64  # inline offset or external data offset
    byte_length::Int64
    raw_value::Any       # typed Julia value(s) or byte summary for huge blobs
    display_value::String
end

struct IfdNode
    path::String         # "IFD0", "IFD0/SubIFD[0]", "IFD0/ExifIFD", "IFD0/ExifIFD/MakerNote"
    role::Symbol         # :raw_cfa, :preview_jpeg, :thumbnail_jpeg, :exif, :gps, :makernote, :other
    offset::Int64
    byte_length::Int64
    tags::Vector{TagEntry}
    children::Vector{IfdNode}
    next_ifd_offset::Int64
end

struct DngDocument
    path::String
    file_size::Int64
    endian::Symbol       # :little or :big
    magic::UInt16
    ifds::Vector{IfdNode}
    raw_ifd_path::Union{String, Nothing}
    spans::Vector{ByteSpan}   # sorted, non-overlapping coverage including :padding gaps
    xmp_xml::Union{String, Nothing}
    opcodes::Dict{String, Vector{Dict{String, Any}}}
end
```

Key capabilities:
- Correctly unpacks big-endian left-justified inline `SHORT`/`BYTE` values (as verified in `m240/L1002699.DNG`).
- Recursively traverses `IFD` chain (`next_ifd`), `SubIFDs` (tag `330`), `ExifIFD` (`34665`), `GPSIFD` (`34853`), and parses Leica `MakerNote` (`37500`) IFD headers when present (handling both relative and TIFF-base offsets safely without crashing on unknown vendor formats).
- Automatically identifies the primary raw IFD (`NewSubfileType == 0 && PhotometricInterpretation in (32803, 34892)`) whether it lives in `IFD0` (`mev1`) or `SubIFD[0]` (`m240`, `q3`).
- Parses DNG `OpcodeList1/2/3` big-endian binary structures (list count + per-opcode ID, DNG version, flags, parameter byte count, and decoded parameters for `WarpRectilinear`, `FixVignetteRadial`, `GainMap`, etc.).
- Builds a complete, sorted `spans::Vector{ByteSpan}` covering every byte `0 .. file_size-1` (labeling unclaimed gaps as `:padding`) and provides `read_hex_slice(path, offset, length)` for interactive hex/ASCII inspection.

---

### 3. Embedded Previews & Color Calibration

#### [NEW] `src/previews.jl`
- Scans all `IfdNode`s with `role in (:preview_jpeg, :thumbnail_jpeg)` (`Photometric == 6` / `Compression == 7`, or RGB strips).
- Extracts raw JPEG byte streams directly using `StripOffsets`/`StripByteCounts` (or `JPEGInterchangeFormat`/`Length`)—no re-encoding!
- Returns metadata (`ifd_path`, `width`, `height`, `offset`, `byte_length`, `is_full_size`) and raw JPEG bytes for instant display or download in the Explorer.

#### [NEW] `src/calibration.jl`
- Extracts and normalizes all DNG photometric & colorimetry tags from the root IFD + Raw IFD:
  - `BlackLevel` (normalized to a 2×2 matrix matching CFA phases), `WhiteLevel`, `LinearizationTable`
  - `ActiveArea` `[top, left, bottom, right]` and `DefaultCropOrigin` / `DefaultCropSize`
  - `ColorMatrix1`, `ColorMatrix2`, `CameraCalibration1`, `CameraCalibration2`, `ForwardMatrix1`, `ForwardMatrix2`
  - `CalibrationIlluminant1/2` (mapped to correlated color temperatures, e.g., StdA = `2856 K`, D50 = `5003 K`, D65 = `6504 K`)
  - `AsShotNeutral`, `AnalogBalance`, `BaselineExposure`, `ProfileName`, `ProfileToneCurve`
  - Parsed `OpcodeList1/2/3` metadata
- Implements the **DNG Specification (Ch. 6) color matrix interpolation**:
  - Solves for correlated white-point chromaticity `(x, y)` / CCT from `AsShotNeutral` + `ColorMatrix1/2`.
  - Interpolates `ColorMatrix` by inverse-temperature (`1/T`) between illuminants 1 and 2.
  - Computes `CameraRGB → XYZ_D50 → XYZ_D65 (Bradford) → Linear sRGB` and `Linear Display P3` 3×3 matrices (exposed in both the Color Calibration UI and the conversion pipeline!).

---

### 4. Raw Sensor Decoding, Caching & Analysis

#### [NEW] `src/raw_decoder.jl`
ABI-safe `LibRaw_jll` wrapper (`libraw_r`):
- `decode_raw(path::AbstractString) -> RawSensorData`:
  - Calls `libraw_init`, `libraw_open_file`, `libraw_unpack`, `libraw_raw2image` (without subtracting black, preserving exact raw sensor DNs).
  - Queries `libraw_get_iheight`, `libraw_get_iwidth`, `libraw_get_raw_height`, `libraw_get_raw_width`, `libraw_get_color_maximum`, `libraw_get_cam_mul`, `libraw_get_pre_mul`, `libraw_COLOR`.
  - Reads `imgdata.image` (`Ptr{NTuple{4, UInt16}}` at offset 0 of `libraw_data_t`) and compacts the active channel at each `(r, c)` into a `Matrix{UInt16}` (`height × width`) plus detected `cfa_pattern::NTuple{4, UInt8}` (`0=R, 1=G, 2=B`).
  - Always cleans up with `libraw_recycle` & `libraw_close` inside a `try ... finally` block.
- `render_libraw_reference(path::AbstractString; output_bps=8, use_camera_wb=true, output_color=1) -> Array{UInt8/UInt16, 3}`:
  - Runs `libraw_dcraw_process` + `libraw_dcraw_make_mem_image` + `libraw_dcraw_clear_mem_image` to produce a reference demosaiced RGB image for side-by-side comparison and `--engine libraw` export.
- Thread-safe small LRU cache (`Dict` holding the most recent 2 decoded files) so switching tabs, hovering pixels, zooming, and tweaking conversion sliders on 60 MP images stays instantaneous (~milliseconds after initial 0.5–1s decode).

#### [NEW] `src/analysis.jl`
Multithreaded raw sensor analysis functions operating directly on `RawSensorData`:
- **Per-channel statistics** for `R`, `G1`, `G2`, `B`: min, max, mean, median, std, percentiles (`p1`, `p50`, `p99`), count & percentage of pixels ≤ black level and ≥ white level (clipped highlights).
- **Raw histograms**: 256-bin or 512-bin histograms over `[0, white_level]` (both linear counts and `log10(1 + count)`), separated by `R`, `G1`, `G2`, `B`.
- **Pixel probe**: `probe_pixel(raw, calib, x, y)` returning `(x, y, cfa_label, raw_dn, black_level, black_subtracted, normalized_float, neighborhood_5x5)`.
- **Raw view rendering** for the interactive Canvas inspector (supports both downsampled overview AND 1:1 / magnified pixel-exact viewport crops):
  - `:bayer_color` — false-color Bayer mosaic where each pixel shows its actual R/G/B filter tint scaled by intensity (with auto-stretch or linear/gamma preview)
  - `:raw_gray` — raw single-channel sensor luminance
  - `:channel_r`, `:channel_g1`, `:channel_g2`, `:channel_b` — isolated half-res sub-channel grids

---

### 5. Educational Step-by-Step Pure-Julia Conversion Pipeline & Export

#### [NEW] `src/pipeline.jl`
Clean, multithreaded (`Threads.@threads`, `@inbounds`) pure-Julia pipeline exposing every intermediate stage:

```julia
Base.@kwdef struct PipelineParams
    stage::Symbol = :final            # :raw_norm, :white_balance, :demosaic, :color_matrix, :final
    demosaic::Symbol = :malvar        # :half (2x2 superpixel), :bilinear, :malvar (Malvar-He-Cutler 5x5)
    wb_mode::Symbol = :as_shot        # :as_shot, :none, :custom
    wb_gains::NTuple{3, Float32} = (1.0f0, 1.0f0, 1.0f0)
    exposure_ev::Float32 = 0.0f0      # added on top of BaselineExposure (optional toggle)
    apply_baseline_exposure::Bool = true
    color_space::Symbol = :srgb       # :srgb, :display_p3, :camera_raw
    tone_curve::Symbol = :srgb        # :srgb, :linear, :filmic, :profile
    apply_crop::Bool = true
    preview_max_dim::Int = 0          # 0 = full resolution; >0 = fast downsampled preview for live sliders
end
```

Pipeline stages:
1. **Linearize + Black/White Normalization (`:raw_norm`)**: Applies `LinearizationTable` if present, subtracts per-CFA-phase `BlackLevel`, divides by `(WhiteLevel - BlackLevel)`, clamps to `[0, 1]`.
2. **White Balance (`:white_balance`)**: Applies `AsShotNeutral`-derived gains `(1/n_R, 1/n_G, 1/n_B)` normalized to green, or user-adjusted R/B multipliers (with highlight-safe scaling).
3. **Demosaicing (`:demosaic`)**:
   - `:half` — 2×2 Bayer block averaging (ultra-fast, ideal for live slider scrubbing on 60 MP!)
   - `:bilinear` — classic 3×3 neighborhood interpolation (educational baseline showing zippering/color moiré)
   - `:malvar` — **Malvar-He-Cutler (2004)** 5×5 gradient-corrected linear interpolation (sharp, fast, great visual comparison vs. bilinear!)
4. **Color Matrix Transform (`:color_matrix`)**: Applies calibrated `CameraRGB → Linear sRGB` or `Display P3` 3×3 matrix from `calibration.jl` (or identity for `:camera_raw` inspection).
5. **Exposure & Tone Mapping (`:final`)**: Applies `2^(exposure_ev + baseline_exposure)`, optional ACES/Reinhard filmic shoulder (`:filmic`), DNG `ProfileToneCurve` LUT (`:profile`), or standard sRGB OETF (`:srgb`) / linear (`:linear`).
6. **Export**:
   - **16-bit TIFF** via `TiffImages.save` (`RGB{N0f16}`)
   - **8-bit or 16-bit PNG** via `PNGFiles.save` (`RGB{N0f8}` / `RGB{N0f16}`)
   - **JPEG** via `JpegTurbo.jpeg_encode` (configurable quality `1..100`)
   - Supports exporting from either our pure-Julia pipeline OR LibRaw's reference renderer!

---

### 6. Local HTTP Server, Zero-Build Web UI & CLI

#### [NEW] `src/server.jl`
Local `HTTP.jl` server binding to `127.0.0.1:8080` (configurable) serving static files from `web/` and clean REST endpoints:
- `GET /api/files` — recursively lists `.DNG`/`.dng` files in the workspace directory (with size and relative path) + supports opening an arbitrary local path via `POST /api/open`
- `GET /api/dng/structure?file=...` — full parsed IFD tree, byte spans (`ByteSpan[]`), XMP XML, opcodes, summary metadata
- `GET /api/dng/hex?file=...&offset=...&length=...` — raw bytes + formatted hex/ASCII for the byte-map hex inspector
- `GET /api/dng/previews?file=...` & `GET /api/dng/preview-image?file=...&ifd=...` — embedded preview metadata & direct `image/jpeg` binary response
- `GET /api/dng/calibration?file=...` — color matrices, illuminants, computed Camera→sRGB/P3 matrices, white balance, tone curve samples, decoded opcodes
- `GET /api/dng/raw/stats?file=...` — per-channel stats + linear/log histograms + dimensions + CFA pattern
- `GET /api/dng/raw/view?file=...&mode=bayer_color|raw_gray|channel_r|...&x=...&y=...&w=...&h=...&out_w=...&stretch=...` — fast PNG/raw-RGBA viewport render for smooth zoom/pan down to 1:1 Bayer pixels
- `GET /api/dng/raw/probe?file=...&x=...&y=...` — exact pixel DN, CFA channel, black-subtracted value, and 5×5 neighborhood matrix
- `POST /api/dng/pipeline/render` — runs pure-Julia pipeline (at interactive preview resolution or 1:1 crop) or LibRaw reference render; returns rendered PNG + stage timing breakdown (ms per stage) + output RGB histogram
- `POST /api/dng/export` — runs full-resolution conversion (Julia or LibRaw) and writes TIFF/PNG/JPEG to disk (or returns download stream)

#### [NEW] `web/index.html`, `web/styles.css`, `web/js/*.js`
Dark-studio photographic UI (`#141518` neutral background, crisp monospace data readouts, responsive layout) with 5 top-level tabs:
1. **Overview & Byte Map (`web/js/bytemap.js`, `web/js/hexview.js`)**: File summary cards (camera, sensor size, bit depth, endianness, DNG version, raw vs. preview byte breakdown), interactive proportional **Byte-Layout Bar & Segment Table** (color-coded by Header / IFD / XMP / Previews / Raw CFA / Opcodes / Padding), and click-to-inspect **Hex + ASCII Viewer**.
2. **IFD & Tag Explorer (`web/js/ifdtree.js`)**: Expandable IFD tree (`IFD0`, `SubIFDs`, `ExifIFD`, `MakerNote`), real-time search/filter by tag name/ID/value, offset click-through to Hex Viewer, and syntax-formatted XMP XML tab.
3. **Previews & Color Calibration (`web/js/calibration.js`)**: All embedded JPEG thumbnails & full-size previews with zoom & download; 3×3 matrix tables (`ColorMatrix1/2`, `Camera→sRGB`, `Camera→P3`), `AsShotNeutral` & WB gain bars, `ProfileToneCurve` SVG plot, and decoded `OpcodeList` cards (highlighting Q3's `OpcodeList3`).
4. **Raw Sensor Inspector (`web/js/rawviewer.js`, `web/js/histogram.js`)**: Pan & zoom Canvas over the true Bayer sensor array, mode switcher (`Bayer Mosaic`, `Raw Gray`, `R`, `G1`, `G2`, `B`), automatic CFA grid overlay when zoomed in (`≥ 8×`), live cursor **Pixel Probe** with 5×5 DN matrix popup, and interactive **Linear / Log Raw Histogram** with Black/White level vertical markers.
5. **Conversion Pipeline (`web/js/pipeline.js`)**: Interactive stage selector (`Raw Norm → WB → Demosaic → Color Matrix → Final`), algorithm & tone-curve controls, WB & EV sliders, live per-stage timing readout (showing Julia's speed!), **Split-Screen Before/After Slider** comparing our pure-Julia pipeline vs. LibRaw Reference (or vs. the camera's embedded full-res JPEG!), output RGB histogram, and **Export** dialog (16-bit TIFF / 8- or 16-bit PNG / JPEG).

#### [NEW] `bin/dng-explorer.jl`
Ergonomic CLI runner:
- `julia --project=. bin/dng-explorer.jl serve [--port 8080] [--dir .]`
- `julia --project=. bin/dng-explorer.jl inspect m240/L1002699.DNG` (prints IFD summary, byte breakdown, calibration & raw stats to terminal)
- `julia --project=. bin/dng-explorer.jl convert q3/Q1002754.DNG -o out.png [--demosaic malvar] [--engine julia|libraw] [--ev 0.0]`

---

### 7. Automated Test Suite

#### [NEW] `test/runtests.jl`
End-to-end tests verified directly against all three real Leica DNG files in the workspace:
- **Parser & Endianness**: Verifies `m240` (`:big`, `SubIFD[0]` raw `5984×4000`, `BGGR`, `XMP`), `mev1` (`:little`, `IFD0` raw `9536×6336`, `RGGB`, 4 SubIFD previews), `q3` (`:little`, `SubIFD[0]` raw `9536×6344`, 14-bit `RGGB`, 4-value `BlackLevel`, `OpcodeList3` decoded).
- **Byte-Span Coverage**: Asserts `spans` are sorted, non-overlapping, and cover `100%` of `file_size` (`0 .. file_size-1`) with zero missing bytes on all 3 files.
- **Previews**: Verifies all extracted embedded previews start with JPEG SOI (`0xFF 0xD8`) and end cleanly (`0xFF 0xD9`).
- **Calibration**: Verifies valid finite `ColorMatrix` interpolation, `Camera→sRGB` matrix row sums ≈ `1.0` for neutral white, and valid `AsShotNeutral` gains.
- **Raw Decoder & Analysis**: Decodes all 3 DNGs via `LibRaw_jll`, verifies dimensions, raw DN ranges consistent with `BlackLevel`/`WhiteLevel`, histogram sum equals total pixel count, and pixel probe correctness.
- **Conversion Pipeline & Export**: Runs all stages (`:half`, `:bilinear`, `:malvar`) and LibRaw reference render, exports temporary PNG, 16-bit TIFF, and JPEG files and confirms non-empty valid files on disk.
- **HTTP API**: Starts `DngExplorer` server on an ephemeral port and verifies `/api/files`, `/api/dng/structure`, `/api/dng/previews`, `/api/dng/calibration`, `/api/dng/raw/stats`, `/api/dng/raw/probe`, and `/api/dng/pipeline/render` return `200 OK` with valid JSON/PNG payloads.

---

## Verification Plan

### Automated Tests
1. Resolve & instantiate Julia environment:
   ```bash
   julia --project=. -e 'using Pkg; Pkg.instantiate()'
   ```
2. Run full test suite across all 3 Leica DNG files:
   ```bash
   julia --project=. -e 'using Pkg; Pkg.test()'
   ```
3. Verify CLI `inspect` and `convert` subcommands:
   ```bash
   julia --project=. bin/dng-explorer.jl inspect m240/L1002699.DNG
   julia --project=. bin/dng-explorer.jl inspect mev1/L1000291.DNG
   julia --project=. bin/dng-explorer.jl inspect q3/Q1002754.DNG
   ```

### Manual Verification
1. Start the local explorer server:
   ```bash
   julia --project=. bin/dng-explorer.jl serve --port 8080
   ```
2. Open `http://127.0.0.1:8080` in a browser and inspect all three sample files:
   - **Overview & Byte Map**: Confirm `mev1` visibly shows its ~19 MB of embedded previews vs. ~50 MB raw stream, and clicking any segment loads its exact hex dump.
   - **IFD & Tag Tree**: Confirm searching tags (e.g. `BlackLevel`, `OpcodeList3`, `ProfileName`, `CFAPattern`) filters cleanly and XMP XML renders legibly.
   - **Previews & Calibration**: Confirm thumbnails & full-size JPEGs load, matrices display accurately, and Q3's `OpcodeList3` parameters are decoded.
   - **Raw Sensor Inspector**: Zoom into `≥ 8×` on a high-contrast edge to inspect the actual `RGGB` (`mev1`/`q3`) vs. `BGGR` (`m240`) Bayer mosaic, hover to verify live pixel DN readouts, and toggle linear/log raw histograms.
   - **Conversion Pipeline**: Step through each stage (`Raw Norm → WB → Demosaic → Color Matrix → Final`), drag the split-screen slider to compare pure-Julia `Malvar-He-Cutler` against `LibRaw Reference` and the embedded JPEG, and test exporting a 16-bit TIFF and PNG.

---

## Swarm Execution & Handoff Notes

> [!TIP]
> **Sample DNG Location for Isolated Git Worktrees:** `*.DNG` files are gitignored so they are never committed or duplicated across worktrees. Workers running in isolated worktrees should resolve sample DNGs via `ENV["DNG_SAMPLE_DIR"]` or fall back to `/Users/mpe/Projects/Playing-with-Antigravity/DNG` (`m240/L1002699.DNG`, `mev1/L1000291.DNG`, `q3/Q1002754.DNG`).

Suggested parallel split when running with `/swarm`:
1. **Coordinator (first):** Scaffold `Project.toml` (instantiate deps including `LibRaw_jll`), shared types in `src/types.jl` (or top of module), and lock the HTTP JSON schema so all workers target one contract.
2. **Worker 1 (`parser`):** `src/tags.jl`, `src/parser.jl`, `src/previews.jl`, `src/calibration.jl`.
3. **Worker 2 (`pipeline`):** `src/raw_decoder.jl`, `src/analysis.jl`, `src/pipeline.jl`.
4. **Worker 3 (`web-ui`):** `web/index.html`, `web/styles.css`, `web/js/*.js` + `src/server.jl` & `bin/dng-explorer.jl` (or split `server.jl` with coordinator integration).
5. **Worker 4 (`verifier`):** `test/runtests.jl`, run `Pkg.test()` + CLI checks against all 3 sample DNGs, launch the local server, and visually inspect all 5 Web UI tabs in a browser.
