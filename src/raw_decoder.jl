# ABI-safe LibRaw_jll wrapper (libraw_r) for untouched raw CFA decoding and reference rendering

const _RAW_CACHE_LOCK = ReentrantLock()
const _RAW_CACHE_CAPACITY = 2
const _RAW_CACHE = Vector{Tuple{Tuple{String, Float64, Int64}, RawSensorData}}()
const _LIBRAW_REF_CACHE_LOCK = ReentrantLock()
const _LIBRAW_REF_CACHE = Ref{Union{Nothing, Tuple{Tuple{String, Float64, Int64, Int, Bool, Int}, Array{<:Unsigned, 3}}}}(nothing)

# Stable layout of libraw_processed_image_t header (16 bytes before `unsigned char data[1]`)
struct _LibRawProcessedImageHeader
    type::Cint
    height::UInt16
    width::UInt16
    colors::UInt16
    bits::UInt16
    data_size::Cuint
end

const _LIBRAW_IMAGE_BITMAP = Cint(2)

@inline function _libraw_strerror(code::Cint)::String
    ptr = ccall((:libraw_strerror, LibRaw_jll.libraw_r), Cstring, (Cint,), code)
    return ptr == C_NULL ? "unknown error" : unsafe_string(ptr)
end

@inline function _libraw_check(code::Cint, op::AbstractString)
    if code != 0
        error("LibRaw $(op) failed (code=$(code)): $(_libraw_strerror(code))")
    end
    return nothing
end

@inline function _libraw_color_to_rgb_index(c::Cint)::UInt8
    # LibRaw COLOR(): 0=R, 1=G, 2=B, 3=G2
    return c == 0 ? UInt8(0) : (c == 2 ? UInt8(2) : UInt8(1))
end

function _cfa_pattern_to_string(pat::NTuple{4, UInt8})::String
    chars = ('R', 'G', 'B')
    return String([chars[Int(p) + 1] for p in pat])
end

"""
    clear_raw_cache!() -> Nothing

Clears the thread-safe 2-entry LRU cache of decoded `RawSensorData`.
"""
function clear_raw_cache!()::Nothing
    lock(_RAW_CACHE_LOCK) do
        empty!(_RAW_CACHE)
    end
    lock(_LIBRAW_REF_CACHE_LOCK) do
        _LIBRAW_REF_CACHE[] = nothing
    end
    return nothing
end

function _compact_bayer_image!(
    raw::Matrix{UInt16},
    img_ptr::Ptr{NTuple{4, UInt16}},
    height::Int,
    width::Int,
    ch00::Int, ch01::Int, ch10::Int, ch11::Int,
)
    # Tiled copy from row-major C array (height x width of 4-tuples) into column-major Matrix{UInt16}
    tile = 64
    ntiles_c = cld(width, tile)
    Threads.@threads for tc in 0:(ntiles_c - 1)
        c_start = tc * tile + 1
        c_end = min(width, c_start + tile - 1)
        for r_start in 1:tile:height
            r_end = min(height, r_start + tile - 1)
            @inbounds for r in r_start:r_end
                row_base = (r - 1) * width
                is_odd_r = (r & 1) == 0 # 0-based row parity: r=1 -> row0 (even), r=2 -> row1 (odd)
                ch_even = is_odd_r ? ch10 : ch00
                ch_odd  = is_odd_r ? ch11 : ch01
                for c in c_start:c_end
                    tup = unsafe_load(img_ptr, row_base + c)
                    ch = (c & 1) == 1 ? ch_even : ch_odd
                    raw[r, c] = tup[ch]
                end
            end
        end
    end
    return raw
end

function _compact_mono_image!(
    raw::Matrix{UInt16},
    img_ptr::Ptr{NTuple{4, UInt16}},
    height::Int,
    width::Int,
)
    # Tiled copy from row-major C array (height x width of 4-tuples, channel 1 = monochrome DN)
    tile = 64
    ntiles_c = cld(width, tile)
    Threads.@threads for tc in 0:(ntiles_c - 1)
        c_start = tc * tile + 1
        c_end = min(width, c_start + tile - 1)
        for r_start in 1:tile:height
            r_end = min(height, r_start + tile - 1)
            @inbounds for r in r_start:r_end
                row_base = (r - 1) * width
                for c in c_start:c_end
                    raw[r, c] = unsafe_load(img_ptr, row_base + c)[1]
                end
            end
        end
    end
    return raw
end

