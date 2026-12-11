# DngExplorer.jl

A portable, scientific Julia package, CLI, and offline dark-studio Web UI for exploring, analyzing, visualizing, and converting **Adobe Digital Negative (DNG)** raw image files.

Built with zero frontend build tooling (pure Julia + `HTTP.jl` + vanilla ES Modules / HTML5 `<canvas>` / SVG), `DngExplorer.jl` lets you inspect DNG files all the way down to individual bytes, IFD entries, DNG opcodes, untouched 14/16-bit Bayer photosites, and every step of a multithreaded raw-to-RGB conversion pipeline.

---

## Features

- **Byte-Level TIFF / DNG Structure Parser (`src/parser.jl`, `src/tags.jl`)**
  - Pure-Julia Little-Endian (`II`) and Big-Endian (`MM`) parser supporting left-justified big-endian inline tags.
  - Recursively traverses `IFD` chains, `SubIFDs`, `ExifIFD`, `GPSIFD`, and Leica `MakerNote` sub-IFDs.
  - Extracts `XMP` XML packets and decodes Big-Endian `OpcodeList1/2/3` binary records (`WarpRectilinear`, `FixVignetteRadial`, `GainMap`, etc.).
  - Computes 100% non-overlapping byte-span coverage (`header`, `ifd`, `tag_data`, `xmp`, `makernote`, `preview_data`, `raw_data`, `opcode`, `padding`) with interactive hex/ASCII inspection.
- **Zero-Reencoding Embedded Preview Extractor (`src/previews.jl`)**
  - Extracts embedded JPEG thumbnails and full-size previews directly from preview IFDs without re-encoding (automatically trimming camera sector-aligned trailing padding after JPEG EOI).
- **DNG Specification Ch. 6 Color Calibration Engine (`src/calibration.jl`)**
  - Normalizes per-phase 2×2 `BlackLevel`, `WhiteLevel`, `ActiveArea`, `DefaultCrop`, and `ProfileToneCurve`.
  - Solves white-point CCT/Duv from `AsShotNeutral` and interpolates `ColorMatrix1/2` / `ForwardMatrix1/2` by inverse temperature (`1/T`) with Bradford D50→D65 chromatic adaptation to compute `Camera → Linear sRGB` and `Camera → Display P3` matrices.
- **Raw CFA Sensor Decoding & Analysis (`src/raw_decoder.jl`, `src/analysis.jl`)**
  - ABI-safe `LibRaw_jll` wrapper exposing untouched raw `UInt16` Bayer sensor arrays (with a thread-safe 2-entry LRU cache) alongside LibRaw's reference renderer.
  - Multithreaded per-channel statistics (`R`, `G1`, `G2`, `B`), linear/log raw histograms, 5×5 live pixel DN probing, and zoomable Bayer/sub-channel canvas views.
- **Step-by-Step Pure-Julia Conversion Pipeline & Export (`src/pipeline.jl`)**
  - Multithreaded 5-stage educational pipeline exposing every intermediate step:
    1. **Raw Norm** — linearization table, per-phase black subtraction, normalization, and Stage-1 `DefaultCrop` ROI.
    2. **White Balance** — `AsShotNeutral`, neutral (`none`), or custom R/B gains.
    3. **Demosaic** — `:half` (2×2 superpixel), `:bilinear` (3×3), `:malvar` (Malvar-He-Cutler 5×5), `:hamilton_adams` (directional + 3×3 color-difference median, classic Adobe ACR / DNG SDK style), or `:rcd` (Ratio-Corrected Demosaicing, Capture One / RawTherapee crisp directional style).
    4. **Color Matrix** — calibrated Linear sRGB, Linear Display P3, or raw camera space.
    5. **Final Tone & Orientation** — exposure compensation, `BaselineExposure`, tone curves (`:srgb`, `:linear`, ACES `:filmic`, `:profile` LUT), and EXIF `Orientation` (1–8).
  - Exports full-resolution **8-bit / 16-bit PNG**, **16-bit TIFF**, and **JPEG** from either the pure-Julia pipeline or LibRaw's reference renderer.
