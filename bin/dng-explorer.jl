#!/usr/bin/env julia

using DngExplorer
using Printf

const USAGE = """
DngExplorer.jl — Adobe Digital Negative (DNG) Inspector, Analyzer & Converter

Usage:
  julia --project=. bin/dng-explorer.jl <command> [options]

Commands:
  serve   [--port 8080] [--host 127.0.0.1] [--dir .] [--allow-remote]
          Start the local Web Explorer UI and HTTP JSON/Binary API server.
          Binds loopback hosts (127.0.0.1 / localhost / ::1) by default; use
          --allow-remote to explicitly permit binding a non-loopback address
          (exposes unauthenticated local .DNG read APIs—including outside --dir—
          and export APIs within --dir to the network).

  inspect <file.DNG> [--no-raw]
          Print a detailed structural, calibration, opcode, and raw sensor report.

  convert <file.DNG> -o <out_path> [options]
          Convert a DNG file to TIFF, PNG, or JPEG using the pure-Julia or LibRaw engine.
          Options:
            -o, --output <path>        Output file path (.tiff, .tif, .png, .jpg, .jpeg)
            --demosaic <algo>          malvar (default) | rcd | hamilton_adams | bilinear | half | none
            --engine <name>            julia (default) | libraw
            --ev <float>               Exposure compensation in EV (default: 0.0)
            --tone <curve>             srgb (default) | linear | filmic | profile
            --colorspace <space>       srgb (default) | display_p3 | camera_raw
            --wb <mode>                as_shot (default) | none
            --bits <8|16>              Bit depth for PNG/TIFF (default: 16 for TIFF, 8 for PNG/JPEG)
            --quality <1..100>         JPEG quality (default: 92)
            --no-baseline-exposure     Disable DNG BaselineExposure offset
            --no-crop                  Disable DefaultCropOrigin/DefaultCropSize cropping
            --warp                     Apply embedded DNG lens warp opcode (WarpRectilinear / WarpFisheye)

  -h, --help
          Show this help message.

Examples:
  julia --project=. bin/dng-explorer.jl serve --port 8080 --dir .
  julia --project=. bin/dng-explorer.jl inspect sample-images/m240/L1002699.DNG
  julia --project=. bin/dng-explorer.jl convert sample-images/q3/Q1002754.DNG -o out.png --demosaic malvar --ev 0.3
"""

function _fmt_bytes(n::Integer)
    v = Float64(n)
    if v >= 1024^3
        return @sprintf("%.2f GB", v / 1024^3)
    elseif v >= 1024^2
        return @sprintf("%.2f MB", v / 1024^2)
    elseif v >= 1024
        return @sprintf("%.1f KB", v / 1024)
    else
        return "$(n) B"
    end
end

function _print_hr(title::AbstractString="")
    if isempty(title)
        println("─"^78)
    else
        pad = max(2, 74 - length(title))
        println("── $(title) " * "─"^pad)
    end
end

function _print_ifd_tree(node::IfdNode, indent::Int=0)
    prefix = "  "^indent
    @printf(
        "%s%-24s role=%-15s offset=0x%08X  len=%-8s  tags=%d\n",
        prefix,
        node.path,
        string(node.role),
        node.offset,
        _fmt_bytes(node.byte_length),
        length(node.tags),
    )
    for child in node.children
        _print_ifd_tree(child, indent + 1)
    end
end

function _print_matrix(title::AbstractString, m::Union{Matrix{Float64}, Nothing})
    m === nothing && return
    println("  $(title):")
    for r in 1:size(m, 1)
        @printf("    [ %8.4f  %8.4f  %8.4f ]\n", m[r, 1], m[r, 2], m[r, 3])
    end
end

