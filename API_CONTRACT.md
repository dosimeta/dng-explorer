# DngExplorer.jl — Locked Julia & HTTP JSON Contract

All workers (`parser`, `pipeline`, `web-ui`, `verifier`) must adhere to this exact contract.

---

## 1. Julia Module Public API (`DngExplorer`)

### Parser, Tags, Previews & Calibration (`parser` worker)
- `parse_dng(path::AbstractString) -> DngDocument`
- `read_hex_slice(path::AbstractString, offset::Integer, length::Integer) -> NamedTuple{(:offset, :length, :file_size, :bytes, :hex_lines)}`
  - `offset` is 0-based; clamped safely to `[0, file_size]`; `length` clamped to `<= 65536`.
  - `hex_lines::Vector{Dict{String, Any}}`: each `{ "offset" => Int64, "hex" => String, "ascii" => String }` (16 bytes per line).
- `find_ifd(doc::DngDocument, ifd_path::AbstractString) -> Union{IfdNode, Nothing}`
- `get_tag(node::IfdNode, id::Integer) -> Union{TagEntry, Nothing}`
- `extract_previews(doc::DngDocument) -> Vector{EmbeddedPreview}`
- `extract_calibration(doc::DngDocument) -> ColorCalibration`
- `has_c2pa(doc::DngDocument) -> Bool`
- `extract_c2pa(doc::DngDocument; verify::Bool=true) -> Dict{String, Any}`
- `extract_c2pa_thumbnail(doc::DngDocument) -> Union{Tuple{Vector{UInt8}, String}, Nothing}`
- `interpolate_color_matrix(calib::ColorCalibration; cct::Union{Real, Nothing}=nothing) -> Matrix{Float64}` (optional helper)

### Raw Decoder, Analysis & Pipeline (`pipeline` worker)
- `decode_raw(path::AbstractString; use_cache::Bool=true) -> RawSensorData`
- `clear_raw_cache!() -> Nothing`
- `render_libraw_reference(path::AbstractString; output_bps::Int=8, use_camera_wb::Bool=true, output_color::Int=1) -> Array{<:Unsigned, 3}`
  - Returns `(height, width, 3)` `UInt8` (if `output_bps==8`) or `UInt16` (if `output_bps==16`), channels `1=R, 2=G, 3=B`.
- `analyze_raw(raw::RawSensorData, calib::ColorCalibration; bins::Int=256) -> RawAnalysis`
- `probe_pixel(raw::RawSensorData, calib::ColorCalibration, x::Integer, y::Integer) -> PixelProbe`
  - `x`, `y` are 0-based coordinates (`0 <= x < raw.width`, `0 <= y < raw.height`).
- `render_raw_view(raw::RawSensorData, calib::ColorCalibration; mode::Symbol=:bayer_color, x::Int=0, y::Int=0, w::Int=0, h::Int=0, out_w::Int=1024, stretch::Symbol=:auto) -> Array{UInt8, 3}`
  - `mode` in `(:bayer_color, :raw_gray, :channel_r, :channel_g1, :channel_g2, :channel_b)`
  - `stretch` in `(:auto, :linear, :gamma)`
  - If `w <= 0` or `h <= 0`, renders full sensor `(0, 0, raw.width, raw.height)`.
  - Returns `(out_h, out_w_actual, 3)` `UInt8` RGB array.
- `run_pipeline(raw::RawSensorData, calib::ColorCalibration, params::PipelineParams=PipelineParams()) -> PipelineResult`
- `convert_dng(path::AbstractString; params::PipelineParams=PipelineParams(), engine::Symbol=:julia, output_bps::Int=8) -> PipelineResult`
  - `engine` in `(:julia, :libraw)`. When `:libraw`, wraps `render_libraw_reference` into `PipelineResult` with `image::Array{Float32, 3}` in `[0, 1]`, timings, and 256-bin RGB histograms.
- `export_image(img::Array{Float32, 3}, out_path::AbstractString; format::Symbol=:auto, bit_depth::Int=8, jpeg_quality::Int=92) -> String`
  - `format` in `(:auto, :png, :tiff, :jpeg)` (inferred from extension if `:auto`).
  - Supports 8-bit & 16-bit PNG (`PNGFiles.save`), 16-bit TIFF (`TiffImages.save`), and JPEG (`JpegTurbo.jpeg_encode`).
  - Returns `abspath(out_path)`.
- `encode_png_bytes(img::Array{UInt8, 3}) -> Vector{UInt8}` and `encode_png_bytes(img::Array{Float32, 3}) -> Vector{UInt8}`
  - Helper to encode an `(H, W, 3)` RGB image to in-memory PNG bytes for HTTP responses.