"""
    decode_raw(path::AbstractString; use_cache::Bool=true) -> RawSensorData

Decodes the untouched raw CFA sensor array (`Matrix{UInt16}` of size `(height, width)`)
from a DNG/RAW file via `LibRaw_jll.libraw_r` using only ABI-stable C API functions.
Does NOT subtract black levels, preserving exact raw sensor digital numbers (DNs).
"""
function decode_raw(path::AbstractString; use_cache::Bool=true)::RawSensorData
    abs_path = abspath(String(path))
    isfile(abs_path) || throw(ArgumentError("RAW/DNG file not found: $(abs_path)"))

    st = stat(abs_path)
    cache_key = (abs_path, Float64(st.mtime), Int64(st.size))

    if use_cache
        cached = lock(_RAW_CACHE_LOCK) do
            idx = findfirst(entry -> entry[1] == cache_key, _RAW_CACHE)
            if idx !== nothing
                entry = _RAW_CACHE[idx]
                if idx > 1
                    deleteat!(_RAW_CACHE, idx)
                    pushfirst!(_RAW_CACHE, entry)
                end
                return entry[2]
            end
            return nothing
        end
        if cached !== nothing
            return cached
        end
    end

    t0 = time_ns()
    lr = ccall((:libraw_init, LibRaw_jll.libraw_r), Ptr{Cvoid}, (Cuint,), Cuint(0))
    lr != C_NULL || error("LibRaw libraw_init returned NULL")

    local result::RawSensorData
    try
        _libraw_check(
            ccall((:libraw_open_file, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cstring), lr, abs_path),
            "libraw_open_file",
        )
        _libraw_check(
            ccall((:libraw_unpack, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr),
            "libraw_unpack",
        )
        # Note: intentionally do NOT call libraw_subtract_black so raw sensor DNs are untouched
        _libraw_check(
            ccall((:libraw_raw2image, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr),
            "libraw_raw2image",
        )

        iheight = Int(ccall((:libraw_get_iheight, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr))
        iwidth  = Int(ccall((:libraw_get_iwidth, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr))
        rheight = Int(ccall((:libraw_get_raw_height, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr))
        rwidth  = Int(ccall((:libraw_get_raw_width, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr))
        cmax    = Int(ccall((:libraw_get_color_maximum, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr))

        (iheight > 0 && iwidth > 0) || error("LibRaw returned invalid image dimensions: $(iheight)x$(iwidth)")

        cam_mul = ntuple(
            i -> Float64(ccall((:libraw_get_cam_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(i - 1))),
            4,
        )
        pre_mul = ntuple(
            i -> Float64(ccall((:libraw_get_pre_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(i - 1))),
            4,
        )

        c00 = ccall((:libraw_COLOR, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cint, Cint), lr, Cint(0), Cint(0))
        c01 = ccall((:libraw_COLOR, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cint, Cint), lr, Cint(0), Cint(1))
        c10 = ccall((:libraw_COLOR, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cint, Cint), lr, Cint(1), Cint(0))
        c11 = ccall((:libraw_COLOR, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cint, Cint), lr, Cint(1), Cint(1))

        all_same_color = (c00 == c01) && (c00 == c10) && (c00 == c11)
        is_valid_bayer = !all_same_color && (0 <= c00 <= 3) && (0 <= c01 <= 3) && (0 <= c10 <= 3) && (0 <= c11 <= 3)
        is_monochrome = all_same_color

        cfa_pattern = if is_monochrome
            (0x00, 0x00, 0x00, 0x00)
        else
            (
                _libraw_color_to_rgb_index(c00),
                _libraw_color_to_rgb_index(c01),
                _libraw_color_to_rgb_index(c10),
                _libraw_color_to_rgb_index(c11),
            )
        end
        cfa_string = is_monochrome ? "Mono" : _cfa_pattern_to_string(cfa_pattern)

        # imgdata.image (`ushort (*image)[4]`) is at offset 0 of libraw_data_t
        img_ptr = unsafe_load(Ptr{Ptr{NTuple{4, UInt16}}}(lr))
        img_ptr != C_NULL || error("LibRaw imgdata.image pointer is NULL after libraw_raw2image")

        raw = Matrix{UInt16}(undef, iheight, iwidth)
        if is_valid_bayer
            _compact_bayer_image!(
                raw, img_ptr, iheight, iwidth,
                Int(c00) + 1, Int(c01) + 1, Int(c10) + 1, Int(c11) + 1,
            )
        elseif is_monochrome
            _compact_mono_image!(raw, img_ptr, iheight, iwidth)
        else
            # Fallback for non-2x2 CFA layouts (e.g. X-Trans)
            @inbounds for r in 1:iheight
                row_base = (r - 1) * iwidth
                for c in 1:iwidth
                    ch = Int(ccall((:libraw_COLOR, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cint, Cint), lr, Cint(r - 1), Cint(c - 1)))
                    tup = unsafe_load(img_ptr, row_base + c)
                    raw[r, c] = (0 <= ch <= 3) ? tup[ch + 1] : tup[1]
                end
            end
        end

        decode_ms = (time_ns() - t0) / 1.0e6
        result = RawSensorData(
            abs_path,
            raw,
            iwidth,
            iheight,
            rwidth,
            rheight,
            is_monochrome,
            cfa_pattern,
            cfa_string,
            cmax,
            cam_mul,
            pre_mul,
            decode_ms,
        )
    finally
        ccall((:libraw_recycle, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), lr)
        ccall((:libraw_close, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), lr)
    end

    if use_cache
        lock(_RAW_CACHE_LOCK) do
            idx = findfirst(entry -> entry[1] == cache_key, _RAW_CACHE)
            if idx !== nothing
                deleteat!(_RAW_CACHE, idx)
            end
            pushfirst!(_RAW_CACHE, (cache_key, result))
            while length(_RAW_CACHE) > _RAW_CACHE_CAPACITY
                pop!(_RAW_CACHE)
            end
        end
    end

    return result
end

function _copy_interleaved_rgb!(dst::Array{T, 3}, src_ptr::Ptr{T}, height::Int, width::Int) where {T<:Unsigned}
    # Copy row-major interleaved RGB (3, width, height) -> column-major (height, width, 3)
    tile = 64
    ntiles_c = cld(width, tile)
    Threads.@threads for tc in 0:(ntiles_c - 1)
        c_start = tc * tile + 1
        c_end = min(width, c_start + tile - 1)
        for r_start in 1:tile:height
            r_end = min(height, r_start + tile - 1)
            @inbounds for r in r_start:r_end
                row_base = (r - 1) * width
                for c in c_start:c_end
                    idx0 = (row_base + c - 1) * 3
                    dst[r, c, 1] = unsafe_load(src_ptr, idx0 + 1)
                    dst[r, c, 2] = unsafe_load(src_ptr, idx0 + 2)
                    dst[r, c, 3] = unsafe_load(src_ptr, idx0 + 3)
                end
            end
        end
    end
    return dst
end

function _copy_grayscale_to_rgb!(dst::Array{T, 3}, src_ptr::Ptr{T}, height::Int, width::Int) where {T<:Unsigned}
    # Copy row-major 1-channel grayscale (width, height) -> column-major neutral RGB (height, width, 3)
    tile = 64
    ntiles_c = cld(width, tile)
    Threads.@threads for tc in 0:(ntiles_c - 1)
        c_start = tc * tile + 1
        c_end = min(width, c_start + tile - 1)
        for r_start in 1:tile:height
            r_end = min(height, r_start + tile - 1)
            @inbounds for r in r_start:r_end
                row_base = (r - 1) * width
                for c in c_start:c_end
                    v = unsafe_load(src_ptr, row_base + c)
                    dst[r, c, 1] = v
                    dst[r, c, 2] = v
                    dst[r, c, 3] = v
                end
            end
        end
    end
    return dst
end

"""
    render_libraw_reference(path::AbstractString; output_bps::Int=8, use_camera_wb::Bool=true, output_color::Int=1) -> Array{<:Unsigned, 3}

Runs LibRaw's built-in `dcraw_process` reference pipeline and returns an `(height, width, 3)`
RGB array (`UInt8` when `output_bps == 8`, `UInt16` when `output_bps == 16`, channels `1=R, 2=G, 3=B`).
"""
function render_libraw_reference(
    path::AbstractString;
    output_bps::Int=8,
    use_camera_wb::Bool=true,
    output_color::Int=1,
    use_cache::Bool=true,
)::Array{<:Unsigned, 3}
    abs_path = abspath(String(path))
    isfile(abs_path) || throw(ArgumentError("RAW/DNG file not found: $(abs_path)"))
    (output_bps == 8 || output_bps == 16) || throw(ArgumentError("output_bps must be 8 or 16, got $(output_bps)"))

    st = stat(abs_path)
    ref_key = (abs_path, Float64(st.mtime), Int64(st.size), output_bps, use_camera_wb, output_color)
    if use_cache
        cached = lock(_LIBRAW_REF_CACHE_LOCK) do
            entry = _LIBRAW_REF_CACHE[]
            (entry !== nothing && entry[1] == ref_key) ? entry[2] : nothing
        end
        if cached !== nothing
            return cached
        end
    end

    lr = ccall((:libraw_init, LibRaw_jll.libraw_r), Ptr{Cvoid}, (Cuint,), Cuint(0))
    lr != C_NULL || error("LibRaw libraw_init returned NULL")

    try
        _libraw_check(
            ccall((:libraw_open_file, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid}, Cstring), lr, abs_path),
            "libraw_open_file",
        )
        _libraw_check(
            ccall((:libraw_unpack, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr),
            "libraw_unpack",
        )

        ccall((:libraw_set_output_bps, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint), lr, Cint(output_bps))
        ccall((:libraw_set_output_color, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint), lr, Cint(output_color))
        ccall((:libraw_set_no_auto_bright, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint), lr, Cint(1))

        if use_camera_wb
            cm0 = ccall((:libraw_get_cam_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(0))
            cm1 = ccall((:libraw_get_cam_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(1))
            cm2 = ccall((:libraw_get_cam_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(2))
            cm3 = ccall((:libraw_get_cam_mul, LibRaw_jll.libraw_r), Cfloat, (Ptr{Cvoid}, Cint), lr, Cint(3))
            if cm0 > 0.0f0 && cm1 > 0.0f0 && cm2 > 0.0f0
                ccall((:libraw_set_user_mul, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint, Cfloat), lr, Cint(0), cm0)
                ccall((:libraw_set_user_mul, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint, Cfloat), lr, Cint(1), cm1)
                ccall((:libraw_set_user_mul, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint, Cfloat), lr, Cint(2), cm2)
                ccall((:libraw_set_user_mul, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid}, Cint, Cfloat), lr, Cint(3), cm3 > 0.0f0 ? cm3 : cm1)
            end
        end

        _libraw_check(
            ccall((:libraw_dcraw_process, LibRaw_jll.libraw_r), Cint, (Ptr{Cvoid},), lr),
            "libraw_dcraw_process",
        )

        errc = Ref{Cint}(0)
        mem_ptr = ccall(
            (:libraw_dcraw_make_mem_image, LibRaw_jll.libraw_r),
            Ptr{Cvoid},
            (Ptr{Cvoid}, Ref{Cint}),
            lr,
            errc,
        )
        if mem_ptr == C_NULL || errc[] != 0
            if mem_ptr != C_NULL
                ccall((:libraw_dcraw_clear_mem, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), mem_ptr)
            end
            _libraw_check(errc[], "libraw_dcraw_make_mem_image")
            error("LibRaw libraw_dcraw_make_mem_image returned NULL")
        end

        try
            hdr = unsafe_load(Ptr{_LibRawProcessedImageHeader}(mem_ptr))
            hdr.type == _LIBRAW_IMAGE_BITMAP || error("Unexpected LibRaw processed image format: $(hdr.type)")
            (hdr.colors == 3 || hdr.colors == 1) || error("Expected 1- or 3-channel image from LibRaw, got $(hdr.colors) channels")
            h = Int(hdr.height)
            w = Int(hdr.width)
            bytes_per_sample = Int(hdr.bits) ÷ 8
            expected_bytes = h * w * Int(hdr.colors) * bytes_per_sample
            Int(hdr.data_size) >= expected_bytes || error("LibRaw mem image data_size ($(hdr.data_size)) < expected ($(expected_bytes))")

            data_ptr = Ptr{UInt8}(mem_ptr) + sizeof(_LibRawProcessedImageHeader)
            result = if hdr.bits == 8
                out = Array{UInt8, 3}(undef, h, w, 3)
                if hdr.colors == 1
                    _copy_grayscale_to_rgb!(out, data_ptr, h, w)
                else
                    _copy_interleaved_rgb!(out, data_ptr, h, w)
                end
                out
            elseif hdr.bits == 16
                out = Array{UInt16, 3}(undef, h, w, 3)
                if hdr.colors == 1
                    _copy_grayscale_to_rgb!(out, Ptr{UInt16}(data_ptr), h, w)
                else
                    _copy_interleaved_rgb!(out, Ptr{UInt16}(data_ptr), h, w)
                end
                out
            else
                error("Unsupported LibRaw output bit depth: $(hdr.bits)")
            end
            if use_cache
                lock(_LIBRAW_REF_CACHE_LOCK) do
                    _LIBRAW_REF_CACHE[] = (ref_key, result)
                end
            end
            return result
        finally
            ccall((:libraw_dcraw_clear_mem, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), mem_ptr)
        end
    finally
        ccall((:libraw_recycle, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), lr)
        ccall((:libraw_close, LibRaw_jll.libraw_r), Cvoid, (Ptr{Cvoid},), lr)
    end
end