function cmd_serve(args::Vector{String})
    port = 8080
    host = "127.0.0.1"
    dir = pwd()
    allow_remote = false

    i = 1
    while i <= length(args)
        a = args[i]
        if a in ("-h", "--help")
            println(USAGE)
            return 0
        elseif a == "--port" && i < length(args)
            i += 1
            port = parse(Int, args[i])
        elseif startswith(a, "--port=")
            port = parse(Int, split(a, "="; limit=2)[2])
        elseif a == "--host" && i < length(args)
            i += 1
            host = args[i]
        elseif startswith(a, "--host=")
            host = String(split(a, "="; limit=2)[2])
        elseif a == "--dir" && i < length(args)
            i += 1
            dir = args[i]
        elseif startswith(a, "--dir=")
            dir = String(split(a, "="; limit=2)[2])
        elseif a == "--allow-remote"
            allow_remote = true
        else
            println(stderr, "Unknown option for serve: $a")
            return 1
        end
        i += 1
    end

    Base.exit_on_sigint(false)
    try
        serve(; dir=dir, host=host, port=port, allow_remote=allow_remote, async=false)
    catch e
        if e isa InterruptException
            println("\nServer stopped.")
            flush(stdout)
            return 0
        elseif e isa ArgumentError
            println(stderr, "Error: ", e.msg)
            return 1
        end
        rethrow(e)
    end
    return 0
end