- **6-Tab Local Dark-Studio Web UI (`web/`, `src/server.jl`)**
  1. **Overview & Byte Map** — summary cards, proportional color-coded byte layout bar, filterable segment table, and click-to-inspect Hex/ASCII viewer.
  2. **IFD & Tag Explorer** — expandable IFD tree, live tag search/filter, click-through byte offsets to Hex Viewer, and syntax-highlighted XMP XML view.
  3. **Previews & Color Calibration** — embedded JPEG gallery with lightbox & download, 3×3 calibration matrices, WB gain bars + CCT, SVG `ProfileToneCurve` plot, and decoded Opcode cards.
  4. **Raw Sensor Inspector** — pan/zoom Bayer `<canvas>` with overview minimap, mode & stretch switchers, automatic CFA grid overlay at `≥ 8×` zoom, live 5×5 pixel probe, and interactive linear/log channel histogram.
  5. **Conversion Pipeline** — interactive 5-stage stepper, 1:1–400% detail zoom/pan + minimap, algorithm-vs-algorithm split-screen & amplified `Diff |A−B|` view, per-stage Julia timings, output RGB histogram, and full-res Export dialog.
  6. **Noise Analysis** — pre-demosaic Photon Transfer Curve (PTC), Poisson–Gaussian read noise / gain / full-well / dynamic range fit, SNR vs. exposure (EV), spatial noise heatmap, interactive raw patch residual inspector, banding & G1/G2 balance, and isolated hot-pixel scan.

---

## Documentation

Complete user and technical interpretation guides for every Web UI tab, global controls, and end-to-end workflows live in **[docs/README.md](docs/README.md)**:

- [Documentation Index & Workflow Recipes](docs/README.md)
- [Tab 1 — Overview & Byte Map](docs/01-overview-and-bytemap.md)
- [Tab 2 — IFD & Tag Explorer](docs/02-ifd-and-tag-explorer.md)
- [Tab 3 — Previews & Color Calibration](docs/03-previews-and-calibration.md)
- [Tab 4 — Raw Sensor Inspector](docs/04-raw-sensor-inspector.md)
- [Tab 5 — Conversion Pipeline](docs/05-conversion-pipeline.md)
- [Tab 6 — Noise Analysis](docs/06-noise-analysis.md)

---

## Requirements & Installation

- **Julia 1.10+** (tested on Julia 1.13; recommended to launch with `-t auto` for multithreaded raw analysis and demosaicing)
- No Node.js or external build tools required.

Clone the repository and instantiate the Julia environment (this downloads and precompiles `LibRaw_jll`, `HTTP`, `JSON`, `PNGFiles`, `TiffImages`, `JpegTurbo`, etc.):

```bash
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

---

## Quick Start

### 1. Launch the Local Web Explorer

Start the server (it recursively discovers `.DNG` / `.dng` files in `--dir`, defaulting to the current directory):

```bash
julia -t auto --project=. bin/dng-explorer.jl serve --port 8080
```

Then open **http://127.0.0.1:8080** in your browser. You can switch between any discovered DNGs in the top dropdown (including files placed in `./sample-images/`) or open any local DNG file via **Open Path…**.

Options for `serve`:
```bash
julia -t auto --project=. bin/dng-explorer.jl serve [--port 8080] [--host 127.0.0.1] [--dir .] [--allow-remote]
```

> **Security note:** The server exposes unauthenticated local `.DNG` read APIs
> (including arbitrary paths via **Open Path…**, not only `--dir`) and image
> export APIs. By default it refuses to bind any non-loopback host (`localhost`,
> `127.0.0.0/8`, `::1`), rejects non-loopback `Host` headers (DNS-rebinding
> protection), and requires `Content-Type: application/json` on `POST` endpoints
> (CSRF mitigation). Pass `--allow-remote` only on trusted networks. Exported
> images are always sandboxed strictly inside the served `--dir` tree (default
> target: `<dir>/exports/`).

### 2. Inspect a DNG from the Command Line

Print file structure, IFD hierarchy, byte breakdown, embedded previews, color calibration matrices, DNG opcodes, and raw channel statistics directly in your terminal:

```bash
julia -t auto --project=. bin/dng-explorer.jl inspect sample-images/q3/Q1002754.DNG
```

### 3. Convert a DNG from the Command Line

Convert a DNG to PNG (8-bit or 16-bit), 16-bit TIFF, or JPEG using either the pure-Julia pipeline or LibRaw:

```bash
# Pure-Julia Malvar-He-Cutler 5x5 demosaic + embedded DNG lens warp -> PNG
julia -t auto --project=. bin/dng-explorer.jl convert sample-images/q3/Q1002754.DNG \
  -o out.png --demosaic malvar --warp --ev 0.0 --tone srgb --colorspace srgb

# 16-bit TIFF export
julia -t auto --project=. bin/dng-explorer.jl convert sample-images/m240/L1002699.DNG \
  -o out.tiff --bits 16 --demosaic malvar