### Server & CLI (`web-ui` worker)
- `serve(; dir::AbstractString=pwd(), host::AbstractString="127.0.0.1", port::Int=8080, async::Bool=false, allow_remote::Bool=false)`
  - When `async=true`, returns the `HTTP.Server` object (which can be closed with `close(srv)`) so tests can start and cleanly stop the server on an ephemeral port (`port=0` or specified port).
  - **Loopback gate & DNS-rebinding guard:** unless `allow_remote=true`, binding any host that is not `localhost` / `127.0.0.0/8` / `::1` throws an `ArgumentError`, and requests with a non-loopback `Host` header are rejected with `403` (the API exposes local `.DNG` read & conversion, so public binds require explicit opt-in via CLI flag `--allow-remote`).

---

## 2. HTTP JSON & Binary API Contract

All JSON responses include `Content-Type: application/json; charset=utf-8`.
All error responses return HTTP `400`, `403`, `404`, `405`, `415`, or `500` with JSON body:
```json
{ "error": "Human-readable error message" }
```
- `403` is returned for forbidden static asset paths or non-loopback `Host` headers when running in loopback-only mode (DNS-rebinding mitigation).
- `415` is returned by `POST` endpoints when the request `Content-Type` media type is not `application/json` (cross-site form/`text/plain` CSRF mitigation).

Static assets:
- `GET /` -> `web/index.html` (`text/html; charset=utf-8`)
- `GET /styles.css`, `GET /js/<file>.js` -> served safely from `web/` (no path traversal).

### `GET /api/files`
Lists `.DNG`/`.dng` files recursively under the server's `dir` plus any opened external files.
Response `200 OK`:
```json
{
  "root_dir": "/abs/path",
  "files": [
    {
      "id": "m240/L1002699.DNG",
      "name": "L1002699.DNG",
      "rel_path": "m240/L1002699.DNG",
      "path": "/abs/path/m240/L1002699.DNG",
      "size": 28491585
    }
  ]
}
```
Note: `file` query/body parameter on all endpoints accepts either `rel_path` (relative to `root_dir`) OR an absolute path to an existing `.DNG`/`.dng` file.

### `POST /api/open`
Request JSON: `{ "path": "/abs/path/to/file.DNG" }`
Response `200 OK`:
```json
{
  "id": "/abs/path/to/file.DNG",
  "name": "file.DNG",
  "rel_path": "file.DNG",
  "path": "/abs/path/to/file.DNG",
  "size": 12345678
}
```

### `GET /api/dng/structure?file=...`
Response `200 OK`:
```json
{
  "path": "/abs/path/m240/L1002699.DNG",
  "name": "L1002699.DNG",
  "file_size": 28491585,
  "endian": "big",
  "magic": 42,
  "raw_ifd_path": "IFD0/SubIFD[0]",
  "summary": {
    "camera_model": "LEICA M (Typ 240)",
    "dng_version": "1.3.0.0",
    "raw_width": 5984,
    "raw_height": 4000,
    "bits_per_sample": 16,
    "is_monochrome": false,
    "photometric": 32803,
    "samples_per_pixel": 1,
    "cfa_pattern": "BGGR",
    "compression": "JPEG / Lossless JPEG (7)",
    "black_level": [0.0, 0.0, 0.0, 0.0],
    "white_level": 15000.0,
    "preview_count": 1,
    "opcode_count": 0,
    "has_xmp": true,
    "has_makernote": true,
    "has_c2pa": false,
    "byte_breakdown": {
      "header": 8,
      "ifd": 1200,
      "tag_data": 4500,
      "xmp": 10240,
      "makernote": 4096,
      "preview_data": 12345,
      "raw_data": 28400000,
      "opcode": 0,
      "c2pa": 0,
      "padding": 100
    }
  },
  "spans": [
    {
      "offset": 0,
      "length": 8,
      "category": "header",
      "label": "TIFF Header (MM)",
      "ifd_path": ""
    }
  ],
  "ifds": [
    {
      "path": "IFD0",
      "role": "preview_jpeg",
      "offset": 8,
      "byte_length": 450,
      "next_ifd_offset": 0,
      "tags": [
        {
          "id": 256,
          "id_hex": "0x0100",
          "name": "ImageWidth",
          "type_id": 4,
          "type_name": "LONG",
          "count": 1,
          "entry_offset": 10,
          "value_offset": 18,
          "byte_length": 4,
          "display_value": "160"
        }
      ],
      "children": []
    }
  ],
  "xmp_xml": "<?xpacket ...?>",
  "opcodes": {
    "OpcodeList1": [],
    "OpcodeList2": [],
    "OpcodeList3": []
  }
}
```