function cmd_inspect(args::Vector{String})
    file_path = nothing
    decode_raw_flag = true

    for a in args
        if a in ("-h", "--help")
            println(USAGE)
            return 0
        elseif a == "--no-raw"
            decode_raw_flag = false
        elseif startswith(a, "-")
            println(stderr, "Unknown option for inspect: $a")
            return 1
        elseif file_path === nothing
            file_path = a
        else
            println(stderr, "Unexpected positional argument: $a")
            return 1
        end
    end

    if file_path === nothing
        println(stderr, "Error: inspect requires a <file.DNG> path.")
        println(stderr, "Usage: julia --project=. bin/dng-explorer.jl inspect <file.DNG>")
        return 1
    end

    path = abspath(expanduser(file_path))
    if !isfile(path)
        println(stderr, "Error: File not found: $path")
        return 1
    end

    doc = parse_dng(path)
    calib = extract_calibration(doc)
    previews = extract_previews(doc)

    println()
    _print_hr("DngExplorer.jl — DNG Inspection Report")
    @printf("  File:          %s\n", doc.path)
    @printf("  Size:          %s (%d bytes)\n", _fmt_bytes(doc.file_size), doc.file_size)
    @printf("  Endianness:    %s (%s)   Magic: %d\n", doc.endian == :big ? "Big-Endian" : "Little-Endian", doc.endian == :big ? "MM" : "II", doc.magic)
    @printf("  Camera:        %s\n", calib.camera_model)
    @printf("  DNG Version:   %s   Profile: %s\n", calib.dng_version, something(calib.profile_name, "—"))
    sensor_label = calib.is_monochrome ? "Monochrome (LinearRaw, $(calib.samples_per_pixel) spp)" : calib.cfa_string
    @printf("  Raw IFD:       %s   Sensor: %s   Bits: %d\n", something(doc.raw_ifd_path, "—"), sensor_label, calib.bits_per_sample)
    @printf("  XMP Metadata:  %s\n", doc.xmp_xml === nothing ? "None" : "$(length(doc.xmp_xml)) chars")
    println()

    _print_hr("IFD Hierarchy")
    for node in doc.ifds
        _print_ifd_tree(node, 1)
    end
    println()

    _print_hr("Byte Layout Breakdown ($(length(doc.spans)) spans)")
    totals = Dict{Symbol, Int64}()
    for sp in doc.spans
        totals[sp.category] = get(totals, sp.category, Int64(0)) + sp.length
    end
    cat_order = (:header, :ifd, :tag_data, :xmp, :makernote, :opcode, :c2pa, :preview_data, :raw_data, :padding)
    for cat in cat_order
        n = get(totals, cat, Int64(0))
        pct = doc.file_size > 0 ? 100.0 * n / doc.file_size : 0.0
        bar_len = clamp(round(Int, pct / 2.5), 0, 40)
        bar = "█"^bar_len * "░"^(40 - bar_len)
        @printf("  %-14s %11s (%6.2f%%)  %s\n", string(cat), _fmt_bytes(n), pct, bar)
    end
    println()

    _print_hr("Embedded Previews ($(length(previews)))")
    if isempty(previews)
        println("  None")
    else
        for p in previews
            @printf(
                "  %-20s %4d×%-4d  %-10s  offset=0x%08X  %s%s\n",
                p.ifd_path,
                p.width,
                p.height,
                _fmt_bytes(p.byte_length),
                p.offset,
                p.is_jpeg ? "JPEG" : "RAW/RGB",
                p.is_full_size ? " [Full-Size]" : "",
            )
        end
    end
    println()

    _print_hr("Photometric & Color Calibration")
    bl = calib.black_level
    @printf("  BlackLevel:         [%.1f, %.1f; %.1f, %.1f]   WhiteLevel: %.1f\n", bl[1, 1], bl[1, 2], bl[2, 1], bl[2, 2], calib.white_level)
    if calib.active_area !== nothing
        @printf("  ActiveArea:         %s\n", string(calib.active_area))
    end
    if calib.default_crop_size !== nothing
        @printf("  DefaultCrop:        origin=(%.1f, %.1f)  size=(%.1f × %.1f)\n",
            calib.default_crop_origin[1], calib.default_crop_origin[2],
            calib.default_crop_size[1], calib.default_crop_size[2])
    end
    if calib.is_monochrome
        @printf("  Sensor Type:        Monochrome (Photometric=%d, SamplesPerPixel=%d — no Bayer CFA or ColorMatrix)\n",
            calib.photometric, calib.samples_per_pixel)
        @printf("  BaselineExposure:   %+.2f EV\n", calib.baseline_exposure)
    else
        @printf("  Illuminants:        1=%s (%.0f K)  |  2=%s (%.0f K)  |  interp=%.3f\n",
            calib.illuminant1_name, calib.illuminant1_cct,
            calib.illuminant2_name, calib.illuminant2_cct,
            calib.interp_weight)
        @printf("  AsShotNeutral:      (%.4f, %.4f, %.4f)\n", calib.as_shot_neutral...)
        @printf("  WB Gains (R,G,B):   (%.4f, %.4f, %.4f)\n", calib.wb_gains...)
        @printf("  Estimated WB:       %.0f K   Tint: %+.4f   BaselineExposure: %+.2f EV\n",
            calib.estimated_cct, calib.estimated_tint, calib.baseline_exposure)
        _print_matrix("Camera -> Linear sRGB", calib.camera_to_srgb)
    end
    println()

    total_opcodes = sum(length(v) for v in values(doc.opcodes); init=0)
    _print_hr("DNG Opcodes ($total_opcodes total)")
    if total_opcodes == 0
        println("  None")
    else
        for key in ("OpcodeList1", "OpcodeList2", "OpcodeList3")
            ops = get(doc.opcodes, key, Dict{String, Any}[])
            isempty(ops) && continue
            println("  $key ($(length(ops))):")
            for op in ops
                @printf(
                    "    - #%s %-22s ver=%-8s flags=%s  param_bytes=%s\n",
                    string(get(op, "id", "?")),
                    string(get(op, "name", "Unknown")),
                    string(get(op, "version", "?")),
                    string(get(op, "flags", "?")),
                    string(get(op, "param_bytes", "?")),
                )
            end
        end
    end
    println()

    if has_c2pa(doc)
        c2pa = extract_c2pa(doc; verify=true)
        ver = c2pa["verification"]
        clm = c2pa["claim"]
        sig = c2pa["signature"]
        dh = c2pa["data_hash"]
        _print_hr("C2PA Content Credentials (Tag 0xCD41)")
        @printf("  Status (local):     %s  (%.1f ms)\n", ver["verified_locally"] ? "VERIFIED OK" : "FAILED / INCOMPLETE", c2pa["parse_ms"])
        @printf("  JUMBF Store:        %s @ 0x%08X  (%s, %d manifest(s))\n", c2pa["ifd_path"], c2pa["offset"], _fmt_bytes(c2pa["byte_length"]), c2pa["manifest_count"])
        @printf("  Claim Generator:    %s\n", clm["generator"])
        @printf("  Assertion Hashes:   %s (%d/%d matched)\n", ver["assertions_ok"] ? "OK" : "FAIL", ver["assertions_verified"], ver["assertions_total"])
        if dh !== nothing
            @printf("  File Data Hash:     %s (%s, %d exclusions)\n", ver["data_hash_ok"] ? "OK" : "FAIL", dh["alg"], length(dh["exclusions"]))
        end
        @printf("  COSE Signature:     %s (%s — %s)\n", ver["signature_ok"] ? "OK" : "FAIL", sig["alg_name"], sig["message"])
        @printf("  Cert Chain:         %s (%s)\n", ver["cert_chain_ok"] ? "OK" : "FAIL", ver["cert_chain_message"])
        for cert in c2pa["certificates"]
            @printf("    - [%d] %s\n        Subject: %s\n        Issuer:  %s\n        Valid:   %s -> %s\n",
                cert["index"], cert["role"], cert["subject"], cert["issuer"], cert["not_before"], cert["not_after"])
        end
        println()
    end

    if decode_raw_flag
        _print_hr("Raw Sensor Statistics (LibRaw_jll)")
        raw = decode_raw(path)
        analysis = analyze_raw(raw, calib)
        @printf("  Sensor Dimensions:  %d × %d (raw buffer: %d × %d)  CFA: %s  Decode: %.1f ms\n",
            raw.width, raw.height, raw.raw_width, raw.raw_height, raw.cfa_string, raw.decode_ms)
        println()
        println("  Ch    Min     Max       Mean      Std        p1       p50       p99    ≤Black%   Clipped%")
        println("  " * "─"^89)
        for ch in analysis.channels
            @printf(
                "  %-4s %6d  %6d  %8.1f  %7.1f  %8.1f  %8.1f  %8.1f  %7.3f%%  %7.3f%%\n",
                ch.name,
                ch.min_val,
                ch.max_val,
                ch.mean_val,
                ch.std_val,
                ch.p1,
                ch.p50,
                ch.p99,
                ch.below_black_pct,
                ch.clipped_pct,
            )
        end
        println()
    end

    return 0