# LibRaw reference conversion -> JPEG
julia -t auto --project=. bin/dng-explorer.jl convert sample-images/mev1/L1000291.DNG \
  -o out.jpg --engine libraw --quality 92
```

Run `julia --project=. bin/dng-explorer.jl --help` for all CLI flags.

### 4. Use as a Julia Library (REPL / Scripts / Pluto)

```julia
using DngExplorer

path = "sample-images/q3/Q1002754.DNG"

# 1. Byte-level structural parse & metadata
doc      = parse_dng(path)
previews = extract_previews(doc)
calib    = extract_calibration(doc)

println("Camera: ", calib.camera_model, " | CFA: ", calib.cfa_string, " | WB: ", round(calib.estimated_cct), " K")
println("Embedded previews: ", length(previews), " | Spans: ", length(doc.spans))

# 2. Decode untouched raw CFA sensor data & compute channel stats
raw   = decode_raw(path)
stats = analyze_raw(raw, calib)
probe = probe_pixel(raw, calib, 1000, 1000)

# 3. Run the pure-Julia 5-stage pipeline (preview or full-res)
params = PipelineParams(
    stage = :final,
    demosaic = :malvar,       # :half | :bilinear | :malvar | :hamilton_adams | :rcd
    wb_mode = :as_shot,       # :as_shot | :none | :custom
    exposure_ev = 0.0f0,
    color_space = :srgb,      # :srgb | :display_p3 | :camera_raw
    tone_curve = :srgb,       # :srgb | :linear | :filmic | :profile
    apply_warp = true,        # apply embedded WarpRectilinear / WarpFisheye opcodes
    preview_max_dim = 0,      # 0 = full resolution
)
res = run_pipeline(raw, calib, params)
println("Converted $(res.width)x$(res.height) in $(round(res.total_ms, digits=1)) ms")

# 4. Export to 16-bit TIFF, 8/16-bit PNG, or JPEG
export_image(res.image, "output.tiff"; format=:tiff, bit_depth=16)

# Or start the web explorer directly from Julia
serve(; dir=".", host="127.0.0.1", port=8080)
```

---

## Project Layout

```text
.
├── Project.toml              # Package manifest & Julia dependencies (incl. LibRaw_jll)
├── bin/
│   └── dng-explorer.jl       # CLI entrypoint (serve / inspect / convert)
├── src/
│   ├── DngExplorer.jl        # Top-level module & public API exports
│   ├── types.jl              # Shared core structs
│   ├── tags.jl               # TIFF/EXIF/GPS/DNG/Leica MakerNote tag & enum dictionaries
│   ├── parser.jl             # Pure-Julia II/MM binary parser, XMP, OpcodeList & ByteSpan builder
│   ├── previews.jl           # Direct zero-reencoding JPEG preview extractor
│   ├── calibration.jl        # DNG Ch. 6 CCT solver, color matrix interpolation & sRGB/P3 transforms
│   ├── raw_decoder.jl        # ABI-safe LibRaw_jll wrapper + 2-entry LRU cache
│   ├── analysis.jl           # Multithreaded channel stats, raw histograms, pixel probe & Bayer views
│   ├── noise.jl              # Pre-demosaic PTC, read noise/gain/DR fit, spatial heatmap & patch inspector
│   ├── pipeline.jl           # Multithreaded 5-stage pure-Julia pipeline & image exporter
│   └── server.jl             # HTTP.jl REST + binary API and static file server
├── web/
│   ├── index.html            # 5-tab Dark-Studio Web UI shell
│   ├── styles.css            # Dark-studio theme & layout
│   └── js/                   # Zero-build ES modules (app, bytemap, hexview, ifdtree, calibration, rawviewer, histogram, pipeline, utils)
├── test/
│   └── runtests.jl           # End-to-end test suite (parser, previews, calibration, raw, pipeline, HTTP API)
├── sample-images/            # Local sample DNG folders (gitignored *.DNG binaries)
├── API_CONTRACT.md           # Julia public API & HTTP JSON/binary endpoint specification
└── IMPLEMENTATION_PLAN.md    # Architectural overview and design notes
```

---

## Running the Test Suite

Place sample DNG files under `./sample-images/` (or point `DNG_SAMPLE_DIR` to a directory containing `m240/L1002699.DNG`, `mev1/L1000291.DNG`, and `q3/Q1002754.DNG`), then run:

```bash
julia -t auto --project=. -e 'using Pkg; Pkg.test()'
```

See [API_CONTRACT.md](API_CONTRACT.md) for the complete HTTP JSON/binary schema and Julia function signatures.

---

## License

This project is licensed under the [MIT License](LICENSE).