### `GET /api/dng/hex?file=...&offset=0&length=512`
Response `200 OK`:
```json
{
  "offset": 0,
  "length": 512,
  "file_size": 28491585,
  "lines": [
    { "offset": 0, "hex": "4d 4d 00 2a 00 00 00 08 ...", "ascii": "MM.*...." }
  ]
}
```

### `GET /api/dng/previews?file=...`
Response `200 OK`:
```json
{
  "previews": [
    {
      "ifd_path": "IFD0",
      "role": "thumbnail_jpeg",
      "width": 160,
      "height": 120,
      "offset": 1234,
      "byte_length": 12345,
      "is_full_size": false,
      "is_jpeg": true,
      "image_url": "/api/dng/preview-image?file=...&ifd=IFD0"
    }
  ]
}
```

### `GET /api/dng/preview-image?file=...&ifd=...`
Response `200 OK`:
- Binary `image/jpeg` (direct extracted bytes when `is_jpeg == true`, or encoded PNG `image/png` if uncompressed preview).

### `GET /api/dng/c2pa?file=...&verify=1`
Parses and cryptographically verifies the C2PA Content Credentials JUMBF manifest store embedded in TIFF tag `0xCD41` (52545). Returns `{ "present": false, ... }` when the file has no C2PA tag, or `{ "present": true, "claim": ..., "signature": ..., "certificates": [...], "data_hash": ..., "assertions": [...], "boxes": [...], "verification": { "verified_locally": true, "data_hash_ok": true, "assertions_ok": true, "signature_ok": true, "cert_chain_ok": true, ... }, "thumbnail_url": "/api/dng/c2pa/thumbnail?file=..." }`.

### `GET /api/dng/c2pa/thumbnail?file=...`
Returns the embedded signed C2PA claim thumbnail (`image/jpeg` or `image/png`) directly from the JUMBF store (`404` if absent).

### `GET /api/dng/calibration?file=...`
Response `200 OK`:
```json
{
  "camera_model": "LEICA Q3",
  "profile_name": "Embedded",
  "dng_version": "1.4.0.0",
  "is_monochrome": false,
  "photometric": 32803,
  "samples_per_pixel": 1,
  "cfa_string": "RGGB",
  "bits_per_sample": 14,
  "black_level": [[1023.0, 1023.0], [1023.0, 1023.0]],
  "white_level": 16383.0,
  "has_linearization_table": false,
  "active_area": [0, 0, 6344, 9536],
  "default_crop_origin": [8.0, 4.0],
  "default_crop_size": [9520.0, 6336.0],
  "orientation": 1,
  "illuminant1": { "id": 17, "name": "Standard Light A", "cct": 2856.0 },
  "illuminant2": { "id": 21, "name": "D65", "cct": 6504.0 },
  "color_matrix1": [[...], [...], [...]],
  "color_matrix2": [[...], [...], [...]],
  "camera_calibration1": [[...], [...], [...]],
  "camera_calibration2": [[...], [...], [...]],
  "forward_matrix1": null,
  "forward_matrix2": null,
  "as_shot_neutral": [0.5, 1.0, 0.6],
  "analog_balance": [1.0, 1.0, 1.0],
  "wb_gains": [2.0, 1.0, 1.66],
  "estimated_cct": 5400.0,
  "estimated_tint": 0.002,
  "baseline_exposure": 0.0,
  "interp_weight": 0.72,
  "camera_to_xyz_d50": [[...], [...], [...]],
  "camera_to_srgb": [[...], [...], [...]],
  "camera_to_p3": [[...], [...], [...]],
  "profile_tone_curve": [[0.0, 0.0], [1.0, 1.0]],
  "opcodes": {
    "OpcodeList1": [],
    "OpcodeList2": [],
    "OpcodeList3": [ { "id": 1, "name": "WarpRectilinear", "version": "1.3.0.0", "flags": 1, "param_bytes": 152, "params": { ... } } ]
  }
}
```
Note: All 3x3 matrices are serialized in row-major order `[[r1c1, r1c2, r1c3], [r2c1, r2c2, r2c3], [r3c1, r3c2, r3c3]]`.

### `GET /api/dng/raw/stats?file=...`
Response `200 OK`:
```json
{
  "width": 5984,
  "height": 4000,
  "raw_width": 5984,
  "raw_height": 4000,
  "total_pixels": 23936000,
  "is_monochrome": false,
  "cfa_string": "BGGR",
  "cfa_pattern": [2, 1, 1, 0],
  "black_level": [[0.0, 0.0], [0.0, 0.0]],
  "white_level": 15000.0,
  "decode_ms": 412.5,
  "channels": [
    {
      "name": "R",
      "count": 5984000,
      "min": 0,
      "max": 14999,
      "mean": 2100.5,
      "median": 1800.0,
      "std": 1420.2,
      "p1": 120.0,
      "p50": 1800.0,
      "p99": 9200.0,
      "black_level": 0.0,
      "white_level": 15000.0,
      "below_black_count": 10,
      "below_black_pct": 0.0002,
      "clipped_count": 0,
      "clipped_pct": 0.0
    }
  ],
  "hist_bins": 256,
  "hist_edges": [0.0, 58.59, ...],
  "hist_linear": { "R": [...], "G1": [...], "G2": [...], "B": [...] },
  "hist_log": { "R": [...], "G1": [...], "G2": [...], "B": [...] }
}
```