end

function cmd_convert(args::Vector{String})
    file_path = nothing
    out_path = nothing
    demosaic = :malvar
    engine = :julia
    ev = 0.0f0
    tone = :srgb
    colorspace = :srgb
    wb_mode = :as_shot
    bits = nothing
    quality = 92
    apply_baseline = true
    apply_crop = true
    apply_warp = false

    i = 1
    while i <= length(args)
        a = args[i]
        if a in ("-h", "--help")
            println(USAGE)
            return 0
        elseif a in ("-o", "--output") && i < length(args)
            i += 1
            out_path = args[i]
        elseif startswith(a, "--output=")
            out_path = String(split(a, "="; limit=2)[2])
        elseif a == "--demosaic" && i < length(args)
            i += 1
            demosaic = Symbol(lowercase(args[i]))
        elseif startswith(a, "--demosaic=")
            demosaic = Symbol(lowercase(split(a, "="; limit=2)[2]))
        elseif a == "--engine" && i < length(args)
            i += 1
            engine = Symbol(lowercase(args[i]))
        elseif startswith(a, "--engine=")
            engine = Symbol(lowercase(split(a, "="; limit=2)[2]))
        elseif a == "--ev" && i < length(args)
            i += 1
            ev = parse(Float32, args[i])
        elseif startswith(a, "--ev=")
            ev = parse(Float32, split(a, "="; limit=2)[2])
        elseif a == "--tone" && i < length(args)
            i += 1
            tone = Symbol(lowercase(args[i]))
        elseif startswith(a, "--tone=")
            tone = Symbol(lowercase(split(a, "="; limit=2)[2]))
        elseif a == "--colorspace" && i < length(args)
            i += 1
            colorspace = Symbol(lowercase(args[i]))
        elseif startswith(a, "--colorspace=")
            colorspace = Symbol(lowercase(split(a, "="; limit=2)[2]))
        elseif a == "--wb" && i < length(args)
            i += 1
            wb_mode = Symbol(lowercase(args[i]))
        elseif startswith(a, "--wb=")
            wb_mode = Symbol(lowercase(split(a, "="; limit=2)[2]))
        elseif a == "--bits" && i < length(args)
            i += 1
            bits = parse(Int, args[i])
        elseif startswith(a, "--bits=")
            bits = parse(Int, split(a, "="; limit=2)[2])
        elseif a == "--quality" && i < length(args)
            i += 1
            quality = clamp(parse(Int, args[i]), 1, 100)
        elseif startswith(a, "--quality=")
            quality = clamp(parse(Int, split(a, "="; limit=2)[2]), 1, 100)
        elseif a == "--no-baseline-exposure"
            apply_baseline = false
        elseif a == "--no-crop"
            apply_crop = false
        elseif a == "--warp"
            apply_warp = true
        elseif startswith(a, "-")
            println(stderr, "Unknown option for convert: $a")
            return 1
        elseif file_path === nothing
            file_path = a
        else
            println(stderr, "Unexpected positional argument: $a")
            return 1
        end
        i += 1
    end

    if file_path === nothing
        println(stderr, "Error: convert requires a <file.DNG> path.")
        println(stderr, "Usage: julia --project=. bin/dng-explorer.jl convert <file.DNG> -o <out_path> [options]")
        return 1
    end

    in_path = abspath(expanduser(file_path))
    if !isfile(in_path)
        println(stderr, "Error: Input file not found: $in_path")
        return 1
    end

    if !(demosaic in (:none, :malvar, :rcd, :hamilton_adams, :bilinear, :half))
        println(stderr, "Error: --demosaic must be one of: malvar, rcd, hamilton_adams, bilinear, half, none")
        return 1
    end
    if !(engine in (:julia, :libraw))
        println(stderr, "Error: --engine must be one of: julia, libraw")
        return 1
    end
    if !(tone in (:srgb, :linear, :filmic, :profile))
        println(stderr, "Error: --tone must be one of: srgb, linear, filmic, profile")
        return 1
    end
    if !(colorspace in (:srgb, :display_p3, :camera_raw))
        println(stderr, "Error: --colorspace must be one of: srgb, display_p3, camera_raw")
        return 1
    end

    if out_path === nothing
        stem = first(splitext(basename(in_path)))
        out_path = "$(stem)_$(engine)_$(demosaic).png"
    end
    out_abs = abspath(expanduser(out_path))
    mkpath(dirname(out_abs))

    ext = lowercase(splitext(out_abs)[2])
    bit_depth = if bits !== nothing
        bits
    elseif ext in (".tif", ".tiff")
        16
    else
        8
    end
    if !(bit_depth in (8, 16))
        println(stderr, "Error: --bits must be 8 or 16")
        return 1
    end

    params = PipelineParams(
        stage = :final,
        demosaic = demosaic,
        wb_mode = wb_mode,
        exposure_ev = ev,
        apply_baseline_exposure = apply_baseline,
        color_space = colorspace,
        tone_curve = tone,
        apply_crop = apply_crop,
        apply_warp = apply_warp,
        preview_max_dim = 0,
    )

    println("Converting $(basename(in_path)) -> $(out_abs)")
    @printf("  engine=%s  demosaic=%s  ev=%+.2f  tone=%s  colorspace=%s  bits=%d\n",
        engine, demosaic, ev, tone, colorspace, bit_depth)

    t0 = time_ns()
    res = convert_dng(in_path; params=params, engine=engine, output_bps=bit_depth)
    saved = export_image(res.image, out_abs; format=:auto, bit_depth=bit_depth, jpeg_quality=quality)
    total_ms = (time_ns() - t0) / 1.0e6

    for (stage_name, ms) in res.timings_ms
        @printf("    %-18s %8.1f ms\n", stage_name, ms)
    end
    @printf("  Saved %s (%d×%d, %s) in %.1f ms\n", saved, res.width, res.height, _fmt_bytes(filesize(saved)), total_ms)
    return 0
end

function main(args::Vector{String})
    if isempty(args) || args[1] in ("-h", "--help", "help")
        println(USAGE)
        return 0
    end

    cmd = lowercase(args[1])
    rest = args[2:end]
    if cmd == "serve"
        return cmd_serve(rest)
    elseif cmd == "inspect"
        return cmd_inspect(rest)
    elseif cmd == "convert"
        return cmd_convert(rest)
    else
        println(stderr, "Unknown command: $(args[1])\n")
        println(stderr, USAGE)
        return 1
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(main(ARGS))
end
