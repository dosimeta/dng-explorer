using Test
using DngExplorer
using Base64
using HTTP
using JSON
using JpegTurbo
using LinearAlgebra
using PNGFiles
using TiffImages

const REPO_DIR = normpath(joinpath(@__DIR__, ".."))
const SAMPLE_DIR = get(ENV, "DNG_SAMPLE_DIR", joinpath(REPO_DIR, "sample-images"))

const M240_PATH    = joinpath(SAMPLE_DIR, "m240", "L1002699.DNG")
const MEV1_PATH    = joinpath(SAMPLE_DIR, "mev1", "L1000291.DNG")
const Q3_PATH      = joinpath(SAMPLE_DIR, "q3",   "Q1002754.DNG")
const Q3_MONO_PATH = joinpath(SAMPLE_DIR, "q3-43-mono", "M1000031.DNG")

const ALL_SAMPLES = [
    ("m240", "m240/L1002699.DNG", M240_PATH),
    ("mev1", "mev1/L1000291.DNG", MEV1_PATH),
    ("q3",   "q3/Q1002754.DNG",   Q3_PATH),
]

const VALID_SPAN_CATEGORIES = Set([
    :header, :ifd, :tag_data, :xmp, :makernote,
    :preview_data, :raw_data, :opcode, :c2pa, :padding,
])

function get_server_port(srv)::Int
    try
        p = Int(srv.bound_port)
        p > 0 && return p
    catch
    end
    try
        return Int(HTTP.Sockets.getsockname(srv.listener.server)[2])
    catch
    end
    error("Unable to determine bound port for HTTP.Server (fields: $(propertynames(srv)))")
end

function has_ifd_role(nodes::Vector{IfdNode}, target::Symbol)::Bool
    for n in nodes
        n.role == target && return true
        has_ifd_role(n.children, target) && return true
    end
    return false
end

function verify_png_bytes(bytes::AbstractVector{UInt8})
    @test length(bytes) > 24
    @test bytes[1:8] == UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
end