### `GET /api/dng/raw/view?file=...&mode=bayer_color&x=0&y=0&w=0&h=0&out_w=1024&stretch=auto&apply_warp=0`
Response `200 OK`:
- Binary `image/png` with custom response headers:
  - `X-Image-Width`: rendered pixel width
  - `X-Image-Height`: rendered pixel height
  - `X-Sensor-Width`: full raw width
  - `X-Sensor-Height`: full raw height
- Optional `apply_warp=1` applies embedded DNG geometric warp opcodes (`WarpRectilinear` / `WarpFisheye`) for non-Bayer modes (`raw_gray`, `mono`, `channel_r`, `channel_g1`, `channel_g2`, `channel_b`) and for all modes on monochrome LinearRaw sensors; ignored for `bayer_color` on Bayer CFA sensors.

### `GET /api/dng/raw/probe?file=...&x=100&y=100&mode=bayer_color&apply_warp=0`
Response `200 OK`:
```json
{
  "x": 100,
  "y": 100,
  "cfa_label": "B",
  "raw_dn": 1520,
  "black_level": 0.0,
  "black_subtracted": 1520.0,
  "normalized": 0.10133,
  "neighborhood_5x5": [[...], [...], [...], [...], [...]],
  "neighborhood_cfa": [["B","G1",...], ...]
}
```

### `POST /api/dng/pipeline/render`
Request JSON:
```json
{
  "file": "m240/L1002699.DNG",
  "engine": "julia",
  "stage": "final",
  "demosaic": "malvar",
  "wb_mode": "as_shot",
  "wb_gains": [1.0, 1.0, 1.0],
  "exposure_ev": 0.0,
  "apply_baseline_exposure": true,
  "color_space": "srgb",
  "tone_curve": "srgb",
  "apply_crop": true,
  "apply_warp": false,
  "preview_max_dim": 1400
}
```
Note: `apply_warp: true` applies embedded DNG geometric warp opcodes (`WarpRectilinear` / `WarpFisheye`) post-demosaic (stages `demosaic`, `color_matrix`, `final`, and `libraw` comparison); ignored for raw Bayer stages (`raw_norm`, `white_balance`). For monochrome LinearRaw DNGs (`is_monochrome: true`), `demosaic` accepts `"none"` (or gracefully bypasses any Bayer algorithm symbol), returning `"demosaic": "none"` and `"is_monochrome": true` with lossless full-resolution neutral grayscale output.
Response `200 OK` (JSON with base64 PNG + metadata & timings):
```json
{
  "width": 1400,
  "height": 936,
  "engine": "julia",
  "stage": "final",
  "demosaic": "malvar",
  "total_ms": 84.2,
  "timings": [
    { "stage": "normalize", "ms": 12.1 },
    { "stage": "white_balance", "ms": 5.4 }
  ],
  "histogram": {
    "r": [...],
    "g": [...],
    "b": [...]
  },
  "image_data_url": "data:image/png;base64,..."
}
```
Note: Returning JSON with `image_data_url` + `timings` + `histogram` avoids two round trips and makes the frontend super clean and synchronous!

### `POST /api/dng/export`
Request JSON:
```json
{
  "file": "q3/Q1002754.DNG",
  "engine": "julia",
  "format": "tiff",
  "bit_depth": 16,
  "jpeg_quality": 92,
  "out_path": "",
  "demosaic": "malvar",
  "wb_mode": "as_shot",
  "wb_gains": [1.0, 1.0, 1.0],
  "exposure_ev": 0.0,
  "apply_baseline_exposure": true,
  "color_space": "srgb",
  "tone_curve": "srgb",
  "apply_crop": true,
  "apply_warp": false
}
```
If `out_path` is empty, server writes to `<root_dir>/exports/<basename>_<engine>_<demosaic>.<ext>`.
Export targets (including resolved symlinks) must land strictly inside `root_dir` and must not point to an existing directory; anything else is rejected with `400` (write sandbox).
Response `200 OK`:
```json
{
  "out_path": "/abs/path/exports/Q1002754_julia_malvar.tiff",
  "file_size": 12345678,
  "width": 9520,
  "height": 6336,
  "format": "tiff",
  "bit_depth": 16,
  "total_ms": 1250.4
}
```
