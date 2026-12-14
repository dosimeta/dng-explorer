# Pure-Julia byte-level TIFF/DNG binary parser (Little-Endian `II` & Big-Endian `MM`),
# recursive IFD/SubIFD/ExifIFD/GPSIFD/MakerNote traversal, XMP & OpcodeList1/2/3 decoding,
# complete 100% non-overlapping ByteSpan construction, and hex/ASCII slice reader.

# ---------------------------------------------------------------------------
# Endian-Safe Primitive Readers (0-based byte offsets into Vector{UInt8})
# ---------------------------------------------------------------------------
@inline function _read_u8(buf::AbstractVector{UInt8}, off::Int64)::UInt8
    return @inbounds buf[off + 1]
end

@inline function _read_i8(buf::AbstractVector{UInt8}, off::Int64)::Int8
    return reinterpret(Int8, @inbounds buf[off + 1])
end

@inline function _read_u16(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::UInt16
    b1 = UInt16(@inbounds buf[off + 1])
    b2 = UInt16(@inbounds buf[off + 2])
    return be ? ((b1 << 8) | b2) : ((b2 << 8) | b1)
end

@inline function _read_i16(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::Int16
    return reinterpret(Int16, _read_u16(buf, off, be))
end

@inline function _read_u32(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::UInt32
    b1 = UInt32(@inbounds buf[off + 1])
    b2 = UInt32(@inbounds buf[off + 2])
    b3 = UInt32(@inbounds buf[off + 3])
    b4 = UInt32(@inbounds buf[off + 4])
    return be ? ((b1 << 24) | (b2 << 16) | (b3 << 8) | b4) :
                ((b4 << 24) | (b3 << 16) | (b2 << 8) | b1)
end

@inline function _read_i32(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::Int32
    return reinterpret(Int32, _read_u32(buf, off, be))
end

@inline function _read_u64(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::UInt64
    hi = UInt64(_read_u32(buf, off, be))
    lo = UInt64(_read_u32(buf, off + 4, be))
    return be ? ((hi << 32) | lo) : ((lo << 32) | hi)
end

@inline function _read_f32(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::Float32
    return reinterpret(Float32, _read_u32(buf, off, be))
end

@inline function _read_f64(buf::AbstractVector{UInt8}, off::Int64, be::Bool)::Float64
    return reinterpret(Float64, _read_u64(buf, off, be))
end

# ---------------------------------------------------------------------------
# Tag Value Unpacking (properly handles BE left-justified inline SHORT/BYTE!)
# ---------------------------------------------------------------------------
function _read_tag_value(
    buf::AbstractVector{UInt8},
    file_size::Int64,
    tag_id::UInt16,
    type_id::UInt16,
    count::UInt32,
    val_off::Int64,
    byte_length::Int64,
    be::Bool,
)
    if count == 0 || val_off < 0 || val_off + byte_length > file_size
        return nothing
    end

    # Keep essential large tags in memory; summarize huge opaque binary blobs
    keep_large = tag_id in (
        0x02bc, # XMP
        0x0111, 0x0117, 0x0144, 0x0145, # Strip/Tile offsets & byte counts
        0xc618, # LinearizationTable
        0xc6fc, # ProfileToneCurve
        0xc740, 0xc741, 0xc74e, # OpcodeList1/2/3
        0x927c, # MakerNote
    )

    if !keep_large && byte_length > 65536 && type_id in (0x0001, 0x0006, 0x0007)
        return "<$(byte_length) bytes>"
    end

    n = Int(count)

    if type_id == 0x0002 # ASCII
        raw_bytes = copy(@view buf[(val_off + 1):(val_off + byte_length)])
        # Strip trailing NULs
        last_nz = length(raw_bytes)
        while last_nz > 0 && raw_bytes[last_nz] == 0x00
            last_nz -= 1
        end
        return String(raw_bytes[1:last_nz])
    elseif type_id == 0x0001 || type_id == 0x0007 # BYTE / UNDEFINED
        if n == 1 && type_id == 0x0001
            return _read_u8(buf, val_off)
        else
            return copy(@view buf[(val_off + 1):(val_off + byte_length)])
        end
    elseif type_id == 0x0006 # SBYTE
        if n == 1
            return _read_i8(buf, val_off)
        else
            v = Vector{Int8}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_i8(buf, val_off + i)
            end
            return v
        end
    elseif type_id == 0x0003 # SHORT
        if n == 1
            return _read_u16(buf, val_off, be)
        else
            v = Vector{UInt16}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_u16(buf, val_off + 2 * i, be)
            end
            return v
        end
    elseif type_id == 0x0008 # SSHORT
        if n == 1
            return _read_i16(buf, val_off, be)
        else
            v = Vector{Int16}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_i16(buf, val_off + 2 * i, be)
            end
            return v
        end
    elseif type_id == 0x0004 || type_id == 0x000d # LONG / IFD
        if n == 1
            return _read_u32(buf, val_off, be)
        else
            v = Vector{UInt32}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_u32(buf, val_off + 4 * i, be)
            end
            return v
        end
    elseif type_id == 0x0009 # SLONG
        if n == 1
            return _read_i32(buf, val_off, be)
        else
            v = Vector{Int32}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_i32(buf, val_off + 4 * i, be)
            end
            return v
        end
    elseif type_id == 0x0005 # RATIONAL
        if n == 1
            num = _read_u32(buf, val_off, be)
            den = _read_u32(buf, val_off + 4, be)
            return den == 0 ? 0.0 : Float64(num) / Float64(den)
        else
            v = Vector{Float64}(undef, n)
            @inbounds for i in 0:(n - 1)
                num = _read_u32(buf, val_off + 8 * i, be)
                den = _read_u32(buf, val_off + 8 * i + 4, be)
                v[i + 1] = den == 0 ? 0.0 : Float64(num) / Float64(den)
            end
            return v
        end
    elseif type_id == 0x000a # SRATIONAL
        if n == 1
            num = _read_i32(buf, val_off, be)
            den = _read_i32(buf, val_off + 4, be)
            return den == 0 ? 0.0 : Float64(num) / Float64(den)
        else
            v = Vector{Float64}(undef, n)
            @inbounds for i in 0:(n - 1)
                num = _read_i32(buf, val_off + 8 * i, be)
                den = _read_i32(buf, val_off + 8 * i + 4, be)
                v[i + 1] = den == 0 ? 0.0 : Float64(num) / Float64(den)
            end
            return v
        end
    elseif type_id == 0x000b # FLOAT
        if n == 1
            return Float64(_read_f32(buf, val_off, be))
        else
            v = Vector{Float64}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = Float64(_read_f32(buf, val_off + 4 * i, be))
            end
            return v
        end
    elseif type_id == 0x000c # DOUBLE
        if n == 1
            return _read_f64(buf, val_off, be)
        else
            v = Vector{Float64}(undef, n)
            @inbounds for i in 0:(n - 1)
                v[i + 1] = _read_f64(buf, val_off + 8 * i, be)
            end
            return v
        end
    else
        return copy(@view buf[(val_off + 1):(val_off + min(byte_length, Int64(256)))])
    end
end

# ---------------------------------------------------------------------------
# DNG OpcodeList Binary Decoder (Always Big-Endian per DNG Spec Ch. 7)
# ---------------------------------------------------------------------------
function _decode_opcode_params(id::UInt32, data::AbstractVector{UInt8})::Dict{String, Any}
    params = Dict{String, Any}()
    len = Int64(length(data))
    be = true

    try
        if id == 1 && len >= 20 # WarpRectilinear
            num_planes = Int(_read_u32(data, Int64(0), be))
            params["num_planes"] = num_planes
            off = Int64(4)
            planes = Vector{Dict{String, Any}}()
            for p in 1:num_planes
                if off + 48 <= len
                    kr = [_read_f64(data, off + 8 * i, be) for i in 0:3]
                    kt = [_read_f64(data, off + 32 + 8 * i, be) for i in 0:1]
                    push!(planes, Dict{String, Any}(
                        "plane" => p - 1,
                        "kr" => kr,
                        "kt" => kt,
                    ))
                    off += 48
                end
            end
            params["planes"] = planes
            if off + 16 <= len
                params["center"] = [_read_f64(data, off, be), _read_f64(data, off + 8, be)]
            end
        elseif id == 2 && len >= 20 # WarpFisheye
            num_planes = Int(_read_u32(data, Int64(0), be))
            params["num_planes"] = num_planes
            off = Int64(4)
            planes = Vector{Dict{String, Any}}()
            for p in 1:num_planes
                if off + 32 <= len
                    kr = [_read_f64(data, off + 8 * i, be) for i in 0:3]
                    push!(planes, Dict{String, Any}("plane" => p - 1, "kr" => kr))
                    off += 32
                end
            end
            params["planes"] = planes
            if off + 16 <= len
                params["center"] = [_read_f64(data, off, be), _read_f64(data, off + 8, be)]
            end
        elseif id == 3 && len >= 56 # FixVignetteRadial
            params["k"] = [_read_f64(data, Int64(8 * i), be) for i in 0:4]
            params["center"] = [_read_f64(data, Int64(40), be), _read_f64(data, Int64(48), be)]
        elseif id == 4 && len >= 8 # FixBadPixelsConstant
            params["constant"] = Int(_read_u32(data, Int64(0), be))
            params["bayer_phase"] = Int(_read_u32(data, Int64(4), be))
        elseif id == 5 && len >= 12 # FixBadPixelsList
            params["bayer_phase"] = Int(_read_u32(data, Int64(0), be))
            params["bad_point_count"] = Int(_read_u32(data, Int64(4), be))
            params["bad_rect_count"] = Int(_read_u32(data, Int64(8), be))
        elseif id == 6 && len >= 16 # TrimBounds
            params["top"] = Int(_read_u32(data, Int64(0), be))
            params["left"] = Int(_read_u32(data, Int64(4), be))
            params["bottom"] = Int(_read_u32(data, Int64(8), be))
            params["right"] = Int(_read_u32(data, Int64(12), be))
        elseif id == 7 && len >= 36 # MapTable
            params["area"] = [Int(_read_u32(data, Int64(4 * i), be)) for i in 0:3]
            params["plane"] = Int(_read_u32(data, Int64(16), be))
            params["planes"] = Int(_read_u32(data, Int64(20), be))
            params["row_pitch"] = Int(_read_u32(data, Int64(24), be))
            params["col_pitch"] = Int(_read_u32(data, Int64(28), be))
            params["table_size"] = Int(_read_u32(data, Int64(32), be))
        elseif id == 8 && len >= 36 # MapPolynomial
            params["area"] = [Int(_read_u32(data, Int64(4 * i), be)) for i in 0:3]
            params["plane"] = Int(_read_u32(data, Int64(16), be))
            params["planes"] = Int(_read_u32(data, Int64(20), be))
            params["row_pitch"] = Int(_read_u32(data, Int64(24), be))
            params["col_pitch"] = Int(_read_u32(data, Int64(28), be))
            deg = Int(_read_u32(data, Int64(32), be))
            params["degree"] = deg
            coeffs = Float64[]
            for i in 0:deg
                off = Int64(36 + 8 * i)
                off + 8 <= len && push!(coeffs, _read_f64(data, off, be))
            end
            params["coefficients"] = coeffs
        elseif id == 9 && len >= 76 # GainMap
            params["area"] = [Int(_read_u32(data, Int64(4 * i), be)) for i in 0:3]
            params["plane"] = Int(_read_u32(data, Int64(16), be))
            params["planes"] = Int(_read_u32(data, Int64(20), be))
            params["row_pitch"] = Int(_read_u32(data, Int64(24), be))
            params["col_pitch"] = Int(_read_u32(data, Int64(28), be))
            mp_v = Int(_read_u32(data, Int64(32), be))
            mp_h = Int(_read_u32(data, Int64(36), be))
            params["map_points_v"] = mp_v
            params["map_points_h"] = mp_h
            params["map_spacing_v"] = _read_f64(data, Int64(40), be)
            params["map_spacing_h"] = _read_f64(data, Int64(48), be)
            params["map_origin_v"] = _read_f64(data, Int64(56), be)
            params["map_origin_h"] = _read_f64(data, Int64(64), be)
            map_planes = Int(_read_u32(data, Int64(72), be))
            params["map_planes"] = map_planes
            n_gains = min(mp_v * mp_h * map_planes, Int((len - 76) ÷ 4))
            if n_gains > 0
                gmin = Inf
                gmax = -Inf
                gsum = 0.0
                for i in 0:(n_gains - 1)
                    g = Float64(_read_f32(data, Int64(76 + 4 * i), be))
                    g < gmin && (gmin = g)
                    g > gmax && (gmax = g)
                    gsum += g
                end
                params["gain_count"] = n_gains
                params["gain_min"] = gmin
                params["gain_max"] = gmax
                params["gain_mean"] = gsum / n_gains
            end
        elseif id in (10, 11, 12, 13) && len >= 36 # DeltaPerRow/Col, ScalePerRow/Col
            params["area"] = [Int(_read_u32(data, Int64(4 * i), be)) for i in 0:3]
            params["plane"] = Int(_read_u32(data, Int64(16), be))
            params["planes"] = Int(_read_u32(data, Int64(20), be))
            params["row_pitch"] = Int(_read_u32(data, Int64(24), be))
            params["col_pitch"] = Int(_read_u32(data, Int64(28), be))
            cnt = Int(_read_u32(data, Int64(32), be))
            params["count"] = cnt
            n_avail = min(cnt, Int((len - 36) ÷ 4))
            if n_avail > 0
                vals = [Float64(_read_f32(data, Int64(36 + 4 * i), be)) for i in 0:(n_avail - 1)]
                params["min"] = minimum(vals)
                params["max"] = maximum(vals)
                params["mean"] = sum(vals) / length(vals)
            end
        elseif id == 14 && len >= 20 # WarpRectilinear2
            num_planes = Int(_read_u32(data, Int64(0), be))
            params["num_planes"] = num_planes
            params["raw_byte_length"] = Int(len)
        else
            params["raw_byte_length"] = Int(len)
        end
    catch
        params["decode_error"] = true
        params["raw_byte_length"] = Int(len)
    end

    return params
end

function _parse_opcode_list(bytes::AbstractVector{UInt8})::Vector{Dict{String, Any}}
    result = Vector{Dict{String, Any}}()
    len = Int64(length(bytes))
    len < 4 && return result

    count = Int(_read_u32(bytes, Int64(0), true))
    off = Int64(4)
    for _ in 1:count
        if off + 16 > len
            break
        end
        op_id = _read_u32(bytes, off, true)
        v1 = Int(bytes[off + 5])
        v2 = Int(bytes[off + 6])
        v3 = Int(bytes[off + 7])
        v4 = Int(bytes[off + 8])
        flags = _read_u32(bytes, off + 8, true)
        param_bytes = Int64(_read_u32(bytes, off + 12, true))
        off += 16

        if param_bytes < 0 || off + param_bytes > len
            break
        end
        pdata = @view bytes[(off + 1):(off + param_bytes)]
        params = _decode_opcode_params(op_id, pdata)
        off += param_bytes

        push!(result, Dict{String, Any}(
            "id" => Int(op_id),
            "name" => opcode_name(op_id),
            "version" => "$(v1).$(v2).$(v3).$(v4)",
            "flags" => Int(flags),
            "optional" => (flags & 0x1) != 0,
            "preview_skip" => (flags & 0x2) != 0,
            "param_bytes" => Int(param_bytes),
            "params" => params,
        ))
    end
    return result
end

# ---------------------------------------------------------------------------
# Safe Leica / Embedded-IFD MakerNote Probing
# ---------------------------------------------------------------------------
function _validate_ifd_candidate(
    buf::AbstractVector{UInt8},
    file_size::Int64,
    ifd_off::Int64,
    mn_start::Int64,
    mn_end::Int64,
    be::Bool,
)::Union{Tuple{Int, Int64}, Nothing}
    if ifd_off < mn_start || ifd_off + 2 > mn_end || ifd_off + 2 > file_size
        return nothing
    end
    n = Int(_read_u16(buf, ifd_off, be))
    if n < 1 || n > 256
        return nothing
    end
    if ifd_off + 2 + 12 * n > min(mn_end + 4, file_size)
        return nothing
    end

    valid_types = 0
    ext_total = 0
    fit_tiff_base = 0
    fit_mn_base = 0
    fit_ifd_base = 0

    for i in 0:(n - 1)
        eoff = ifd_off + 2 + 12 * i
        tid = _read_u16(buf, eoff + 2, be)
        cnt = _read_u32(buf, eoff + 4, be)
        if !(1 <= tid <= 13) || cnt > 10_000_000
            return nothing
        end
        valid_types += 1
        blen = Int64(cnt) * Int64(tiff_type_size(tid))
        if blen > 4
            ext_total += 1
            raw_off = Int64(_read_u32(buf, eoff + 8, be))
            if raw_off >= mn_start && raw_off + blen <= mn_end
                fit_tiff_base += 1
            end
            if mn_start + raw_off >= mn_start && mn_start + raw_off + blen <= mn_end
                fit_mn_base += 1
            end
            if ifd_off + raw_off >= mn_start && ifd_off + raw_off + blen <= mn_end
                fit_ifd_base += 1
            end
        end
    end

    valid_types == n || return nothing

    # Choose best offset base
    base_off = Int64(0)
    if ext_total > 0
        if fit_mn_base > fit_tiff_base && fit_mn_base >= fit_ifd_base
            base_off = mn_start
        elseif fit_ifd_base > fit_tiff_base && fit_ifd_base > fit_mn_base
            base_off = ifd_off
        elseif fit_tiff_base > 0
            base_off = Int64(0)
        else
            # Fallback: check if TIFF-base lands anywhere in file
            base_off = Int64(0)
        end
    end

    return (n, base_off)
end

function _try_parse_makernote(
    buf::AbstractVector{UInt8},
    file_size::Int64,
    mn_offset::Int64,
    mn_length::Int64,
    parent_be::Bool,
    parent_path::String,
)::Union{IfdNode, Nothing}
    mn_end = min(mn_offset + mn_length, file_size)
    if mn_offset < 0 || mn_length < 16 || mn_end > file_size
        return nothing
    end

    try
        # Candidate (ifd_offset, big_endian, forced_base_or_nothing)
        candidates = Tuple{Int64, Bool, Union{Int64, Nothing}}[]

        # 1. Check for "LEICA\0" header (8 bytes typical on M8/M9/M240/M10/M11/Q/Q2/Q3/SL)
        if mn_length >= 16 &&
           buf[mn_offset + 1] == UInt8('L') &&
           buf[mn_offset + 2] == UInt8('E') &&
           buf[mn_offset + 3] == UInt8('I') &&
           buf[mn_offset + 4] == UInt8('C') &&
           buf[mn_offset + 5] == UInt8('A') &&
           buf[mn_offset + 6] == 0x00
            # Check if an embedded TIFF header follows at +8
            if mn_length >= 20
                b8 = buf[mn_offset + 9]
                b9 = buf[mn_offset + 10]
                if (b8 == 0x49 && b9 == 0x49) || (b8 == 0x4d && b9 == 0x4d)
                    sub_be = (b8 == 0x4d)
                    if _read_u16(buf, mn_offset + 10, sub_be) == 0x002a
                        rel_ifd = Int64(_read_u32(buf, mn_offset + 12, sub_be))
                        push!(candidates, (mn_offset + 8 + rel_ifd, sub_be, mn_offset + 8))
                    end
                end
            end
            # Standard Leica 8-byte header followed directly by IFD
            push!(candidates, (mn_offset + 8, parent_be, nothing))
            push!(candidates, (mn_offset + 8, !parent_be, nothing))
        end

        # 2. Check for embedded TIFF header at +0, +8, +10, +12
        for hdr_shift in (Int64(0), Int64(8), Int64(10), Int64(12))
            if mn_offset + hdr_shift + 8 <= mn_end
                b0 = buf[mn_offset + hdr_shift + 1]
                b1 = buf[mn_offset + hdr_shift + 2]
                if (b0 == 0x49 && b1 == 0x49) || (b0 == 0x4d && b1 == 0x4d)
                    sub_be = (b0 == 0x4d)
                    if _read_u16(buf, mn_offset + hdr_shift + 2, sub_be) == 0x002a
                        rel_ifd = Int64(_read_u32(buf, mn_offset + hdr_shift + 4, sub_be))
                        push!(candidates, (mn_offset + hdr_shift + rel_ifd, sub_be, mn_offset + hdr_shift))
                    end
                end
            end
        end

        # 3. Direct IFD at mn_offset (some cameras omit header)
        push!(candidates, (mn_offset, parent_be, nothing))

        for (ifd_off, sub_be, forced_base) in candidates
            val = _validate_ifd_candidate(buf, file_size, ifd_off, mn_offset, mn_end, sub_be)
            if val !== nothing
                n, detected_base = val
                base_off = forced_base === nothing ? detected_base : forced_base
                tags = TagEntry[]
                for i in 0:(n - 1)
                    eoff = ifd_off + 2 + 12 * i
                    id = _read_u16(buf, eoff, sub_be)
                    type_id = _read_u16(buf, eoff + 2, sub_be)
                    cnt = _read_u32(buf, eoff + 4, sub_be)
                    tname = tiff_type_name(type_id)
                    tsize = tiff_type_size(type_id)
                    blen = Int64(cnt) * Int64(tsize)
                    if blen <= 4
                        voff = eoff + 8
                    else
                        raw_off = Int64(_read_u32(buf, eoff + 8, sub_be))
                        voff = base_off + raw_off
                        # Guard if a specific Leica tag uses absolute offset while others are relative (or vice versa)
                        if (voff < 0 || voff + blen > file_size) && (raw_off >= 0 && raw_off + blen <= file_size)
                            voff = raw_off
                        elseif (voff < 0 || voff + blen > file_size) && (mn_offset + raw_off >= 0 && mn_offset + raw_off + blen <= file_size)
                            voff = mn_offset + raw_off
                        end
                    end
                    raw_val = _read_tag_value(buf, file_size, id, type_id, cnt, voff, blen, sub_be)
                    disp = format_tag_value(id, :makernote, type_id, cnt, raw_val)
                    push!(tags, TagEntry(id, tag_name(id, :makernote), type_id, tname, cnt, eoff, voff, blen, raw_val, disp))
                end
                ifd_len = Int64(2 + 12 * n)
                if ifd_off + ifd_len + 4 <= mn_end
                    ifd_len += 4
                end
                return IfdNode("$(parent_path)/MakerNote", :makernote, ifd_off, ifd_len, tags, IfdNode[], Int64(0))
            end
        end
    catch
        return nothing
    end

    return nothing
end

# ---------------------------------------------------------------------------
# IFD Classification & Recursive Parser
# ---------------------------------------------------------------------------
struct _RawSpan
    priority::Int
    offset::Int64
    length::Int64
    category::Symbol
    label::String
    ifd_path::String
end

function _int_tag(tags::Vector{TagEntry}, id::UInt16, default::Int=0)::Int
    for t in tags
        if t.id == id
            if t.raw_value isa Integer
                return Int(t.raw_value)
            elseif t.raw_value isa AbstractVector{<:Integer} && !isempty(t.raw_value)
                return Int(t.raw_value[1])
            end
        end
    end
    return default
end

function _u64_vec_tag(tags::Vector{TagEntry}, id::UInt16)::Vector{Int64}
    for t in tags
        if t.id == id
            if t.raw_value isa Integer
                return [Int64(t.raw_value)]
            elseif t.raw_value isa AbstractVector{<:Integer}
                return Int64.(t.raw_value)
            end
        end
    end
    return Int64[]
end

function _classify_ifd_role(tags::Vector{TagEntry}, namespace::Symbol)::Symbol
    namespace === :exif && return :exif
    namespace === :gps && return :gps
    namespace === :makernote && return :makernote

    new_subfile = _int_tag(tags, 0x00fe, -1)
    photo = _int_tag(tags, 0x0106, -1)
    comp = _int_tag(tags, 0x0103, -1)
    width = _int_tag(tags, 0x0100, 0)
    height = _int_tag(tags, 0x0101, 0)

    has_image_data = !isempty(_u64_vec_tag(tags, 0x0111)) ||
                     !isempty(_u64_vec_tag(tags, 0x0144)) ||
                     !isempty(_u64_vec_tag(tags, 0x0201))

    samples_per_pixel = _int_tag(tags, 0x0115, 1)
    has_cfa_pattern = any(t -> t.id == 0x828e, tags)

    if (new_subfile == 0 || new_subfile == -1 || (new_subfile & 1) == 0)
        if photo == 32803
            return :raw_cfa
        elseif photo == 34892 || (photo == 1 && samples_per_pixel == 1 && !has_cfa_pattern && has_image_data)
            return (samples_per_pixel == 1 && !has_cfa_pattern) ? :raw_mono : :raw_cfa
        end
    end

    if has_image_data && (comp in (6, 7) || photo in (2, 6) || !isempty(_u64_vec_tag(tags, 0x0201)))
        if max(width, height) > 0 && max(width, height) <= 320
            return :thumbnail_jpeg
        else
            return :preview_jpeg
        end
    end

    return :other
end

function _add_merged_data_spans!(
    raw_spans::Vector{_RawSpan},
    offsets::Vector{Int64},
    counts::Vector{Int64},
    priority::Int,
    category::Symbol,
    label_prefix::String,
    ifd_path::String,
)
    n = min(length(offsets), length(counts))
    n == 0 && return
    pairs = Vector{Tuple{Int64, Int64}}()
    sizehint!(pairs, n)
    for i in 1:n
        o = offsets[i]
        c = counts[i]
        if o >= 0 && c > 0
            push!(pairs, (o, c))
        end
    end
    isempty(pairs) && return
    sort!(pairs, by=first)

    # Merge contiguous chunks
    cur_o, cur_c = pairs[1]
    chunk_count = 1
    for i in 2:length(pairs)
        o, c = pairs[i]
        if o == cur_o + cur_c
            cur_c += c
            chunk_count += 1
        else
            lbl = chunk_count == 1 ? label_prefix : "$(label_prefix) ($(chunk_count) chunks)"
            push!(raw_spans, _RawSpan(priority, cur_o, cur_c, category, lbl, ifd_path))
            cur_o, cur_c = o, c
            chunk_count = 1
        end
    end
    lbl = chunk_count == 1 ? label_prefix : "$(label_prefix) ($(chunk_count) chunks)"
    push!(raw_spans, _RawSpan(priority, cur_o, cur_c, category, lbl, ifd_path))
end

function _parse_ifd(
    buf::AbstractVector{UInt8},
    file_size::Int64,
    ifd_offset::Int64,
    be::Bool,
    path::String,
    namespace::Symbol,
    visited::Set{Int64},
    raw_spans::Vector{_RawSpan},
    xmp_ref::Ref{Union{String, Nothing}},
    opcodes::Dict{String, Vector{Dict{String, Any}}},
)::Union{IfdNode, Nothing}
    if ifd_offset <= 0 || ifd_offset + 2 > file_size || (ifd_offset in visited)
        return nothing
    end
    push!(visited, ifd_offset)

    num_entries = Int(_read_u16(buf, ifd_offset, be))
    ifd_table_len = Int64(2 + 12 * num_entries + 4)
    if ifd_offset + 2 + 12 * num_entries > file_size
        return nothing
    end
    has_next_ptr = (ifd_offset + ifd_table_len <= file_size)
    actual_ifd_len = has_next_ptr ? ifd_table_len : Int64(2 + 12 * num_entries)
    next_ifd_offset = has_next_ptr ? Int64(_read_u32(buf, ifd_offset + 2 + 12 * num_entries, be)) : Int64(0)

    push!(raw_spans, _RawSpan(90, ifd_offset, actual_ifd_len, :ifd, "$(path) Directory ($(num_entries) tags)", path))

    tags = TagEntry[]
    sizehint!(tags, num_entries)

    subifd_offsets = Int64[]
    exif_offset = Int64(0)
    gps_offset = Int64(0)
    makernote_info = nothing # (offset, length)

    for i in 0:(num_entries - 1)
        eoff = ifd_offset + 2 + 12 * i
        id = _read_u16(buf, eoff, be)
        type_id = _read_u16(buf, eoff + 2, be)
        cnt = _read_u32(buf, eoff + 4, be)
        tname = tiff_type_name(type_id)
        tsize = tiff_type_size(type_id)
        blen = Int64(cnt) * Int64(tsize)

        if blen <= 4
            voff = eoff + 8
            is_external = false
        else
            voff = Int64(_read_u32(buf, eoff + 8, be))
            is_external = true
        end

        raw_val = _read_tag_value(buf, file_size, id, type_id, cnt, voff, blen, be)
        t_label = tag_name(id, namespace)
        disp = format_tag_value(id, namespace, type_id, cnt, raw_val)
        push!(tags, TagEntry(id, t_label, type_id, tname, cnt, eoff, voff, blen, raw_val, disp))

        # Record external data span with semantic category
        if is_external && voff >= 0 && blen > 0 && voff + blen <= file_size
            if id == 0x02bc # XMP
                push!(raw_spans, _RawSpan(85, voff, blen, :xmp, "XMP Metadata XML", path))
            elseif id == 0x927c # MakerNote
                push!(raw_spans, _RawSpan(80, voff, blen, :makernote, "MakerNote Data", path))
            elseif id in (0xc740, 0xc741, 0xc74e) # OpcodeList1/2/3
                push!(raw_spans, _RawSpan(85, voff, blen, :opcode, "$(t_label)", path))
            elseif id == 0xcd41 # C2PA Content Credentials (JUMBF Manifest Store)
                push!(raw_spans, _RawSpan(85, voff, blen, :c2pa, "C2PA Content Credentials (JUMBF)", path))
            else
                push!(raw_spans, _RawSpan(50, voff, blen, :tag_data, "$(t_label) data", path))
            end
        end

        # Extract XMP XML
        if id == 0x02bc && raw_val !== nothing && xmp_ref[] === nothing
            if raw_val isa AbstractVector{UInt8}
                last_nz = length(raw_val)
                while last_nz > 0 && raw_val[last_nz] == 0x00
                    last_nz -= 1
                end
                xmp_ref[] = String(raw_val[1:last_nz])
            elseif raw_val isa AbstractString
                xmp_ref[] = String(raw_val)
            end
        end

        # Extract OpcodeLists
        if id == 0xc740 && raw_val isa AbstractVector{UInt8}
            opcodes["OpcodeList1"] = _parse_opcode_list(raw_val)
        elseif id == 0xc741 && raw_val isa AbstractVector{UInt8}
            opcodes["OpcodeList2"] = _parse_opcode_list(raw_val)
        elseif id == 0xc74e && raw_val isa AbstractVector{UInt8}
            opcodes["OpcodeList3"] = _parse_opcode_list(raw_val)
        end

        # Track sub-IFDs
        if namespace === :tiff && id == 0x014a # SubIFDs
            if raw_val isa Integer
                push!(subifd_offsets, Int64(raw_val))
            elseif raw_val isa AbstractVector{<:Integer}
                for o in raw_val
                    push!(subifd_offsets, Int64(o))
                end
            end
        elseif id == 0x8769 && raw_val isa Integer # ExifIFD
            exif_offset = Int64(raw_val)
        elseif id == 0x8825 && raw_val isa Integer # GPSIFD
            gps_offset = Int64(raw_val)
        elseif id == 0x927c && blen >= 16 # MakerNote
            makernote_info = (voff, blen)
        end
    end

    role = _classify_ifd_role(tags, namespace)

    # Record image strip/tile/JPEG payload spans
    strip_offs = _u64_vec_tag(tags, 0x0111)
    strip_cnts = _u64_vec_tag(tags, 0x0117)
    tile_offs = _u64_vec_tag(tags, 0x0144)
    tile_cnts = _u64_vec_tag(tags, 0x0145)
    jpeg_offs = _u64_vec_tag(tags, 0x0201)
    jpeg_cnts = _u64_vec_tag(tags, 0x0202)

    if role === :raw_cfa || role === :raw_mono
        w = _int_tag(tags, 0x0100, 0)
        h = _int_tag(tags, 0x0101, 0)
        lbl = role === :raw_mono ? "Raw Monochrome Image ($(w)×$(h))" : "Raw CFA Image ($(w)×$(h))"
        _add_merged_data_spans!(raw_spans, strip_offs, strip_cnts, 70, :raw_data, lbl, path)
        _add_merged_data_spans!(raw_spans, tile_offs, tile_cnts, 70, :raw_data, lbl, path)
    elseif role in (:preview_jpeg, :thumbnail_jpeg)
        w = _int_tag(tags, 0x0100, 0)
        h = _int_tag(tags, 0x0101, 0)
        kind = role === :thumbnail_jpeg ? "Thumbnail" : "Preview"
        lbl = "$(kind) Image ($(w)×$(h))"
        _add_merged_data_spans!(raw_spans, strip_offs, strip_cnts, 65, :preview_data, lbl, path)
        _add_merged_data_spans!(raw_spans, tile_offs, tile_cnts, 65, :preview_data, lbl, path)
        _add_merged_data_spans!(raw_spans, jpeg_offs, jpeg_cnts, 65, :preview_data, lbl, path)
    else
        if !isempty(strip_offs) && !isempty(strip_cnts)
            _add_merged_data_spans!(raw_spans, strip_offs, strip_cnts, 55, :tag_data, "Image Strips", path)
        end
        if !isempty(tile_offs) && !isempty(tile_cnts)
            _add_merged_data_spans!(raw_spans, tile_offs, tile_cnts, 55, :tag_data, "Image Tiles", path)
        end
    end

    # Traverse children
    children = IfdNode[]

    for (idx, sub_off) in enumerate(subifd_offsets)
        sub_path = "$(path)/SubIFD[$(idx - 1)]"
        child = _parse_ifd(buf, file_size, sub_off, be, sub_path, :tiff, visited, raw_spans, xmp_ref, opcodes)
        child !== nothing && push!(children, child)
    end

    if exif_offset > 0
        child = _parse_ifd(buf, file_size, exif_offset, be, "$(path)/ExifIFD", :exif, visited, raw_spans, xmp_ref, opcodes)
        child !== nothing && push!(children, child)
    end

    if gps_offset > 0
        child = _parse_ifd(buf, file_size, gps_offset, be, "$(path)/GPSIFD", :gps, visited, raw_spans, xmp_ref, opcodes)
        child !== nothing && push!(children, child)
    end

    if makernote_info !== nothing
        mn_off, mn_len = makernote_info
        mn_node = _try_parse_makernote(buf, file_size, mn_off, mn_len, be, path)
        mn_node !== nothing && push!(children, mn_node)
    end

    return IfdNode(path, role, ifd_offset, actual_ifd_len, tags, children, next_ifd_offset)
end

# ---------------------------------------------------------------------------
# Complete 100% Non-Overlapping ByteSpan Builder
# ---------------------------------------------------------------------------
function _build_complete_spans(raw_spans::Vector{_RawSpan}, file_size::Int64)::Vector{ByteSpan}
    file_size <= 0 && return ByteSpan[]

    # Sort descending by priority, then ascending by offset, then descending by length
    ordered = sort(raw_spans, by=s -> (-s.priority, s.offset, -s.length))

    # Maintain sorted, strictly non-overlapping list of placed ByteSpans
    placed = ByteSpan[]
    sizehint!(placed, length(ordered) + 16)

    for s in ordered
        a = clamp(s.offset, Int64(0), file_size)
        b = clamp(s.offset + s.length, Int64(0), file_size)
        b <= a && continue

        # Binary search for first placed span with end > a
        lo = 1
        hi = length(placed) + 1
        while lo < hi
            mid = (lo + hi) >>> 1
            if placed[mid].offset + placed[mid].length <= a
                lo = mid + 1
            else
                hi = mid
            end
        end
        idx = lo

        cur = a
        to_insert = Tuple{Int, ByteSpan}[]
        k = idx
        while k <= length(placed) && cur < b
            sp = placed[k]
            sp_start = sp.offset
            sp_end = sp.offset + sp.length
            if sp_start >= b
                break
            end
            if cur < sp_start
                push!(to_insert, (k, ByteSpan(cur, sp_start - cur, s.category, s.label, s.ifd_path)))
            end
            if sp_end > cur
                cur = sp_end
            end
            k += 1
        end
        if cur < b
            push!(to_insert, (k, ByteSpan(cur, b - cur, s.category, s.label, s.ifd_path)))
        end

        # Insert in reverse index order so earlier indices stay valid
        for j in length(to_insert):-1:1
            pos, new_sp = to_insert[j]
            insert!(placed, pos, new_sp)
        end
    end

    # Fill every gap in [0, file_size) with :padding
    result = ByteSpan[]
    sizehint!(result, length(placed) * 2 + 2)
    cursor = Int64(0)
    for sp in placed
        if sp.offset > cursor
            push!(result, ByteSpan(cursor, sp.offset - cursor, :padding, "Padding / Unclaimed", ""))
        end
        push!(result, sp)
        cursor = sp.offset + sp.length
    end
    if cursor < file_size
        push!(result, ByteSpan(cursor, file_size - cursor, :padding, "Padding / Unclaimed", ""))
    end

    return result
end

# ---------------------------------------------------------------------------
# Primary Raw IFD Finder
# ---------------------------------------------------------------------------
function _find_primary_raw_path(ifds::Vector{IfdNode})::Union{String, Nothing}
    # Pass 1: exact match (NewSubfileType == 0 && (Photometric in (32803, 34892) || role == :raw_mono))
    function search_strict(node::IfdNode)::Union{String, Nothing}
        nst = _int_tag(node.tags, 0x00fe, 0)
        photo = _int_tag(node.tags, 0x0106, -1)
        if nst == 0 && (photo in (32803, 34892) || node.role === :raw_mono)
            return node.path
        end
        for ch in node.children
            found = search_strict(ch)
            found !== nothing && return found
        end
        return nothing
    end

    for root in ifds
        p = search_strict(root)
        p !== nothing && return p
    end

    # Pass 2: fallback to any node with role in (:raw_cfa, :raw_mono) or CFA/LinearRaw photometric
    function search_fallback(node::IfdNode)::Union{String, Nothing}
        if node.role === :raw_cfa || node.role === :raw_mono || _int_tag(node.tags, 0x0106, -1) in (32803, 34892)
            return node.path
        end
        for ch in node.children
            found = search_fallback(ch)
            found !== nothing && return found
        end
        return nothing
    end

    for root in ifds
        p = search_fallback(root)
        p !== nothing && return p
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Public API Functions
# ---------------------------------------------------------------------------
"""
    parse_dng(path::AbstractString) -> DngDocument

Perform a complete, byte-level TIFF/DNG parse of `path`, supporting both
Little-Endian (`II`) and Big-Endian (`MM`) byte orders, recursive SubIFD / ExifIFD /
GPSIFD / MakerNote traversal, XMP XML extraction, DNG OpcodeList1/2/3 decoding,
and 100% non-overlapping `ByteSpan` coverage of `[0, file_size)`.
"""
function parse_dng(path::AbstractString)::DngDocument
    abs_path = abspath(String(path))
    isfile(abs_path) || throw(ArgumentError("DNG file not found: $(abs_path)"))

    file_size = Int64(filesize(abs_path))
    file_size >= 8 || throw(ArgumentError("File too small to be a valid TIFF/DNG ($(file_size) bytes): $(abs_path)"))

    open(abs_path, "r") do io
        buf = Mmap.mmap(io, Vector{UInt8})
        b0, b1 = buf[1], buf[2]
        endian = if b0 == 0x49 && b1 == 0x49
            :little
        elseif b0 == 0x4d && b1 == 0x4d
            :big
        else
            throw(ArgumentError(@sprintf("Invalid TIFF byte order marker: 0x%02X 0x%02X", b0, b1)))
        end
        be = (endian === :big)

        magic = _read_u16(buf, Int64(2), be)
        magic == 0x002a || throw(ArgumentError("Unsupported TIFF magic number: $(magic) (expected 42)"))

        first_ifd_offset = Int64(_read_u32(buf, Int64(4), be))

        raw_spans = _RawSpan[
            _RawSpan(100, Int64(0), Int64(8), :header, endian === :big ? "TIFF Header (MM)" : "TIFF Header (II)", "")
        ]
        visited = Set{Int64}()
        xmp_ref = Ref{Union{String, Nothing}}(nothing)
        opcodes = Dict{String, Vector{Dict{String, Any}}}(
            "OpcodeList1" => Dict{String, Any}[],
            "OpcodeList2" => Dict{String, Any}[],
            "OpcodeList3" => Dict{String, Any}[],
        )

        ifds = IfdNode[]
        cur_offset = first_ifd_offset
        ifd_idx = 0
        while cur_offset > 0 && cur_offset < file_size && !(cur_offset in visited) && ifd_idx < 64
            node = _parse_ifd(buf, file_size, cur_offset, be, "IFD$(ifd_idx)", :tiff, visited, raw_spans, xmp_ref, opcodes)
            node === nothing && break
            push!(ifds, node)
            cur_offset = node.next_ifd_offset
            ifd_idx += 1
        end

        raw_ifd_path = _find_primary_raw_path(ifds)
        spans = _build_complete_spans(raw_spans, file_size)

        return DngDocument(
            abs_path,
            file_size,
            endian,
            magic,
            ifds,
            raw_ifd_path,
            spans,
            xmp_ref[],
            opcodes,
        )
    end
end

"""
    read_hex_slice(path::AbstractString, offset::Integer, length::Integer)

Read a clamped byte slice from `path` at 0-based `offset` (max 65536 bytes) and return
`(; offset, length, file_size, bytes, hex_lines)` formatted 16 bytes per line.
"""
function read_hex_slice(path::AbstractString, offset::Integer, length::Integer)
    abs_path = abspath(String(path))
    isfile(abs_path) || throw(ArgumentError("File not found: $(abs_path)"))
    file_size = Int64(filesize(abs_path))

    clamped_off = clamp(Int64(offset), Int64(0), file_size)
    max_len = min(Int64(65536), file_size - clamped_off)
    clamped_len = clamp(Int64(length), Int64(0), max_len)

    bytes = if clamped_len > 0
        open(abs_path, "r") do io
            seek(io, clamped_off)
            read(io, clamped_len)
        end
    else
        UInt8[]
    end

    actual_len = Int64(Base.length(bytes))
    hex_lines = Vector{Dict{String, Any}}()
    sizehint!(hex_lines, cld(actual_len, 16))

    hex_io = IOBuffer()
    asc_io = IOBuffer()
    hex_digits = ("0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f")

    i = 1
    while i <= actual_len
        line_end = min(i + 15, Int(actual_len))
        truncate(hex_io, 0)
        truncate(asc_io, 0)
        for j in i:line_end
            b = @inbounds bytes[j]
            j > i && write(hex_io, ' ')
            write(hex_io, hex_digits[(b >> 4) + 1])
            write(hex_io, hex_digits[(b & 0x0f) + 1])
            write(asc_io, (0x20 <= b <= 0x7e) ? Char(b) : '.')
        end
        push!(hex_lines, Dict{String, Any}(
            "offset" => Int64(clamped_off + i - 1),
            "hex" => String(take!(hex_io)),
            "ascii" => String(take!(asc_io)),
        ))
        i += 16
    end

    return (
        offset = clamped_off,
        length = actual_len,
        file_size = file_size,
        bytes = bytes,
        hex_lines = hex_lines,
    )
end

"""
    find_ifd(doc::DngDocument, ifd_path::AbstractString) -> Union{IfdNode, Nothing}

Find an `IfdNode` by its hierarchical path (e.g. `"IFD0"`, `"IFD0/SubIFD[0]"`, `"IFD0/ExifIFD"`).
"""
function find_ifd(doc::DngDocument, ifd_path::AbstractString)::Union{IfdNode, Nothing}
    target = String(ifd_path)
    function _search(node::IfdNode)::Union{IfdNode, Nothing}
        node.path == target && return node
        for ch in node.children
            res = _search(ch)
            res !== nothing && return res
        end
        return nothing
    end
    for root in doc.ifds
        res = _search(root)
        res !== nothing && return res
    end
    return nothing
end

"""
    get_tag(node::IfdNode, id::Integer) -> Union{TagEntry, Nothing}

Return the `TagEntry` with matching numeric `id` in `node`, or `nothing` if absent.
"""
function get_tag(node::IfdNode, id::Integer)::Union{TagEntry, Nothing}
    uid = UInt16(id)
    for t in node.tags
        t.id == uid && return t
    end
    return nothing
end