@testset "DngExplorer.jl Full Verification Suite" begin

    for (name, _, path) in ALL_SAMPLES
        @assert isfile(path) "Missing sample DNG ($name) at $path"
    end

    # Parse documents & calibrations once for reuse across testsets
    docs = Dict(name => parse_dng(path) for (name, _, path) in ALL_SAMPLES)
    calibs = Dict(name => extract_calibration(docs[name]) for (name, _, _) in ALL_SAMPLES)

    # =========================================================================
    # 1. Parser, Endianness, IFD Hierarchy, XMP & Opcodes
    # =========================================================================
    @testset "1. Parser & Endianness" begin
        # --- Leica M (Typ 240): Big-Endian (MM), raw in SubIFD[0], BGGR ---
        d_m240 = docs["m240"]
        @test d_m240.endian == :big
        @test d_m240.magic == 0x002a
        @test d_m240.file_size == filesize(M240_PATH)
        @test d_m240.raw_ifd_path == "IFD0/SubIFD[0]"
        @test d_m240.xmp_xml !== nothing && occursin("xmpmeta", lowercase(d_m240.xmp_xml))
        @test has_ifd_role(d_m240.ifds, :exif)
        @test has_ifd_role(d_m240.ifds, :makernote)

        raw_m240_ifd = find_ifd(d_m240, "IFD0/SubIFD[0]")
        @test raw_m240_ifd !== nothing
        @test raw_m240_ifd.role == :raw_cfa
        @test Int(get_tag(raw_m240_ifd, 256).raw_value) == 5984
        @test Int(get_tag(raw_m240_ifd, 257).raw_value) == 4000
        @test Int(get_tag(raw_m240_ifd, 258).raw_value) == 16
        @test calibs["m240"].cfa_string == "BGGR"
        @test all(calibs["m240"].black_level .== 0.0)
        @test calibs["m240"].white_level == 15000.0
        @test calibs["m240"].dng_version == "1.3.0.0"

        # Negative lookups
        @test find_ifd(d_m240, "IFD0/DoesNotExist") === nothing
        @test get_tag(raw_m240_ifd, 0xFFFF) === nothing

        # --- Leica M EV1: Little-Endian (II), raw directly in IFD0, RGGB, 4 SubIFD previews ---
        d_mev1 = docs["mev1"]
        @test d_mev1.endian == :little
        @test d_mev1.magic == 0x002a
        @test d_mev1.file_size == filesize(MEV1_PATH)
        @test d_mev1.raw_ifd_path == "IFD0"
        @test d_mev1.xmp_xml !== nothing && !isempty(d_mev1.xmp_xml)
        @test has_ifd_role(d_mev1.ifds, :exif)
        @test has_ifd_role(d_mev1.ifds, :makernote)

        raw_mev1_ifd = find_ifd(d_mev1, "IFD0")
        @test raw_mev1_ifd !== nothing
        @test raw_mev1_ifd.role == :raw_cfa
        @test Int(get_tag(raw_mev1_ifd, 256).raw_value) == 9536
        @test Int(get_tag(raw_mev1_ifd, 257).raw_value) == 6336
        @test Int(get_tag(raw_mev1_ifd, 258).raw_value) == 16
        @test calibs["mev1"].cfa_string == "RGGB"
        @test all(calibs["mev1"].black_level .== 1023.0)
        @test calibs["mev1"].white_level == 16383.0
        @test calibs["mev1"].profile_name == "PROFILE M11"
        @test calibs["mev1"].dng_version == "1.4.0.0"

        # --- Leica Q3: Little-Endian (II), raw in SubIFD[0], 14-bit RGGB, 4-value BlackLevel, OpcodeList3 ---
        d_q3 = docs["q3"]
        @test d_q3.endian == :little
        @test d_q3.magic == 0x002a
        @test d_q3.file_size == filesize(Q3_PATH)
        @test d_q3.raw_ifd_path == "IFD0/SubIFD[0]"
        @test d_q3.xmp_xml !== nothing && !isempty(d_q3.xmp_xml)
        @test has_ifd_role(d_q3.ifds, :exif)
        @test has_ifd_role(d_q3.ifds, :makernote)

        raw_q3_ifd = find_ifd(d_q3, "IFD0/SubIFD[0]")
        @test raw_q3_ifd !== nothing
        @test raw_q3_ifd.role == :raw_cfa
        @test Int(get_tag(raw_q3_ifd, 256).raw_value) == 9536
        @test Int(get_tag(raw_q3_ifd, 257).raw_value) == 6344
        @test Int(get_tag(raw_q3_ifd, 258).raw_value) == 14
        @test calibs["q3"].bits_per_sample == 14
        @test calibs["q3"].cfa_string == "RGGB"
        @test size(calibs["q3"].black_level) == (2, 2)
        bl_tag = get_tag(raw_q3_ifd, 50714) # BlackLevel
        @test bl_tag !== nothing && bl_tag.count == 4
        @test all(calibs["q3"].black_level .> 0.0)
        @test calibs["q3"].white_level == 16383.0
        @test calibs["q3"].dng_version == "1.4.0.0"

        # OpcodeList3 decoded on Q3
        @test haskey(d_q3.opcodes, "OpcodeList3")
        ops3 = d_q3.opcodes["OpcodeList3"]
        @test length(ops3) >= 1
        op0 = ops3[1]
        @test Int(op0["id"]) == 1
        @test op0["name"] == "WarpRectilinear"
        @test haskey(op0, "params") && !isempty(op0["params"])
    end

    # =========================================================================
    # 2. Byte-Span 100% Coverage & Hex Slice Inspector
    # =========================================================================
    @testset "2. Byte-Span Coverage & read_hex_slice" begin
        for (name, _, path) in ALL_SAMPLES
            doc = docs[name]
            spans = doc.spans
            @test !isempty(spans)
            @test spans[1].offset == 0
            @test spans[1].category == :header
            @test spans[1].length == 8

            expected_offset = Int64(0)
            total_len = Int64(0)
            for s in spans
                @test s.length > 0
                @test s.offset == expected_offset
                @test s.category in VALID_SPAN_CATEGORIES
                expected_offset += s.length
                total_len += s.length
            end
            @test expected_offset == doc.file_size
            @test total_len == doc.file_size
            @test any(s -> s.category == :raw_data, spans)
            @test any(s -> s.category == :preview_data, spans)

            # Hex slice sanity
            h0 = read_hex_slice(path, 0, 32)
            @test h0.offset == 0
            @test h0.length == 32
            @test h0.file_size == doc.file_size
            @test length(h0.bytes) == 32
            @test length(h0.hex_lines) == 2
            @test haskey(h0.hex_lines[1], "offset")
            @test haskey(h0.hex_lines[1], "hex")
            @test haskey(h0.hex_lines[1], "ascii")

            if doc.endian == :big
                @test h0.bytes[1:4] == UInt8[0x4d, 0x4d, 0x00, 0x2a]
            else
                @test h0.bytes[1:4] == UInt8[0x49, 0x49, 0x2a, 0x00]
            end

            # Boundary clamping
            h_neg = read_hex_slice(path, -100, 16)
            @test h_neg.offset == 0
            @test h_neg.length == 16

            h_big = read_hex_slice(path, 0, 100_000)
            @test h_big.length == 65536
            @test length(h_big.bytes) == 65536

            h_eof = read_hex_slice(path, doc.file_size - 10, 64)
            @test h_eof.offset == doc.file_size - 10
            @test h_eof.length == 10
            @test length(h_eof.bytes) == 10

            h_past = read_hex_slice(path, doc.file_size + 50, 32)
            @test h_past.offset == doc.file_size
            @test h_past.length == 0
            @test isempty(h_past.bytes)
        end
    end

    # =========================================================================
    # 3. Embedded Previews Extraction & JpegTurbo Verification
    # =========================================================================
    @testset "3. Embedded Previews" begin
        expected_counts = Dict("m240" => 1, "mev1" => 4, "q3" => 3)

        for (name, _, _) in ALL_SAMPLES
            previews = extract_previews(docs[name])
            @test length(previews) == expected_counts[name]

            for p in previews
                @test p.is_jpeg
                @test p.width > 0 && p.height > 0
                @test length(p.bytes) > 100
                # Exact JPEG SOI & EOI markers
                @test p.bytes[1] == 0xff && p.bytes[2] == 0xd8
                @test p.bytes[end - 1] == 0xff && p.bytes[end] == 0xd9

                # Decodes cleanly via JpegTurbo with matching dimensions
                decoded = JpegTurbo.jpeg_decode(p.bytes)
                @test size(decoded, 1) == p.height
                @test size(decoded, 2) == p.width
            end

            if name == "mev1"
                # Confirm ~19 MB total embedded previews across the 4 SubIFDs
                total_prev_bytes = sum(p.byte_length for p in previews)
                @test total_prev_bytes > 15_000_000
                @test total_prev_bytes < 25_000_000
                dims = Set((p.width, p.height) for p in previews)
                @test (160, 120) in dims
                @test (9504, 6320) in dims
                @test (2112, 1408) in dims
                @test (720, 480) in dims
            elseif name == "q3"
                dims = Set((p.width, p.height) for p in previews)
                @test (720, 480) in dims
                @test (1620, 1080) in dims
                @test (9520, 6336) in dims
            elseif name == "m240"
                @test previews[1].width == 160 && previews[1].height == 120
            end
        end
    end

    # =========================================================================
    # 4. Color Calibration Engine (DNG Spec Ch. 6)
    # =========================================================================
    @testset "4. Color Calibration" begin
        ones3 = [1.0, 1.0, 1.0]
        for (name, _, _) in ALL_SAMPLES
            c = calibs[name]
            @test size(c.camera_to_xyz_d50) == (3, 3)
            @test size(c.camera_to_srgb) == (3, 3)
            @test size(c.camera_to_p3) == (3, 3)
            @test all(isfinite, c.camera_to_xyz_d50)
            @test all(isfinite, c.camera_to_srgb)
            @test all(isfinite, c.camera_to_p3)

            # Neutral white preservation: M * [1,1,1] ≈ [1,1,1]
            @test isapprox(c.camera_to_srgb * ones3, ones3; atol=1e-4)
            @test isapprox(c.camera_to_p3 * ones3, ones3; atol=1e-4)

            # Valid AsShotNeutral, WB gains, and CCT
            @test all(x -> isfinite(x) && x > 0.0, c.as_shot_neutral)
            @test all(x -> isfinite(x) && x > 0.0, c.wb_gains)
            @test isapprox(c.wb_gains[2], 1.0; atol=1e-4)
            @test isfinite(c.estimated_cct) && 1500.0 <= c.estimated_cct <= 25000.0
            @test isfinite(c.estimated_tint)
            @test 0.0 <= c.interp_weight <= 1.0

            # Interpolate helper sanity across CCTs
            if isdefined(DngExplorer, :interpolate_color_matrix)
                m_warm = DngExplorer.interpolate_color_matrix(c; cct=2856.0)
                m_cool = DngExplorer.interpolate_color_matrix(c; cct=6504.0)
                @test size(m_warm) == (3, 3) && all(isfinite, m_warm)
                @test size(m_cool) == (3, 3) && all(isfinite, m_cool)
            end
        end
    end

    # =========================================================================
    # 5. Raw Decoder (LibRaw_jll) & Sensor Analysis
    # =========================================================================
    @testset "5. Raw Decoder & Analysis" begin
        clear_raw_cache!()

        expected_raw = Dict(
            "m240" => (5984, 4000, "BGGR"),
            "mev1" => (9536, 6336, "RGGB"),
            "q3"   => (9536, 6344, "RGGB"),
        )

        for (name, _, path) in ALL_SAMPLES
            exp_w, exp_h, exp_cfa = expected_raw[name]
            raw = decode_raw(path)
            @test raw.width == exp_w
            @test raw.height == exp_h
            @test size(raw.raw) == (exp_h, exp_w)
            @test raw.cfa_string == exp_cfa
            @test raw.decode_ms > 0.0

            # Cache hit verification
            raw_cached = decode_raw(path; use_cache=true)
            @test raw_cached === raw

            calib = calibs[name]
            analysis = analyze_raw(raw, calib; bins=256)
            @test analysis.width == exp_w
            @test analysis.height == exp_h
            @test analysis.total_pixels == exp_w * exp_h
            @test analysis.cfa_string == exp_cfa
            @test length(analysis.channels) == 4
            @test [ch.name for ch in analysis.channels] == ["R", "G1", "G2", "B"]

            # Channel stats consistency & DN range
            @test sum(ch.count for ch in analysis.channels) == exp_w * exp_h
            max_possible_dn = (1 << min(calib.bits_per_sample, 16)) - 1
            for ch in analysis.channels
                @test ch.count == div(exp_w * exp_h, 4)
                @test 0 <= ch.min_val <= ch.max_val <= max_possible_dn
                @test ch.max_val > Int(round(ch.black_level))
                @test ch.p1 <= ch.p50 <= ch.p99
                @test isfinite(ch.mean_val) && isfinite(ch.std_val) && ch.std_val >= 0.0
                @test 0.0 <= ch.below_black_pct <= 100.0
                @test 0.0 <= ch.clipped_pct <= 100.0
            end
            if name == "m240"
                # Leica M240 has saturated pixels (15883) exceeding DNG WhiteLevel (15000)
                @test any(ch -> ch.clipped_count > 0, analysis.channels)
            elseif name == "mev1"
                # Leica M EV1 has read noise (min 1004) below BlackLevel (1023)
                @test any(ch -> ch.below_black_count > 0, analysis.channels)
            end

            # Histogram sum == width * height and log10(1 + c) consistency
            @test length(analysis.hist_edges) == 257
            total_hist = sum(sum(analysis.hist_linear[k]) for k in ("R", "G1", "G2", "B"))
            @test total_hist == exp_w * exp_h
            for k in ("R", "G1", "G2", "B")
                @test length(analysis.hist_linear[k]) == 256
                @test length(analysis.hist_log[k]) == 256
                @test isapprox(analysis.hist_log[k], log10.(1.0 .+ analysis.hist_linear[k]); atol=1e-9)
            end

            # Pixel probe: Bayer phase labels, 5x5 neighborhood, and clamping
            p00 = probe_pixel(raw, calib, 0, 0)
            p10 = probe_pixel(raw, calib, 1, 0)
            p01 = probe_pixel(raw, calib, 0, 1)
            p11 = probe_pixel(raw, calib, 1, 1)
            if exp_cfa == "BGGR"
                @test p00.cfa_label == "B"
                @test p10.cfa_label == "G2"
                @test p01.cfa_label == "G1"
                @test p11.cfa_label == "R"
            else # RGGB
                @test p00.cfa_label == "R"
                @test p10.cfa_label == "G1"
                @test p01.cfa_label == "G2"
                @test p11.cfa_label == "B"
            end

            pmid = probe_pixel(raw, calib, div(exp_w, 2), div(exp_h, 2))
            @test size(pmid.neighborhood_5x5) == (5, 5)
            @test size(pmid.neighborhood_cfa) == (5, 5)
            @test pmid.neighborhood_5x5[3, 3] == pmid.raw_dn
            @test pmid.neighborhood_cfa[3, 3] == pmid.cfa_label
            @test isfinite(pmid.normalized)

            p_clamp_lo = probe_pixel(raw, calib, -10, -20)
            @test p_clamp_lo.x == 0 && p_clamp_lo.y == 0
            p_clamp_hi = probe_pixel(raw, calib, exp_w + 50, exp_h + 50)
            @test p_clamp_hi.x == exp_w - 1 && p_clamp_hi.y == exp_h - 1
        end

        # render_raw_view: all 6 modes, all 3 stretches, overview + zoomed-in nearest-neighbor crop
        raw_m240 = decode_raw(M240_PATH)
        calib_m240 = calibs["m240"]
        for mode in (:bayer_color, :raw_gray, :channel_r, :channel_g1, :channel_g2, :channel_b)
            img = render_raw_view(raw_m240, calib_m240; mode=mode, out_w=256, stretch=:auto)
            @test img isa Array{UInt8, 3}
            @test size(img, 3) == 3
            @test size(img, 2) > 0 && size(img, 1) > 0
            @test any(>(0x00), img)
        end
        for stretch in (:auto, :linear, :gamma)
            img = render_raw_view(raw_m240, calib_m240; mode=:bayer_color, out_w=256, stretch=stretch)
            @test img isa Array{UInt8, 3} && size(img, 3) == 3
        end
        # High-zoom crop (>= 8x magnification)
        zoom_img = render_raw_view(raw_m240, calib_m240; mode=:bayer_color, x=500, y=500, w=32, h=24, out_w=256, stretch=:auto)
        @test size(zoom_img, 2) == 256
        @test size(zoom_img, 1) == 192
        @test size(zoom_img, 3) == 3

        # Regression: zero Core.Box data race under multithreading in render_raw_view (:bayer_color)
        raw_q3_view = decode_raw(Q3_PATH)
        calib_q3_view = calibs["q3"]
        for (rw, cal, x0, y0) in ((raw_q3_view, calib_q3_view, 5450, 1974), (raw_m240, calib_m240, 2900, 1950))
            v = render_raw_view(rw, cal; mode=:bayer_color, x=x0, y=y0, w=136, h=68, out_w=136, stretch=:auto)
            @test size(v) == (68, 136, 3)
            parity_ok = true
            pat = rw.cfa_pattern
            for r in 1:68, c in 1:136
                sx = x0 + c - 1
                sy = y0 + r - 1
                col = pat[((sy & 1) << 1) + (sx & 1) + 1]
                r8, g8, b8 = v[r, c, 1], v[r, c, 2], v[r, c, 3]
                if col == 0x00
                    (g8 == 0 && b8 == 0) || (parity_ok = false; break)
                elseif col == 0x01
                    (r8 == 0 && b8 == 0) || (parity_ok = false; break)
                else
                    (r8 == 0 && g8 == 0) || (parity_ok = false; break)
                end
            end
            @test parity_ok
        end

        # Noise analysis: PTC, read noise, DR, banding, outliers, heatmap, and patch inspector
        noise_q3 = analyze_noise(raw_q3_view, calib_q3_view)
        @test length(noise_q3["channels"]) == 4
        @test noise_q3["channels"][2]["read_noise_dn"] > 0.0
        @test noise_q3["channels"][2]["dynamic_range_ev"] > 5.0
        @test !isempty(noise_q3["channels"][2]["ptc_points"])
        @test haskey(noise_q3, "banding") && haskey(noise_q3, "green_balance") && haskey(noise_q3, "outliers")
        nmap = render_noise_map(raw_q3_view, calib_q3_view; metric=:sigma, out_w=256)
        @test nmap isa Array{UInt8, 3} && size(nmap, 2) == 256 && size(nmap, 3) == 3
        npatch = analyze_noise_patch(raw_q3_view, calib_q3_view, 4000, 3000; size_px=64)
        @test npatch["width"] == 64 && npatch["height"] == 64 && length(npatch["channels"]) == 4
        @test startswith(npatch["residual_data_url"], "data:image/png;base64,")
    end

    # =========================================================================
    # 6. Conversion Pipeline, LibRaw Reference & Export
    # =========================================================================
    @testset "6. Conversion Pipeline & Export" begin
        raw_m240 = decode_raw(M240_PATH)
        calib_m240 = calibs["m240"]

        # All 5 pipeline stages
        for st in (:raw_norm, :white_balance, :demosaic, :color_matrix, :final)
            params = PipelineParams(stage=st, demosaic=:malvar, preview_max_dim=512)
            res = run_pipeline(raw_m240, calib_m240, params)
            @test res.stage == st
            @test res.image isa Array{Float32, 3}
            @test size(res.image) == (res.height, res.width, 3)
            @test max(res.width, res.height) <= 512
            @test all(isfinite, res.image)
            @test minimum(res.image) >= 0.0f0
            @test maximum(res.image) <= 1.0f0
            @test !isempty(res.timings_ms)
            @test res.total_ms >= 0.0
            @test length(res.hist_r) == 256 && sum(res.hist_r) == res.width * res.height
            @test length(res.hist_g) == 256 && sum(res.hist_g) == res.width * res.height
            @test length(res.hist_b) == 256 && sum(res.hist_b) == res.width * res.height
        end

        # All 5 demosaic algorithms on m240 (BGGR) and q3 (RGGB)
        raw_q3 = decode_raw(Q3_PATH)
        calib_q3 = calibs["q3"]
        for dm in (:half, :bilinear, :malvar, :hamilton_adams, :rcd)
            r1 = run_pipeline(raw_m240, calib_m240, PipelineParams(stage=:final, demosaic=dm, preview_max_dim=400))
            r2 = run_pipeline(raw_q3, calib_q3, PipelineParams(stage=:final, demosaic=dm, preview_max_dim=400))
            @test r1.demosaic == dm && all(isfinite, r1.image) && any(>(0.01f0), r1.image)
            @test r2.demosaic == dm && all(isfinite, r2.image) && any(>(0.01f0), r2.image)
        end

        # Color spaces, tone curves, WB modes
        for cs in (:srgb, :display_p3, :camera_raw)
            r = run_pipeline(raw_m240, calib_m240, PipelineParams(color_space=cs, preview_max_dim=320))
            @test all(isfinite, r.image)
        end
        for tc in (:srgb, :linear, :filmic, :profile)
            r = run_pipeline(raw_q3, calib_q3, PipelineParams(tone_curve=tc, preview_max_dim=320))
            @test all(isfinite, r.image)
        end
        for wb in (:as_shot, :none, :custom)
            r = run_pipeline(raw_m240, calib_m240, PipelineParams(wb_mode=wb, wb_gains=(1.5f0, 1.0f0, 1.3f0), preview_max_dim=320))
            @test all(isfinite, r.image)
        end

        # LibRaw reference render (8-bit and 16-bit) & convert_dng(:libraw)
        ref8 = render_libraw_reference(M240_PATH; output_bps=8)
        @test ref8 isa Array{UInt8, 3}
        @test size(ref8, 3) == 3
        @test size(ref8, 1) > 3000 && size(ref8, 2) > 5000

        ref16 = render_libraw_reference(M240_PATH; output_bps=16)
        @test ref16 isa Array{UInt16, 3}
        @test size(ref16) == size(ref8)

        res_lr = convert_dng(M240_PATH; params=PipelineParams(preview_max_dim=400), engine=:libraw, output_bps=8)
        @test res_lr.image isa Array{Float32, 3}
        @test size(res_lr.image, 3) == 3
        @test all(isfinite, res_lr.image)

        # Regression: Q3 Orientation=8 matches LibRaw upright portrait & DefaultCrop excludes right-edge sensor junk
        res_q3_julia = convert_dng(Q3_PATH; params=PipelineParams(preview_max_dim=1400), engine=:julia)
        res_q3_libraw = convert_dng(Q3_PATH; params=PipelineParams(preview_max_dim=1400), engine=:libraw)
        @test res_q3_julia.height > res_q3_julia.width
        @test res_q3_libraw.height > res_q3_libraw.width
        @test isapprox(res_q3_julia.width / res_q3_julia.height, res_q3_libraw.width / res_q3_libraw.height; atol=0.01)
        @test maximum(res_q3_julia.image[1, :, 1]) < 0.8f0 # no bright magenta border bleed from raw cols 9529..9536

        # encode_png_bytes for both Float32 and UInt8
        res_small = run_pipeline(raw_m240, calib_m240, PipelineParams(preview_max_dim=320))
        png_f32 = encode_png_bytes(res_small.image)
        verify_png_bytes(png_f32)
        u8_img = round.(UInt8, clamp.(res_small.image, 0.0f0, 1.0f0) .* 255.0f0)
        png_u8 = encode_png_bytes(u8_img)
        verify_png_bytes(png_u8)

        # File exports (PNG 8-bit, PNG 16-bit, TIFF 16-bit, JPEG) inside a temporary directory
        mktempdir() do tmpdir
            p_png8 = joinpath(tmpdir, "out8.png")
            out8 = export_image(res_small.image, p_png8; format=:png, bit_depth=8)
            @test isfile(out8) && filesize(out8) > 100
            verify_png_bytes(read(out8))
            loaded_png8 = PNGFiles.load(out8)
            @test size(loaded_png8) == (res_small.height, res_small.width)

            p_png16 = joinpath(tmpdir, "out16.png")
            out16 = export_image(res_small.image, p_png16; format=:png, bit_depth=16)
            @test isfile(out16) && filesize(out16) > 100
            verify_png_bytes(read(out16))
            loaded_png16 = PNGFiles.load(out16)
            @test size(loaded_png16) == (res_small.height, res_small.width)

            p_tiff = joinpath(tmpdir, "out16.tiff")
            out_tiff = export_image(res_small.image, p_tiff; format=:tiff, bit_depth=16)
            @test isfile(out_tiff) && filesize(out_tiff) > 100
            loaded_tiff = TiffImages.load(out_tiff)
            @test size(loaded_tiff) == (res_small.height, res_small.width)

            p_jpg = joinpath(tmpdir, "out.jpg")
            out_jpg = export_image(res_small.image, p_jpg; format=:jpeg, jpeg_quality=90)
            @test isfile(out_jpg) && filesize(out_jpg) > 100
            jpg_bytes = read(out_jpg)
            @test jpg_bytes[1:2] == UInt8[0xff, 0xd8]
            loaded_jpg = JpegTurbo.jpeg_decode(jpg_bytes)
            @test size(loaded_jpg, 1) == res_small.height && size(loaded_jpg, 2) == res_small.width
        end
    end

    # =========================================================================
    # 7. Live HTTP API & Static Server Tests
    # =========================================================================
    @testset "7. Live HTTP API" begin
        srv = DngExplorer.serve(; dir=SAMPLE_DIR, host="127.0.0.1", port=0, async=true)
        try
            port = get_server_port(srv)
            base = "http://127.0.0.1:$(port)"

            # Static UI root & assets
            r_root = HTTP.get("$base/"; status_exception=false)
            @test r_root.status == 200
            @test occursin("text/html", HTTP.header(r_root, "Content-Type"))
            @test occursin("DngExplorer", String(r_root.body))

            r_css = HTTP.get("$base/styles.css"; status_exception=false)
            @test r_css.status == 200
            @test occursin("text/css", HTTP.header(r_css, "Content-Type"))

            r_js = HTTP.get("$base/js/app.js"; status_exception=false)
            @test r_js.status == 200
            @test occursin("javascript", HTTP.header(r_js, "Content-Type"))

            # Path traversal protection
            for bad_path in ("/../Project.toml", "/%2e%2e/Project.toml", "/js/../../Project.toml", "/..%2fProject.toml")
                r_bad = HTTP.get("$base$bad_path"; status_exception=false)
                @test r_bad.status in (400, 403, 404)
            end

            # GET /api/files
            r_files = HTTP.get("$base/api/files"; status_exception=false)
            @test r_files.status == 200
            j_files = JSON.parse(String(r_files.body))
            @test haskey(j_files, "root_dir") && haskey(j_files, "files")
            rel_paths = Set(f["rel_path"] for f in j_files["files"])
            @test "m240/L1002699.DNG" in rel_paths
            @test "mev1/L1000291.DNG" in rel_paths
            @test "q3/Q1002754.DNG" in rel_paths

            # GET /api/dng/structure on all 3 files
            for (name, rel, _) in ALL_SAMPLES
                r_st = HTTP.get("$base/api/dng/structure?file=$(HTTP.URIs.escapeuri(rel))"; status_exception=false)
                @test r_st.status == 200
                js = JSON.parse(String(r_st.body))
                @test js["file_size"] == docs[name].file_size
                @test js["endian"] == String(docs[name].endian)
                @test js["raw_ifd_path"] == docs[name].raw_ifd_path
                @test !isempty(js["spans"])
                @test !isempty(js["ifds"])
                @test haskey(js["summary"], "byte_breakdown")
                if name == "q3"
                    @test length(js["opcodes"]["OpcodeList3"]) >= 1
                end
            end

            # GET /api/dng/hex
            r_hex = HTTP.get("$base/api/dng/hex?file=m240/L1002699.DNG&offset=0&length=64"; status_exception=false)
            @test r_hex.status == 200
            j_hex = JSON.parse(String(r_hex.body))
            @test j_hex["offset"] == 0
            @test j_hex["length"] == 64
            @test length(j_hex["lines"]) == 4
            @test startswith(lowercase(j_hex["lines"][1]["hex"]), "4d 4d 00 2a")

            # GET /api/dng/previews & /api/dng/preview-image
            r_prev = HTTP.get("$base/api/dng/previews?file=mev1/L1000291.DNG"; status_exception=false)
            @test r_prev.status == 200
            j_prev = JSON.parse(String(r_prev.body))
            @test length(j_prev["previews"]) == 4
            first_url = j_prev["previews"][1]["image_url"]
            r_pimg = HTTP.get("$base$first_url"; status_exception=false)
            @test r_pimg.status == 200
            @test occursin("image/jpeg", HTTP.header(r_pimg, "Content-Type"))
            @test r_pimg.body[1:2] == UInt8[0xff, 0xd8]
            @test r_pimg.body[end - 1:end] == UInt8[0xff, 0xd9]

            # GET /api/dng/calibration
            r_cal = HTTP.get("$base/api/dng/calibration?file=q3/Q1002754.DNG"; status_exception=false)
            @test r_cal.status == 200
            j_cal = JSON.parse(String(r_cal.body))
            @test j_cal["cfa_string"] == "RGGB"
            @test j_cal["bits_per_sample"] == 14
            @test length(j_cal["camera_to_srgb"]) == 3
            @test length(j_cal["opcodes"]["OpcodeList3"]) >= 1

            # GET /api/dng/raw/stats
            r_stats = HTTP.get("$base/api/dng/raw/stats?file=m240/L1002699.DNG"; status_exception=false)
            @test r_stats.status == 200
            j_stats = JSON.parse(String(r_stats.body))
            @test j_stats["width"] == 5984 && j_stats["height"] == 4000
            @test j_stats["cfa_string"] == "BGGR"
            @test length(j_stats["channels"]) == 4
            api_hist_sum = sum(sum(j_stats["hist_linear"][k]) for k in ("R", "G1", "G2", "B"))
            @test api_hist_sum == 5984 * 4000

            # GET /api/dng/raw/view
            r_view = HTTP.get("$base/api/dng/raw/view?file=m240/L1002699.DNG&mode=bayer_color&out_w=256&stretch=auto"; status_exception=false)
            @test r_view.status == 200
            @test occursin("image/png", HTTP.header(r_view, "Content-Type"))
            @test parse(Int, HTTP.header(r_view, "X-Sensor-Width")) == 5984
            @test parse(Int, HTTP.header(r_view, "X-Sensor-Height")) == 4000
            @test parse(Int, HTTP.header(r_view, "X-Image-Width")) > 0
            @test parse(Int, HTTP.header(r_view, "X-Image-Height")) > 0
            verify_png_bytes(r_view.body)

            # GET /api/dng/raw/probe
            r_probe = HTTP.get("$base/api/dng/raw/probe?file=m240/L1002699.DNG&x=100&y=100"; status_exception=false)
            @test r_probe.status == 200
            j_probe = JSON.parse(String(r_probe.body))
            @test j_probe["x"] == 100 && j_probe["y"] == 100
            @test j_probe["cfa_label"] == "B"
            @test length(j_probe["neighborhood_5x5"]) == 5
            @test length(j_probe["neighborhood_5x5"][1]) == 5

            # GET /api/dng/raw/noise, /api/dng/raw/noise-map, /api/dng/raw/noise-patch
            r_noise = HTTP.get("$base/api/dng/raw/noise?file=mev1/L1000291.DNG"; status_exception=false)
            @test r_noise.status == 200
            j_noise = JSON.parse(String(r_noise.body))
            @test length(j_noise["channels"]) == 4
            @test j_noise["channels"][2]["dynamic_range_ev"] > 8.0

            r_nmap = HTTP.get("$base/api/dng/raw/noise-map?file=mev1/L1000291.DNG&metric=snr&out_w=256"; status_exception=false)
            @test r_nmap.status == 200
            @test occursin("image/png", HTTP.header(r_nmap, "Content-Type"))
            verify_png_bytes(r_nmap.body)

            r_npatch = HTTP.get("$base/api/dng/raw/noise-patch?file=mev1/L1000291.DNG&x=4000&y=3000&size=64"; status_exception=false)
            @test r_npatch.status == 200
            j_npatch = JSON.parse(String(r_npatch.body))
            @test j_npatch["width"] == 64 && length(j_npatch["channels"]) == 4
            @test startswith(j_npatch["residual_data_url"], "data:image/png;base64,")

            # POST /api/dng/pipeline/render (both julia and libraw engines)
            for eng in ("julia", "libraw")
                payload = JSON.json(Dict(
                    "file" => "m240/L1002699.DNG",
                    "engine" => eng,
                    "stage" => "final",
                    "demosaic" => "malvar",
                    "wb_mode" => "as_shot",
                    "exposure_ev" => 0.0,
                    "color_space" => "srgb",
                    "tone_curve" => "srgb",
                    "preview_max_dim" => 400,
                ))
                r_pipe = HTTP.post(
                    "$base/api/dng/pipeline/render",
                    ["Content-Type" => "application/json"],
                    payload;
                    status_exception=false,
                )
                @test r_pipe.status == 200
                j_pipe = JSON.parse(String(r_pipe.body))
                @test j_pipe["engine"] == eng
                @test j_pipe["width"] > 0 && j_pipe["height"] > 0
                @test startswith(j_pipe["image_data_url"], "data:image/png;base64,")
                b64_part = split(j_pipe["image_data_url"], ","; limit=2)[2]
                verify_png_bytes(base64decode(b64_part))
                @test length(j_pipe["histogram"]["r"]) == 256
                @test !isempty(j_pipe["timings"])
                @test j_pipe["full_width"] == 5976 && j_pipe["full_height"] == 3992
            end

            # POST /api/dng/pipeline/render native 1:1 upright ROI on rotated Q3 (Orientation=8)
            for (eng, dm) in (("julia", "malvar"), ("julia", "rcd"), ("julia", "hamilton_adams"), ("julia", "bilinear"), ("julia", "half"), ("libraw", "malvar"))
                roi_payload = JSON.json(Dict(
                    "file" => "q3/Q1002754.DNG",
                    "engine" => eng,
                    "stage" => "final",
                    "demosaic" => dm,
                    "roi" => Dict("x" => 2900, "y" => 4500, "w" => 320, "h" => 240),
                ))
                r_roi = HTTP.post(
                    "$base/api/dng/pipeline/render",
                    ["Content-Type" => "application/json"],
                    roi_payload;
                    status_exception=false,
                )
                @test r_roi.status == 200
                j_roi = JSON.parse(String(r_roi.body))
                @test j_roi["full_width"] == 6336 && j_roi["full_height"] == 9520
                @test j_roi["width"] == 320 && j_roi["height"] == 240
                @test j_roi["roi"]["x"] == 2900 && j_roi["roi"]["y"] == 4500
                b64_roi = split(j_roi["image_data_url"], ","; limit=2)[2]
                verify_png_bytes(base64decode(b64_roi))
            end

            # POST /api/dng/export inside the server root directory (absolute & relative out_path)
            export_dir = joinpath(SAMPLE_DIR, "exports")
            export_dir_existed = isdir(export_dir)
            out_file = joinpath(export_dir, "runtests_api_export.png")
            rel_out_file = joinpath(export_dir, "runtests_api_export_rel.png")
            try
                isfile(out_file) && rm(out_file; force=true)
                isfile(rel_out_file) && rm(rel_out_file; force=true)

                payload = JSON.json(Dict(
                    "file" => "m240/L1002699.DNG",
                    "engine" => "julia",
                    "format" => "png",
                    "bit_depth" => 8,
                    "demosaic" => "half",
                    "out_path" => out_file,
                ))
                r_exp = HTTP.post(
                    "$base/api/dng/export",
                    ["Content-Type" => "application/json"],
                    payload;
                    status_exception=false,
                )
                @test r_exp.status == 200
                j_exp = JSON.parse(String(r_exp.body))
                @test j_exp["out_path"] == abspath(out_file)
                @test isfile(out_file) && filesize(out_file) == j_exp["file_size"]
                @test j_exp["file_size"] > 1000
                verify_png_bytes(read(out_file))

                # Relative out_path inside server root
                r_exp_rel = HTTP.post(
                    "$base/api/dng/export",
                    ["Content-Type" => "application/json"],
                    JSON.json(Dict(
                        "file" => "m240/L1002699.DNG",
                        "engine" => "julia",
                        "format" => "png",
                        "bit_depth" => 8,
                        "demosaic" => "half",
                        "out_path" => "exports/runtests_api_export_rel.png",
                    ));
                    status_exception=false,
                )
                @test r_exp_rel.status == 200
                @test isfile(rel_out_file)
                verify_png_bytes(read(rel_out_file))
            finally
                rm(out_file; force=true)
                rm(rel_out_file; force=true)
                if !export_dir_existed && isdir(export_dir) && isempty(readdir(export_dir))
                    rm(export_dir; force=true)
                end
            end

            # Security: out_path escaping root, targeting root itself, or targeting an existing dir is rejected
            mktempdir() do tmpdir
                sibling_evil = rstrip(abspath(SAMPLE_DIR), '/') * "_evil/evil.png"
                for evil in (
                    joinpath(tmpdir, "evil.png"),
                    joinpath(SAMPLE_DIR, "..", "..", "evil.png"),
                    "../../evil.png",
                    sibling_evil,
                    ".",
                    SAMPLE_DIR,
                    "m240",
                )
                    r_outside = HTTP.post(
                        "$base/api/dng/export",
                        ["Content-Type" => "application/json"],
                        JSON.json(Dict(
                            "file" => "m240/L1002699.DNG",
                            "format" => "png",
                            "out_path" => evil,
                        ));
                        status_exception=false,
                    )
                    @test r_outside.status == 400
                    @test haskey(JSON.parse(String(r_outside.body)), "error")
                end
            end
            @test !isfile(joinpath(SAMPLE_DIR, "..", "..", "evil.png"))

            # Security: POST endpoints require exact application/json media type (CSRF mitigation)
            for (endpoint, hdrs, body_str) in (
                ("/api/dng/pipeline/render", ["Content-Type" => "text/plain"], JSON.json(Dict("file" => "m240/L1002699.DNG", "preview_max_dim" => 64))),
                ("/api/dng/pipeline/render", ["Content-Type" => "application/json-evil"], JSON.json(Dict("file" => "m240/L1002699.DNG", "preview_max_dim" => 64))),
                ("/api/dng/export", ["Content-Type" => "application/x-www-form-urlencoded"], "file=m240/L1002699.DNG"),
                ("/api/open", Pair{String, String}[], JSON.json(Dict("path" => M240_PATH))),
            )
                r_badct = HTTP.post(
                    "$base$endpoint",
                    hdrs,
                    body_str;
                    status_exception=false,
                )
                @test r_badct.status == 415
                @test haskey(JSON.parse(String(r_badct.body)), "error")
            end

            # Parameterized application/json; charset=utf-8 is accepted
            r_ct_charset = HTTP.post(
                "$base/api/open",
                ["Content-Type" => "application/json; charset=utf-8"],
                JSON.json(Dict("path" => M240_PATH));
                status_exception=false,
            )
            @test r_ct_charset.status == 200

            # Security: DNS-rebinding mitigation rejects non-loopback Host headers on loopback server
            r_rebind = HTTP.get(
                "$base/api/files",
                ["Host" => "evil.com:$port"];
                status_exception=false,
            )
            @test r_rebind.status == 403
            @test haskey(JSON.parse(String(r_rebind.body)), "error")

            r_loopback_hdr = HTTP.get(
                "$base/api/files",
                ["Host" => "localhost:$port"];
                status_exception=false,
            )
            @test r_loopback_hdr.status == 200

            # Error handling: 400 & 404 JSON error responses
            r_missing = HTTP.get("$base/api/dng/structure"; status_exception=false)
            @test r_missing.status == 400
            @test haskey(JSON.parse(String(r_missing.body)), "error")

            r_notfound = HTTP.get("$base/api/dng/structure?file=nonexistent/nope.DNG"; status_exception=false)
            @test r_notfound.status == 404
            @test haskey(JSON.parse(String(r_notfound.body)), "error")

            r_nondng = HTTP.get("$base/api/dng/structure?file=$(HTTP.URIs.escapeuri(joinpath(REPO_DIR, "Project.toml")))"; status_exception=false)
            @test r_nondng.status == 400
            @test haskey(JSON.parse(String(r_nondng.body)), "error")

            r_badmode = HTTP.get("$base/api/dng/raw/view?file=m240/L1002699.DNG&mode=bogus_mode"; status_exception=false)
            @test r_badmode.status == 400
            @test haskey(JSON.parse(String(r_badmode.body)), "error")

            r_badjson = HTTP.post("$base/api/dng/pipeline/render", ["Content-Type" => "application/json"], "{bad json"; status_exception=false)
            @test r_badjson.status == 400
            @test haskey(JSON.parse(String(r_badjson.body)), "error")

            r_unknown_api = HTTP.get("$base/api/does_not_exist"; status_exception=false)
            @test r_unknown_api.status == 404
            @test haskey(JSON.parse(String(r_unknown_api.body)), "error")

            # POST /api/open valid DNG
            r_open_ok = HTTP.post("$base/api/open", ["Content-Type" => "application/json"], JSON.json(Dict("path" => M240_PATH)); status_exception=false)
            @test r_open_ok.status == 200
            j_open_ok = JSON.parse(String(r_open_ok.body))
            @test j_open_ok["name"] == "L1002699.DNG"
            @test j_open_ok["size"] == filesize(M240_PATH)

            r_open_404 = HTTP.post("$base/api/open", ["Content-Type" => "application/json"], JSON.json(Dict("path" => "/tmp/definitely_missing_12345.DNG")); status_exception=false)
            @test r_open_404.status == 404
            @test haskey(JSON.parse(String(r_open_404.body)), "error")
        finally
            close(srv)
        end
    end

    # =========================================================================
    # 8. Security Guards (loopback binding/Host gate & path helpers)
    # =========================================================================
    @testset "8. Security Guards" begin
        # Non-loopback hosts are refused before any socket is opened (async=true prevents hang on regression)
        for bad_host in ("0.0.0.0", "10.0.0.1", "192.168.1.50", "192.0.2.55", "example.com")
            @test_throws ArgumentError begin
                srv_bad = DngExplorer.serve(; dir=SAMPLE_DIR, host=bad_host, port=0, async=true)
                close(srv_bad)
            end
        end

        # Loopback hosts (including padded whitespace) bind fine
        for h in ("127.0.0.1", " 127.0.0.1 ", "localhost")
            srv_h = DngExplorer.serve(; dir=SAMPLE_DIR, host=h, port=0, async=true)
            try
                @test get_server_port(srv_h) > 0
            finally
                close(srv_h)
            end
        end

        # IPv6 loopback binds when supported by the OS (skip only on IPv6-disabled hosts)
        try
            srv_v6 = DngExplorer.serve(; dir=SAMPLE_DIR, host="::1", port=0, async=true)
            try
                @test get_server_port(srv_v6) > 0
            finally
                close(srv_v6)
            end
        catch e
            e isa Base.IOError || rethrow(e)
        end

        # allow_remote=true permits non-loopback Host headers and lifts the bind gate
        srv_ok = DngExplorer.serve(; dir=SAMPLE_DIR, host="127.0.0.1", port=0, async=true, allow_remote=true)
        try
            p_ok = get_server_port(srv_ok)
            @test p_ok > 0
            r_remote_hdr = HTTP.get(
                "http://127.0.0.1:$p_ok/api/files",
                ["Host" => "myserver.local:$p_ok"];
                status_exception=false,
            )
            @test r_remote_hdr.status == 200
        finally
            close(srv_ok)
        end

        try
            srv_remote = DngExplorer.serve(; dir=SAMPLE_DIR, host="0.0.0.0", port=0, async=true, allow_remote=true)
            try
                @test get_server_port(srv_remote) > 0
            finally
                close(srv_remote)
            end
        catch e
            e isa Base.IOError || rethrow(e)
        end

        # Trailing slash on server root dir does not break export write sandbox
        mktempdir() do tmp_root
            srv_slash = DngExplorer.serve(; dir=tmp_root * "/", host="127.0.0.1", port=0, async=true)
            try
                p_slash = get_server_port(srv_slash)
                r_sl = HTTP.post(
                    "http://127.0.0.1:$p_slash/api/dng/export",
                    ["Content-Type" => "application/json"],
                    JSON.json(Dict(
                        "file" => M240_PATH,
                        "engine" => "julia",
                        "format" => "png",
                        "bit_depth" => 8,
                        "demosaic" => "half",
                        "out_path" => "exports/trailing_slash_test.png",
                    ));
                    status_exception=false,
                )
                @test r_sl.status == 200
                @test isfile(joinpath(tmp_root, "exports", "trailing_slash_test.png"))
            finally
                close(srv_slash)
            end
        end

        # Internal helpers behave as documented
        @test DngExplorer._is_loopback_host("127.0.0.1")
        @test DngExplorer._is_loopback_host("127.9.9.9")
        @test DngExplorer._is_loopback_host("localhost")
        @test DngExplorer._is_loopback_host("::1")
        @test !DngExplorer._is_loopback_host("0.0.0.0")
        @test !DngExplorer._is_loopback_host("10.1.2.3")
        @test !DngExplorer._is_loopback_host("192.168.0.5")
        @test !DngExplorer._is_loopback_host("8.8.8.8")
        @test !DngExplorer._is_loopback_host("myhost.local")

        @test DngExplorer._is_loopback_host_header("127.0.0.1")
        @test DngExplorer._is_loopback_host_header("127.0.0.1:8080")
        @test DngExplorer._is_loopback_host_header("localhost:8080")
        @test DngExplorer._is_loopback_host_header("[::1]:8080")
        @test DngExplorer._is_loopback_host_header("[::1]")
        @test !DngExplorer._is_loopback_host_header("")
        @test !DngExplorer._is_loopback_host_header("evil.com:8080")
        @test !DngExplorer._is_loopback_host_header("localhost.evil.com:8080")
        @test !DngExplorer._is_loopback_host_header("127.0.0.1:abc")
        @test !DngExplorer._is_loopback_host_header("[::1]evil:8080")
        @test !DngExplorer._is_loopback_host_header("[127.0.0.1]:8080")

        @test DngExplorer._path_within("/a/b/c", "/a/b")
        @test DngExplorer._path_within("/a/b/c", "/a/b/")
        @test DngExplorer._path_within("/a/b", "/a/b")
        @test !DngExplorer._path_within("/a/b", "/a/b"; strict=true)
        @test DngExplorer._path_within("/a/b", "/")
        @test DngExplorer._path_within("/a/b", "/"; strict=true)
        @test !DngExplorer._path_within("/", "/"; strict=true)
        @test !DngExplorer._path_within("/a/bbaz/x", "/a/b")
        @test !DngExplorer._path_within("/a/b/../c", "/a/b")
        @test !DngExplorer._path_within("/etc/passwd", "/a/b")

        # Symlink escapes (existing target & dangling symlink) are rejected
        @static if !Sys.iswindows()
            mktempdir() do d_root
                mktempdir() do d_out
                    symlink(d_out, joinpath(d_root, "escape_dir"))
                    symlink(joinpath(d_out, "future.png"), joinpath(d_root, "dangling.png"))
                    @test DngExplorer._path_within(joinpath(d_root, "exports", "ok.png"), d_root; strict=true)
                    @test !DngExplorer._path_within(joinpath(d_root, "escape_dir", "evil.png"), d_root; strict=true)
                    @test !DngExplorer._path_within(joinpath(d_root, "dangling.png"), d_root; strict=true)
                end
            end
        end
    end

    # =========================================================================
    # 9. DNG Geometric Warp Opcodes (WarpRectilinear — Q3 sample)
    # =========================================================================
    @testset "9. DNG Geometric Warp Opcodes" begin
        q3_doc = parse_dng(Q3_PATH)
        q3_calib = extract_calibration(q3_doc)
        m240_doc = parse_dng(M240_PATH)
        m240_calib = extract_calibration(m240_doc)

        @test has_warp_opcode(q3_doc)
        @test has_warp_opcode(q3_calib)
        @test !has_warp_opcode(m240_doc)
        @test !has_warp_opcode(m240_calib)

        q3_raw = decode_raw(Q3_PATH)

        # Bayer pipeline stages (:raw_norm, :white_balance) must NOT apply geometric warp
        p_bayer_off = run_pipeline(q3_raw, q3_calib, PipelineParams(stage=:raw_norm, preview_max_dim=512, apply_warp=false))
        p_bayer_on  = run_pipeline(q3_raw, q3_calib, PipelineParams(stage=:raw_norm, preview_max_dim=512, apply_warp=true))
        @test p_bayer_off.image == p_bayer_on.image

        # Post-demosaic stage (:final) DOES apply WarpRectilinear and records lens_warp timing
        p_off = run_pipeline(q3_raw, q3_calib, PipelineParams(stage=:final, demosaic=:half, preview_max_dim=600, apply_warp=false))
        p_on  = run_pipeline(q3_raw, q3_calib, PipelineParams(stage=:final, demosaic=:half, preview_max_dim=600, apply_warp=true))
        @test size(p_off.image) == size(p_on.image)
        @test any(first(t) == "lens_warp" for t in p_on.timings_ms)
        @test !any(first(t) == "lens_warp" for t in p_off.timings_ms)
        # Corner region shifts noticeably while image remains well-behaved in [0, 1]
        @test maximum(abs.(p_on.image[1:60, 1:60, :] .- p_off.image[1:60, 1:60, :])) > 0.05f0
        @test all(x -> 0.0f0 <= x <= 1.0f0, p_on.image)

        # ROI detail render with apply_warp=true on a corner tile
        roi_off = DngExplorer.render_pipeline_roi(q3_raw, q3_calib, PipelineParams(stage=:final, demosaic=:malvar, apply_warp=false), (120, 120, 128, 128))
        roi_on  = DngExplorer.render_pipeline_roi(q3_raw, q3_calib, PipelineParams(stage=:final, demosaic=:malvar, apply_warp=true), (120, 120, 128, 128))
        @test size(roi_on.image) == (128, 128, 3)
        @test any(first(t) == "lens_warp" for t in roi_on.timings_ms)
        @test maximum(abs.(roi_on.image .- roi_off.image)) > 0.05f0

        # Raw sensor views: :bayer_color is NEVER warped; non-Bayer modes ARE warped
        rv_bayer_off = render_raw_view(q3_raw, q3_calib; mode=:bayer_color, out_w=320, apply_warp=false)
        rv_bayer_on  = render_raw_view(q3_raw, q3_calib; mode=:bayer_color, out_w=320, apply_warp=true)
        @test rv_bayer_off == rv_bayer_on

        for m in (:raw_gray, :channel_r, :channel_g1, :channel_b)
            rv_off = render_raw_view(q3_raw, q3_calib; mode=m, out_w=320, apply_warp=false)
            rv_on  = render_raw_view(q3_raw, q3_calib; mode=m, out_w=320, apply_warp=true)
            @test size(rv_off) == size(rv_on)
            @test any(rv_off .!= rv_on)
        end

        # probe_pixel maps warped non-Bayer corner coords inward, but leaves :bayer_color unchanged
        pr_bayer = probe_pixel(q3_raw, q3_calib, 100, 100; mode=:bayer_color, apply_warp=true)
        @test pr_bayer.x == 100 && pr_bayer.y == 100
        pr_warped = probe_pixel(q3_raw, q3_calib, 100, 100; mode=:channel_r, apply_warp=true)
        @test pr_warped.x > 100 && pr_warped.y > 100

        # HTTP API endpoints expose has_warp_opcode and accept apply_warp
        srv_w = DngExplorer.serve(; dir=SAMPLE_DIR, host="127.0.0.1", port=0, async=true)
        try
            pw = get_server_port(srv_w)
            bw = "http://127.0.0.1:$pw"

            r_cal_q3 = HTTP.get("$bw/api/dng/calibration?file=q3/Q1002754.DNG")
            @test r_cal_q3.status == 200
            @test JSON.parse(String(r_cal_q3.body))["has_warp_opcode"] == true

            r_cal_m240 = HTTP.get("$bw/api/dng/calibration?file=m240/L1002699.DNG")
            @test r_cal_m240.status == 200
            @test JSON.parse(String(r_cal_m240.body))["has_warp_opcode"] == false

            r_stats_q3 = HTTP.get("$bw/api/dng/raw/stats?file=q3/Q1002754.DNG")
            @test r_stats_q3.status == 200
            @test JSON.parse(String(r_stats_q3.body))["has_warp_opcode"] == true

            r_rv = HTTP.get("$bw/api/dng/raw/view?file=q3/Q1002754.DNG&mode=channel_g1&out_w=256&apply_warp=1")
            @test r_rv.status == 200
            verify_png_bytes(r_rv.body)

            r_pipe = HTTP.post(
                "$bw/api/dng/pipeline/render",
                ["Content-Type" => "application/json"],
                JSON.json(Dict(
                    "file" => "q3/Q1002754.DNG",
                    "engine" => "julia",
                    "stage" => "final",
                    "demosaic" => "half",
                    "apply_warp" => true,
                    "preview_max_dim" => 512,
                )),
            )
            @test r_pipe.status == 200
            j_pipe = JSON.parse(String(r_pipe.body))
            @test any(t["stage"] == "lens_warp" for t in j_pipe["timings"])
            verify_png_bytes(base64decode(split(j_pipe["image_data_url"], ","; limit=2)[2]))

            r_lr = HTTP.post(
                "$bw/api/dng/pipeline/render",
                ["Content-Type" => "application/json"],
                JSON.json(Dict(
                    "file" => "q3/Q1002754.DNG",
                    "engine" => "libraw",
                    "stage" => "final",
                    "apply_warp" => true,
                    "preview_max_dim" => 512,
                )),
            )
            @test r_lr.status == 200
            j_lr = JSON.parse(String(r_lr.body))
            @test any(t["stage"] == "slice_and_warp" for t in j_lr["timings"])
            verify_png_bytes(base64decode(split(j_lr["image_data_url"], ","; limit=2)[2]))
        finally
            close(srv_w)
        end
    end

    # =========================================================================
    # 10. Monochrome LinearRaw DNG (Leica Q3 43 Monochrom)
    # =========================================================================
    @testset "10. Monochrome LinearRaw DNG (Leica Q3 43 Monochrom)" begin
        if isfile(Q3_MONO_PATH)
            m_doc = parse_dng(Q3_MONO_PATH)
            @test m_doc.endian == :little
            @test m_doc.raw_ifd_path == "IFD0/SubIFD[0]"
            m_raw_ifd = find_ifd(m_doc, "IFD0/SubIFD[0]")
            @test m_raw_ifd !== nothing
            @test m_raw_ifd.role == :raw_mono

            # 100% non-overlapping span coverage
            @test !isempty(m_doc.spans)
            @test first(m_doc.spans).offset == 0
            @test last(m_doc.spans).offset + last(m_doc.spans).length == m_doc.file_size
            for i in 1:(length(m_doc.spans) - 1)
                @test m_doc.spans[i].offset + m_doc.spans[i].length == m_doc.spans[i + 1].offset
            end

            # Calibration: Monochrome LinearRaw detected, no fake Bayer CFA / matrices
            m_cal = extract_calibration(m_doc)
            @test m_cal.is_monochrome == true
            @test m_cal.photometric == 34892
            @test m_cal.samples_per_pixel == 1
            @test m_cal.cfa_string == "Mono"
            @test m_cal.color_matrix1 === nothing
            @test m_cal.color_matrix2 === nothing
            @test m_cal.wb_gains == (1.0, 1.0, 1.0)
            @test m_cal.camera_to_srgb == Matrix{Float64}(I, 3, 3)
            @test has_warp_opcode(m_doc)
            @test has_warp_opcode(m_cal)
            # Bayer samples remain non-monochrome
            @test !calibs["m240"].is_monochrome
            @test !calibs["mev1"].is_monochrome
            @test !calibs["q3"].is_monochrome

            # Embedded previews extract cleanly
            m_previews = extract_previews(m_doc)
            @test length(m_previews) >= 3
            @test any(p -> p.is_jpeg && p.is_full_size, m_previews)

            # Fast multithreaded monochrome raw decode
            m_raw = decode_raw(Q3_MONO_PATH)
            @test m_raw.is_monochrome == true
            @test m_raw.cfa_string == "Mono"
            @test m_raw.width == 9536 && m_raw.height == 6344
            @test extrema(m_raw.raw)[2] > 1000

            # Raw sensor analysis: single "Mono" channel covering 100% of pixels
            m_analysis = analyze_raw(m_raw, m_cal)
            @test m_analysis.is_monochrome == true
            @test m_analysis.cfa_string == "Mono"
            @test length(m_analysis.channels) == 1
            @test m_analysis.channels[1].name == "Mono"
            @test m_analysis.channels[1].count == m_raw.width * m_raw.height
            @test haskey(m_analysis.hist_linear, "Mono")
            @test haskey(m_analysis.hist_log, "Mono")

            # Pixel probe & raw viewport (including full-res warp)
            m_probe = probe_pixel(m_raw, m_cal, 100, 100)
            @test m_probe.cfa_label == "Mono"
            @test all(==("Mono"), m_probe.neighborhood_cfa)
            m_probe_w = probe_pixel(m_raw, m_cal, 100, 100; mode=:bayer_color, apply_warp=true)
            @test m_probe_w.x != 100 || m_probe_w.y != 100

            rv_mono = render_raw_view(m_raw, m_cal; mode=:bayer_color, out_w=320, apply_warp=false)
            @test rv_mono[:, :, 1] == rv_mono[:, :, 2] == rv_mono[:, :, 3]
            rv_mono_w = render_raw_view(m_raw, m_cal; mode=:raw_gray, out_w=320, apply_warp=true)
            @test rv_mono_w[:, :, 1] == rv_mono_w[:, :, 2] == rv_mono_w[:, :, 3]
            @test any(rv_mono .!= rv_mono_w)

            # Pipeline: never fails on any demosaic symbol or stage, always neutral R == G == B
            for st in (:raw_norm, :white_balance, :demosaic, :color_matrix, :final)
                res = run_pipeline(m_raw, m_cal, PipelineParams(stage=st, demosaic=:rcd, preview_max_dim=400))
                @test res.demosaic === :none
                @test res.image[:, :, 1] == res.image[:, :, 2] == res.image[:, :, 3]
                @test res.hist_r == res.hist_g == res.hist_b
            end
            for dm in (:none, :half, :bilinear, :malvar, :hamilton_adams, :rcd)
                res = run_pipeline(m_raw, m_cal, PipelineParams(stage=:final, demosaic=dm, preview_max_dim=300))
                @test res.demosaic === :none
                @test res.image[:, :, 1] == res.image[:, :, 2] == res.image[:, :, 3]
            end

            # Monochrome Fit + ROI lens warp
            mw_off = run_pipeline(m_raw, m_cal, PipelineParams(stage=:final, preview_max_dim=500, apply_warp=false))
            mw_on  = run_pipeline(m_raw, m_cal, PipelineParams(stage=:final, preview_max_dim=500, apply_warp=true))
            @test any(first(t) == "lens_warp" for t in mw_on.timings_ms)
            @test mw_on.image[:, :, 1] == mw_on.image[:, :, 2] == mw_on.image[:, :, 3]
            @test any(mw_off.image .!= mw_on.image)

            mroi_off = DngExplorer.render_pipeline_roi(m_raw, m_cal, PipelineParams(stage=:final, demosaic=:half, apply_warp=false), (120, 120, 128, 128))
            mroi_on  = DngExplorer.render_pipeline_roi(m_raw, m_cal, PipelineParams(stage=:final, demosaic=:half, apply_warp=true), (120, 120, 128, 128))
            @test size(mroi_off.image) == (128, 128, 3)
            @test size(mroi_on.image) == (128, 128, 3)
            @test mroi_off.image[:, :, 1] == mroi_off.image[:, :, 2] == mroi_off.image[:, :, 3]
            @test mroi_on.image[:, :, 1] == mroi_on.image[:, :, 2] == mroi_on.image[:, :, 3]
            @test any(mroi_off.image .!= mroi_on.image)

            # LibRaw 1-channel monochrome reference succeeds and returns neutral RGB
            m_lr_ref = render_libraw_reference(Q3_MONO_PATH; output_bps=8)
            @test size(m_lr_ref) == (6344, 9536, 3)
            @test m_lr_ref[:, :, 1] == m_lr_ref[:, :, 2] == m_lr_ref[:, :, 3]

            # Full-resolution stride-1 monochrome noise analysis
            m_noise = analyze_noise(m_raw, m_cal)
            @test m_noise["is_monochrome"] == true
            @test m_noise["cfa_string"] == "Mono"
            @test length(m_noise["channels"]) == 1
            @test m_noise["channels"][1]["name"] == "Mono"
            @test m_noise["channels"][1]["read_noise_dn"] > 0
            @test m_noise["channels"][1]["dynamic_range_ev"] > 5
            @test m_noise["green_balance"] === nothing
            m_nmap = render_noise_map(m_raw, m_cal; metric=:sigma, out_w=256)
            @test size(m_nmap, 2) == 256 && size(m_nmap, 3) == 3
            m_patch = analyze_noise_patch(m_raw, m_cal, 2000, 2000; size_px=64)
            @test m_patch["is_monochrome"] == true
            @test length(m_patch["channels"]) == 1
            @test m_patch["channels"][1]["name"] == "Mono"

            # HTTP API endpoints for monochrome DNG
            srv_m = DngExplorer.serve(; dir=SAMPLE_DIR, host="127.0.0.1", port=0, async=true)
            try
                pm = get_server_port(srv_m)
                bm = "http://127.0.0.1:$pm"
                mf = "q3-43-mono/M1000031.DNG"

                r_st = HTTP.get("$bm/api/dng/structure?file=$mf")
                @test r_st.status == 200
                j_st = JSON.parse(String(r_st.body))
                @test j_st["summary"]["is_monochrome"] == true
                @test j_st["summary"]["cfa_pattern"] == "Mono"

                r_cal = HTTP.get("$bm/api/dng/calibration?file=$mf")
                @test r_cal.status == 200
                j_cal = JSON.parse(String(r_cal.body))
                @test j_cal["is_monochrome"] == true
                @test j_cal["estimated_cct"] === nothing

                r_rs = HTTP.get("$bm/api/dng/raw/stats?file=$mf")
                @test r_rs.status == 200
                j_rs = JSON.parse(String(r_rs.body))
                @test j_rs["is_monochrome"] == true
                @test length(j_rs["channels"]) == 1

                r_pr = HTTP.post(
                    "$bm/api/dng/pipeline/render",
                    ["Content-Type" => "application/json"],
                    JSON.json(Dict(
                        "file" => mf,
                        "engine" => "julia",
                        "stage" => "final",
                        "demosaic" => "none",
                        "apply_warp" => true,
                        "preview_max_dim" => 512,
                    )),
                )
                @test r_pr.status == 200
                j_pr = JSON.parse(String(r_pr.body))
                @test j_pr["is_monochrome"] == true
                @test j_pr["demosaic"] == "none"
                verify_png_bytes(base64decode(split(j_pr["image_data_url"], ","; limit=2)[2]))

                r_lr = HTTP.post(
                    "$bm/api/dng/pipeline/render",
                    ["Content-Type" => "application/json"],
                    JSON.json(Dict(
                        "file" => mf,
                        "engine" => "libraw",
                        "stage" => "final",
                        "apply_warp" => true,
                        "preview_max_dim" => 512,
                    )),
                )
                @test r_lr.status == 200
                verify_png_bytes(base64decode(split(JSON.parse(String(r_lr.body))["image_data_url"], ","; limit=2)[2]))

                r_ns = HTTP.get("$bm/api/dng/raw/noise?file=$mf")
                @test r_ns.status == 200
                j_ns = JSON.parse(String(r_ns.body))
                @test j_ns["is_monochrome"] == true
                @test j_ns["green_balance"] === nothing
            finally
                close(srv_m)
            end
        end
    end

    # =========================================================================
    # 11. C2PA Content Credentials (Leica M EV1 & Leica Q3 43 Monochrom)
    # =========================================================================
    @testset "11. C2PA Content Credentials" begin
        # Non-C2PA samples
        @test !has_c2pa(docs["m240"])
        @test !has_c2pa(docs["q3"])
        @test extract_c2pa(docs["m240"])["present"] == false
        @test extract_c2pa_thumbnail(docs["m240"]) === nothing

        # Leica M EV1 has full C2PA Content Credentials
        @test has_c2pa(docs["mev1"])
        @test any(sp -> sp.category === :c2pa, docs["mev1"].spans)
        c2pa_mev1 = extract_c2pa(docs["mev1"]; verify=true)
        @test c2pa_mev1["present"] == true
        @test c2pa_mev1["ifd_path"] == "IFD0"
        @test c2pa_mev1["tag_id"] == "0xCD41"
        @test c2pa_mev1["byte_length"] == 75776
        @test occursin("M EV1", c2pa_mev1["claim"]["generator"])
        @test c2pa_mev1["verification"]["verified_locally"] == true
        @test c2pa_mev1["verification"]["data_hash_ok"] == true
        @test c2pa_mev1["verification"]["assertions_ok"] == true
        @test c2pa_mev1["verification"]["assertions_verified"] == 4
        @test c2pa_mev1["verification"]["signature_ok"] == true
        @test c2pa_mev1["verification"]["cert_chain_ok"] == true
        @test length(c2pa_mev1["certificates"]) == 2
        @test c2pa_mev1["certificates"][1]["subject_fields"]["CN"] == "LEICA M EV1"
        @test c2pa_mev1["certificates"][1]["subject_fields"]["serialNumber"] == "6121259"
        @test !isempty(c2pa_mev1["boxes"])

        thumb_mev1 = extract_c2pa_thumbnail(docs["mev1"])
        @test thumb_mev1 !== nothing
        @test thumb_mev1[2] == "image/jpeg"
        @test length(thumb_mev1[1]) > 10000
        @test thumb_mev1[1][1:2] == UInt8[0xff, 0xd8]

        # Leica Q3 43 Monochrom C2PA + tamper detection
        if isfile(Q3_MONO_PATH)
            m_doc = parse_dng(Q3_MONO_PATH)
            @test has_c2pa(m_doc)
            @test any(sp -> sp.category === :c2pa, m_doc.spans)
            c2pa_mono = extract_c2pa(m_doc; verify=true)
            @test c2pa_mono["present"] == true
            @test c2pa_mono["byte_length"] == 113152
            @test occursin("LEICA Q3 43 MONO", c2pa_mono["claim"]["generator"])
            @test c2pa_mono["verification"]["verified_locally"] == true
            @test c2pa_mono["verification"]["data_hash_ok"] == true
            @test c2pa_mono["verification"]["assertions_ok"] == true
            @test c2pa_mono["verification"]["assertions_verified"] == 4
            @test c2pa_mono["verification"]["signature_ok"] == true
            @test c2pa_mono["verification"]["cert_chain_ok"] == true
            @test length(c2pa_mono["certificates"]) == 2
            @test c2pa_mono["certificates"][1]["subject_fields"]["CN"] == "LEICA Q3 43 MONO"
            @test c2pa_mono["certificates"][1]["subject_fields"]["serialNumber"] == "6246531"
            @test length(c2pa_mono["data_hash"]["exclusions"]) == 5

            thumb_mono = extract_c2pa_thumbnail(m_doc)
            @test thumb_mono !== nothing
            @test thumb_mono[2] == "image/jpeg"
            @test thumb_mono[1][1:2] == UInt8[0xff, 0xd8]
        end

        # Tamper detection: flipping 1 pixel byte in a copy must fail c2pa.hash.data
        mktempdir() do td
            tampered_path = joinpath(td, "tampered_mev1.DNG")
            cp(MEV1_PATH, tampered_path)
            open(tampered_path, "r+") do io
                seek(io, 100_000) # inside raw pixel data, outside all exclusions
                b = read(io, UInt8)
                seek(io, 100_000)
                write(io, b ⊻ 0x01)
            end
            t_doc = parse_dng(tampered_path)
            t_c2pa = extract_c2pa(t_doc; verify=true)
            @test t_c2pa["present"] == true
            @test t_c2pa["verification"]["data_hash_ok"] == false
            @test t_c2pa["verification"]["verified_locally"] == false
            # Signature over the unmodified claim still verifies, proving tamper is isolated to file bytes
            @test t_c2pa["verification"]["signature_ok"] == true
        end

        # HTTP API endpoints for C2PA
        srv_c = DngExplorer.serve(; dir=SAMPLE_DIR, host="127.0.0.1", port=0, async=true)
        try
            pc = get_server_port(srv_c)
            bc = "http://127.0.0.1:$pc"

            r_st = HTTP.get("$bc/api/dng/structure?file=mev1/L1000291.DNG")
            @test r_st.status == 200
            @test JSON.parse(String(r_st.body))["summary"]["has_c2pa"] == true

            r_c2 = HTTP.get("$bc/api/dng/c2pa?file=mev1/L1000291.DNG")
            @test r_c2.status == 200
            j_c2 = JSON.parse(String(r_c2.body))
            @test j_c2["present"] == true
            @test j_c2["verification"]["verified_locally"] == true
            @test j_c2["thumbnail_url"] !== nothing

            r_th = HTTP.get("$bc/api/dng/c2pa/thumbnail?file=mev1/L1000291.DNG")
            @test r_th.status == 200
            @test r_th.body[1:2] == UInt8[0xff, 0xd8]

            r_no = HTTP.get("$bc/api/dng/c2pa?file=m240/L1002699.DNG")
            @test r_no.status == 200
            @test JSON.parse(String(r_no.body))["present"] == false

            r_no_th = HTTP.get("$bc/api/dng/c2pa/thumbnail?file=m240/L1002699.DNG"; status_exception=false)
            @test r_no_th.status == 404
        finally
            close(srv_c)
        end
    end

end
