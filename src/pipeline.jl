# Multithreaded pure-Julia step-by-step DNG conversion pipeline and image exporter

# --- Tone Curve Helpers ---

@inline function _aces_filmic_f32(x::Float32)::Float32
    y = max(x, 0.0f0)
    num = y * (2.51f0 * y + 0.03f0)
    den = y * (2.43f0 * y + 0.59f0) + 0.14f0
    return clamp(num / den, 0.0f0, 1.0f0)
end

function _build_tone_curve_lut(pts::Vector{NTuple{2, Float64}}; n::Int=4096)::Union{Vector{Float32}, Nothing}
    length(pts) >= 2 || return nothing
    sorted = sort(pts; by=first)
    lut = Vector{Float32}(undef, n)
    m = length(sorted)
    j = 1
    @inbounds for i in 1:n
        x = Float64(i - 1) / Float64(n - 1)
        while j < m - 1 && sorted[j + 1][1] < x
            j += 1
        end
        x0, y0 = sorted[j]
        x1, y1 = sorted[j + 1]
        if x <= x0
            y = y0
        elseif x >= x1 || x1 <= x0
            y = y1
        else
            t = (x - x0) / (x1 - x0)
            y = y0 + t * (y1 - y0)
        end
        lut[i] = clamp(Float32(y), 0.0f0, 1.0f0)
    end
    return lut
end

@inline function _eval_lut_f32(lut::Vector{Float32}, x::Float32)::Float32
    n = length(lut)
    pos = clamp(x, 0.0f0, 1.0f0) * Float32(n - 1)
    i0 = floor(Int, pos) + 1
    i1 = min(i0 + 1, n)
    frac = pos - Float32(i0 - 1)
    @inbounds return lut[i0] + frac * (lut[i1] - lut[i0])
end

# --- Stage Visualization & Output Histogram ---

function _mono_to_visual_rgb(plane::Matrix{Float32}, apply_srgb::Bool)::Array{Float32, 3}
    h, w = size(plane)
    out = Array{Float32, 3}(undef, h, w, 3)
    if apply_srgb
        Threads.@threads for c in 1:w
            @inbounds for r in 1:h
                v = _srgb_oetf_f32(clamp(plane[r, c], 0.0f0, 1.0f0))
                out[r, c, 1] = v
                out[r, c, 2] = v
                out[r, c, 3] = v
            end
        end
    else
        Threads.@threads for c in 1:w
            @inbounds for r in 1:h
                v = clamp(plane[r, c], 0.0f0, 1.0f0)
                out[r, c, 1] = v
                out[r, c, 2] = v
                out[r, c, 3] = v
            end
        end
    end
    return out
end

function _mosaic_to_visual_rgb(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    h, w = size(mosaic)
    out = zeros(Float32, h, w, 3)
    Threads.@threads for c in 1:w
        cp0 = (c - 1) & 1
        @inbounds for r in 1:h
            pidx = (((r - 1) & 1) << 1) + cp0 + 1
            ch = Int(pat[pidx]) + 1 # 1=R, 2=G, 3=B
            out[r, c, ch] = _srgb_oetf_f32(clamp(mosaic[r, c], 0.0f0, 1.0f0))
        end
    end
    return out
end

function _compute_rgb_histograms(img::Array{Float32, 3})
    h, w, _ = size(img)
    nchunks = min(max(Threads.nthreads(), 1), max(w, 1))
    local_r = [zeros(Int, 256) for _ in 1:nchunks]
    local_g = [zeros(Int, 256) for _ in 1:nchunks]
    local_b = [zeros(Int, 256) for _ in 1:nchunks]

    Threads.@threads for chunk in 1:nchunks
        c_start = div((chunk - 1) * w, nchunks) + 1
        c_end   = div(chunk * w, nchunks)
        hr = local_r[chunk]
        hg = local_g[chunk]
        hb = local_b[chunk]
        @inbounds for c in c_start:c_end
            for r in 1:h
                br = clamp(floor(Int, clamp(img[r, c, 1], 0.0f0, 1.0f0) * 255.0f0) + 1, 1, 256)
                bg = clamp(floor(Int, clamp(img[r, c, 2], 0.0f0, 1.0f0) * 255.0f0) + 1, 1, 256)
                bb = clamp(floor(Int, clamp(img[r, c, 3], 0.0f0, 1.0f0) * 255.0f0) + 1, 1, 256)
                hr[br] += 1
                hg[bg] += 1
                hb[bb] += 1
            end
        end
    end

    hist_r = local_r[1]
    hist_g = local_g[1]
    hist_b = local_b[1]
    for k in 2:nchunks
        @inbounds hist_r .+= local_r[k]
        @inbounds hist_g .+= local_g[k]
        @inbounds hist_b .+= local_b[k]
    end
    return hist_r, hist_g, hist_b
end

# --- Stage 1: Linearize + Black/White Normalize (+ optional Bayer-aligned preview downsample) ---

function _normalize_fullres_kernel!(
    mosaic::Matrix{Float32},
    raw_mat::Matrix{UInt16},
    rx0::Int, ry0::Int,
    bl22::NTuple{4, Float32},
    inv22::NTuple{4, Float32},
    lin_f32::Vector{Float32},
)
    out_h, out_w = size(mosaic)
    has_lin = !isempty(lin_f32)
    lin_len = length(lin_f32)

    Threads.@threads for c in 1:out_w
        src_c = rx0 + c
        cp0 = (c - 1) & 1
        b_even = bl22[cp0 + 1]
        b_odd  = bl22[2 + cp0 + 1]
        i_even = inv22[cp0 + 1]
        i_odd  = inv22[2 + cp0 + 1]
        if has_lin
            @inbounds for r in 1:out_h
                dn = Int(raw_mat[ry0 + r, src_c])
                v = lin_f32[clamp(dn + 1, 1, lin_len)]
                if (r & 1) == 1
                    mosaic[r, c] = clamp((v - b_even) * i_even, 0.0f0, 1.0f0)
                else
                    mosaic[r, c] = clamp((v - b_odd) * i_odd, 0.0f0, 1.0f0)
                end
            end
        else
            @inbounds begin
                r = 1
                while r + 1 <= out_h
                    v0 = Float32(raw_mat[ry0 + r, src_c])
                    v1 = Float32(raw_mat[ry0 + r + 1, src_c])
                    mosaic[r, c]     = clamp((v0 - b_even) * i_even, 0.0f0, 1.0f0)
                    mosaic[r + 1, c] = clamp((v1 - b_odd) * i_odd, 0.0f0, 1.0f0)
                    r += 2
                end
                if r <= out_h
                    v0 = Float32(raw_mat[ry0 + r, src_c])
                    mosaic[r, c] = clamp((v0 - b_even) * i_even, 0.0f0, 1.0f0)
                end
            end
        end
    end
    return mosaic
end

function _normalize_downsampled_kernel!(
    mosaic::Matrix{Float32},
    raw_mat::Matrix{UInt16},
    rx0::Int, ry0::Int,
    nb_h::Int, nb_w::Int,
    block_stride::Int,
    bl22::NTuple{4, Float32},
    inv22::NTuple{4, Float32},
    lin_f32::Vector{Float32},
)
    has_lin = !isempty(lin_f32)
    lin_len = length(lin_f32)
    step_cells = 2 * block_stride
    tap_step = max(1, fld(block_stride, 2))
    bl00, bl01, bl10, bl11 = bl22
    inv00, inv01, inv10, inv11 = inv22

    Threads.@threads for bc in 0:(nb_w - 1)
        sc0 = rx0 + bc * step_cells
        dc0 = 2 * bc + 1
        @inbounds for br in 0:(nb_h - 1)
            sr0 = ry0 + br * step_cells
            dr0 = 2 * br + 1
            s00 = 0.0f0; s01 = 0.0f0; s10 = 0.0f0; s11 = 0.0f0
            ntaps = 0
            for tc in 0:tap_step:(block_stride - 1)
                cc = sc0 + 2 * tc + 1
                for tr in 0:tap_step:(block_stride - 1)
                    rr = sr0 + 2 * tr + 1
                    if has_lin
                        s00 += lin_f32[clamp(Int(raw_mat[rr,     cc    ]) + 1, 1, lin_len)]
                        s01 += lin_f32[clamp(Int(raw_mat[rr,     cc + 1]) + 1, 1, lin_len)]
                        s10 += lin_f32[clamp(Int(raw_mat[rr + 1, cc    ]) + 1, 1, lin_len)]
                        s11 += lin_f32[clamp(Int(raw_mat[rr + 1, cc + 1]) + 1, 1, lin_len)]
                    else
                        s00 += Float32(raw_mat[rr,     cc    ])
                        s01 += Float32(raw_mat[rr,     cc + 1])
                        s10 += Float32(raw_mat[rr + 1, cc    ])
                        s11 += Float32(raw_mat[rr + 1, cc + 1])
                    end
                    ntaps += 1
                end
            end
            inv_n = 1.0f0 / Float32(ntaps)
            mosaic[dr0,     dc0    ] = clamp((s00 * inv_n - bl00) * inv00, 0.0f0, 1.0f0)
            mosaic[dr0,     dc0 + 1] = clamp((s01 * inv_n - bl01) * inv01, 0.0f0, 1.0f0)
            mosaic[dr0 + 1, dc0    ] = clamp((s10 * inv_n - bl10) * inv10, 0.0f0, 1.0f0)
            mosaic[dr0 + 1, dc0 + 1] = clamp((s11 * inv_n - bl11) * inv11, 0.0f0, 1.0f0)
        end
    end
    return mosaic
end

function _normalize_mono_downsampled_kernel!(
    plane::Matrix{Float32},
    raw_mat::Matrix{UInt16},
    rx0::Int, ry0::Int,
    rw0::Int, rh0::Int,
    bl22::NTuple{4, Float32},
    inv22::NTuple{4, Float32},
    lin_f32::Vector{Float32},
)
    out_h, out_w = size(plane)
    has_lin = !isempty(lin_f32)
    lin_len = length(lin_f32)
    sx = Float64(rw0) / Float64(out_w)
    sy = Float64(rh0) / Float64(out_h)
    bl00, bl01, bl10, bl11 = bl22
    inv00, inv01, inv10, inv11 = inv22

    Threads.@threads for ox in 1:out_w
        x0 = clamp(floor(Int, (ox - 1) * sx) + 1, 1, rw0)
        x1 = clamp(floor(Int, ox * sx), x0, rw0)
        @inbounds for oy in 1:out_h
            y0 = clamp(floor(Int, (oy - 1) * sy) + 1, 1, rh0)
            y1 = clamp(floor(Int, oy * sy), y0, rh0)
            acc = 0.0f0
            cnt = 0
            for ix in x0:x1
                sc = rx0 + ix
                cp_odd = (ix & 1) == 0
                b_e = cp_odd ? bl01 : bl00
                b_o = cp_odd ? bl11 : bl10
                i_e = cp_odd ? inv01 : inv00
                i_o = cp_odd ? inv11 : inv10
                for iy in y0:y1
                    dn = Int(raw_mat[ry0 + iy, sc])
                    v = has_lin ? lin_f32[clamp(dn + 1, 1, lin_len)] : Float32(dn)
                    if (iy & 1) == 1
                        acc += clamp((v - b_e) * i_e, 0.0f0, 1.0f0)
                    else
                        acc += clamp((v - b_o) * i_o, 0.0f0, 1.0f0)
                    end
                    cnt += 1
                end
            end
            plane[oy, ox] = acc / Float32(cnt)
        end
    end
    return plane
end

function _stage_normalize_mono(
    raw::RawSensorData,
    calib::ColorCalibration,
    rx0::Int, ry0::Int, rw0::Int, rh0::Int,
    preview_max_dim::Int,
)::Matrix{Float32}
    wl = Float32(_effective_white_level(raw, calib))
    bl00 = Float32(_phase_black_level(calib.black_level, 1, 1))
    bl01 = Float32(_phase_black_level(calib.black_level, 1, 2))
    bl10 = Float32(_phase_black_level(calib.black_level, 2, 1))
    bl11 = Float32(_phase_black_level(calib.black_level, 2, 2))
    bl22 = (bl00, bl01, bl10, bl11)
    inv22 = (
        1.0f0 / max(wl - bl00, 1.0f0),
        1.0f0 / max(wl - bl01, 1.0f0),
        1.0f0 / max(wl - bl10, 1.0f0),
        1.0f0 / max(wl - bl11, 1.0f0),
    )

    lin_tbl = calib.linearization_table
    lin_f32 = (lin_tbl !== nothing && !isempty(lin_tbl)) ? Float32.(lin_tbl) : Float32[]

    if preview_max_dim > 0 && max(rw0, rh0) > preview_max_dim
        scale = Float64(preview_max_dim) / Float64(max(rw0, rh0))
        out_w = max(2, round(Int, rw0 * scale))
        out_h = max(2, round(Int, rh0 * scale))
        plane = Matrix{Float32}(undef, out_h, out_w)
        return _normalize_mono_downsampled_kernel!(plane, raw.raw, rx0, ry0, rw0, rh0, bl22, inv22, lin_f32)
    else
        plane = Matrix{Float32}(undef, rh0, rw0)
        return _normalize_fullres_kernel!(plane, raw.raw, rx0, ry0, bl22, inv22, lin_f32)
    end
end

function _stage_normalize_mosaic(
    raw::RawSensorData,
    calib::ColorCalibration,
    rx0::Int, ry0::Int, rw0::Int, rh0::Int,
    block_stride::Int,
)::Matrix{Float32}
    wl = Float32(_effective_white_level(raw, calib))
    bl00 = Float32(_phase_black_level(calib.black_level, 1, 1))
    bl01 = Float32(_phase_black_level(calib.black_level, 1, 2))
    bl10 = Float32(_phase_black_level(calib.black_level, 2, 1))
    bl11 = Float32(_phase_black_level(calib.black_level, 2, 2))
    bl22 = (bl00, bl01, bl10, bl11)
    inv22 = (
        1.0f0 / max(wl - bl00, 1.0f0),
        1.0f0 / max(wl - bl01, 1.0f0),
        1.0f0 / max(wl - bl10, 1.0f0),
        1.0f0 / max(wl - bl11, 1.0f0),
    )

    lin_tbl = calib.linearization_table
    lin_f32 = (lin_tbl !== nothing && !isempty(lin_tbl)) ? Float32.(lin_tbl) : Float32[]

    if block_stride <= 1
        mosaic = Matrix{Float32}(undef, rh0, rw0)
        return _normalize_fullres_kernel!(mosaic, raw.raw, rx0, ry0, bl22, inv22, lin_f32)
    else
        nb_w = max(1, fld(rw0, 2 * block_stride))
        nb_h = max(1, fld(rh0, 2 * block_stride))
        mosaic = Matrix{Float32}(undef, 2 * nb_h, 2 * nb_w)
        return _normalize_downsampled_kernel!(mosaic, raw.raw, rx0, ry0, nb_h, nb_w, block_stride, bl22, inv22, lin_f32)
    end
end

# --- Stage 2: White Balance ---

function _resolve_wb_gains(calib::ColorCalibration, params::PipelineParams)::NTuple{3, Float32}
    if params.wb_mode === :none
        return (1.0f0, 1.0f0, 1.0f0)
    elseif params.wb_mode === :custom
        gr = Float32(params.wb_gains[1])
        gg = Float32(params.wb_gains[2])
        gb = Float32(params.wb_gains[3])
        gr = (isfinite(gr) && gr > 0.0f0) ? gr : 1.0f0
        gg = (isfinite(gg) && gg > 0.0f0) ? gg : 1.0f0
        gb = (isfinite(gb) && gb > 0.0f0) ? gb : 1.0f0
        return (gr, gg, gb)
    else # :as_shot
        gr = Float32(calib.wb_gains[1])
        gg = Float32(calib.wb_gains[2])
        gb = Float32(calib.wb_gains[3])
        if !(isfinite(gr) && isfinite(gg) && isfinite(gb) && gr > 0.0f0 && gg > 0.0f0 && gb > 0.0f0)
            return (1.0f0, 1.0f0, 1.0f0)
        end
        # Highlight-safe normalization: scale so min gain >= 1.0 (for normal Bayer sensors min == gg)
        ref = min(gr, gg, gb)
        return (gr / ref, gg / ref, gb / ref)
    end
end

function _stage_white_balance!(
    mosaic::Matrix{Float32},
    pat::NTuple{4, UInt8},
    gains::NTuple{3, Float32},
)
    h, w = size(mosaic)
    g00 = gains[Int(pat[1]) + 1]
    g01 = gains[Int(pat[2]) + 1]
    g10 = gains[Int(pat[3]) + 1]
    g11 = gains[Int(pat[4]) + 1]

    Threads.@threads for c in 1:w
        odd_c = (c & 1) == 1
        ge = odd_c ? g00 : g01
        go = odd_c ? g10 : g11
        @inbounds begin
            r = 1
            while r + 1 <= h
                mosaic[r, c]     = clamp(mosaic[r, c] * ge, 0.0f0, 1.0f0)
                mosaic[r + 1, c] = clamp(mosaic[r + 1, c] * go, 0.0f0, 1.0f0)
                r += 2
            end
            if r <= h
                mosaic[r, c] = clamp(mosaic[r, c] * ge, 0.0f0, 1.0f0)
            end
        end
    end
    return mosaic
end

# --- Stage 3: Demosaicing (:half, :bilinear, :malvar) ---

function _demosaic_half(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    h, w = size(mosaic)
    out_h = max(1, h ÷ 2)
    out_w = max(1, w ÷ 2)
    rgb = Array{Float32, 3}(undef, out_h, out_w, 3)

    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    r_rp, r_cp   = ch_to_phase[1]
    g1_rp, g1_cp = ch_to_phase[2]
    g2_rp, g2_cp = ch_to_phase[3]
    b_rp, b_cp   = ch_to_phase[4]

    Threads.@threads for ox in 1:out_w
        c0 = 2 * (ox - 1)
        @inbounds for oy in 1:out_h
            r0 = 2 * (oy - 1)
            rgb[oy, ox, 1] = mosaic[r0 + r_rp, c0 + r_cp]
            rgb[oy, ox, 2] = 0.5f0 * (mosaic[r0 + g1_rp, c0 + g1_cp] + mosaic[r0 + g2_rp, c0 + g2_cp])
            rgb[oy, ox, 3] = mosaic[r0 + b_rp, c0 + b_cp]
        end
    end
    return rgb
end

@inline function _mirror_bayer(idx::Int, n::Int)::Int
    # Parity-preserving mirror reflection inside [1, n]
    if idx < 1
        return min(n, 2 - idx)
    elseif idx > n
        return max(1, 2 * n - idx)
    end
    return idx
end

function _demosaic_bilinear(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    h, w = size(mosaic)
    rgb = Array{Float32, 3}(undef, h, w, 3)
    phase_to_ch, _, _ = _cfa_phase_maps(pat)
    p11 = phase_to_ch[1, 1]
    p21 = phase_to_ch[2, 1]
    p12 = phase_to_ch[1, 2]
    p22 = phase_to_ch[2, 2]

    # Fast zero-branch interior
    if h >= 3 && w >= 3
        Threads.@threads for c in 2:(w - 1)
            odd_c = (c & 1) == 1
            ch_e = odd_c ? p11 : p12
            ch_o = odd_c ? p21 : p22
            @inbounds for r in 2:(h - 1)
                ch = (r & 1) == 1 ? ch_e : ch_o
                v = mosaic[r, c]
                if ch == 1 # R
                    rgb[r, c, 1] = v
                    rgb[r, c, 2] = 0.25f0 * (mosaic[r - 1, c] + mosaic[r + 1, c] + mosaic[r, c - 1] + mosaic[r, c + 1])
                    rgb[r, c, 3] = 0.25f0 * (mosaic[r - 1, c - 1] + mosaic[r - 1, c + 1] + mosaic[r + 1, c - 1] + mosaic[r + 1, c + 1])
                elseif ch == 4 # B
                    rgb[r, c, 1] = 0.25f0 * (mosaic[r - 1, c - 1] + mosaic[r - 1, c + 1] + mosaic[r + 1, c - 1] + mosaic[r + 1, c + 1])
                    rgb[r, c, 2] = 0.25f0 * (mosaic[r - 1, c] + mosaic[r + 1, c] + mosaic[r, c - 1] + mosaic[r, c + 1])
                    rgb[r, c, 3] = v
                elseif ch == 2 # G1 (on R row, B col)
                    rgb[r, c, 1] = 0.5f0 * (mosaic[r, c - 1] + mosaic[r, c + 1])
                    rgb[r, c, 2] = v
                    rgb[r, c, 3] = 0.5f0 * (mosaic[r - 1, c] + mosaic[r + 1, c])
                else # ch == 3: G2 (on B row, R col)
                    rgb[r, c, 1] = 0.5f0 * (mosaic[r - 1, c] + mosaic[r + 1, c])
                    rgb[r, c, 2] = v
                    rgb[r, c, 3] = 0.5f0 * (mosaic[r, c - 1] + mosaic[r, c + 1])
                end
            end
        end
    end

    # 1-pixel border with parity-preserving mirror
    @inbounds for r in 1:h, c in 1:w
        (2 <= r <= h - 1 && 2 <= c <= w - 1) && continue
        ch = phase_to_ch[((r - 1) & 1) + 1, ((c - 1) & 1) + 1]
        rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        v = mosaic[r, c]
        if ch == 1
            rgb[r, c, 1] = v
            rgb[r, c, 2] = 0.25f0 * (mosaic[rm1, c] + mosaic[rp1, c] + mosaic[r, cm1] + mosaic[r, cp1])
            rgb[r, c, 3] = 0.25f0 * (mosaic[rm1, cm1] + mosaic[rm1, cp1] + mosaic[rp1, cm1] + mosaic[rp1, cp1])
        elseif ch == 4
            rgb[r, c, 1] = 0.25f0 * (mosaic[rm1, cm1] + mosaic[rm1, cp1] + mosaic[rp1, cm1] + mosaic[rp1, cp1])
            rgb[r, c, 2] = 0.25f0 * (mosaic[rm1, c] + mosaic[rp1, c] + mosaic[r, cm1] + mosaic[r, cp1])
            rgb[r, c, 3] = v
        elseif ch == 2
            rgb[r, c, 1] = 0.5f0 * (mosaic[r, cm1] + mosaic[r, cp1])
            rgb[r, c, 2] = v
            rgb[r, c, 3] = 0.5f0 * (mosaic[rm1, c] + mosaic[rp1, c])
        else
            rgb[r, c, 1] = 0.5f0 * (mosaic[rm1, c] + mosaic[rp1, c])
            rgb[r, c, 2] = v
            rgb[r, c, 3] = 0.5f0 * (mosaic[r, cm1] + mosaic[r, cp1])
        end
    end

    return rgb
end

function _demosaic_malvar(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    # Malvar, He, Cutler (ICASSP 2004): 5x5 gradient-corrected linear interpolation
    h, w = size(mosaic)
    if h < 5 || w < 5
        return _demosaic_bilinear(mosaic, pat)
    end

    rgb = Array{Float32, 3}(undef, h, w, 3)
    phase_to_ch, _, _ = _cfa_phase_maps(pat)
    p11 = phase_to_ch[1, 1]
    p21 = phase_to_ch[2, 1]
    p12 = phase_to_ch[1, 2]
    p22 = phase_to_ch[2, 2]

    # Hot interior loop: r in 3:(h-2), c in 3:(w-2)
    Threads.@threads for c in 3:(w - 2)
        odd_c = (c & 1) == 1
        ch_e = odd_c ? p11 : p12
        ch_o = odd_c ? p21 : p22
        @inbounds for r in 3:(h - 2)
            ch = (r & 1) == 1 ? ch_e : ch_o
            c0 = mosaic[r, c]

            if ch == 1 || ch == 4
                # Center is R (ch==1) or B (ch==4)
                n_orth = mosaic[r - 1, c] + mosaic[r + 1, c] + mosaic[r, c - 1] + mosaic[r, c + 1]
                n_diag = mosaic[r - 1, c - 1] + mosaic[r - 1, c + 1] + mosaic[r + 1, c - 1] + mosaic[r + 1, c + 1]
                n_card2 = mosaic[r - 2, c] + mosaic[r + 2, c] + mosaic[r, c - 2] + mosaic[r, c + 2]

                # G at R/B: (4*c0 + 2*n_orth - n_card2) / 8
                g_val = clamp((4.0f0 * c0 + 2.0f0 * n_orth - n_card2) * 0.125f0, 0.0f0, 1.0f0)
                # Opposite color (B at R, or R at B): (6*c0 + 2*n_diag - 1.5*n_card2) / 8
                opp_val = clamp((6.0f0 * c0 + 2.0f0 * n_diag - 1.5f0 * n_card2) * 0.125f0, 0.0f0, 1.0f0)

                if ch == 1 # R
                    rgb[r, c, 1] = c0
                    rgb[r, c, 2] = g_val
                    rgb[r, c, 3] = opp_val
                else # B
                    rgb[r, c, 1] = opp_val
                    rgb[r, c, 2] = g_val
                    rgb[r, c, 3] = c0
                end
            else
                # Center is G1 (ch==2: R horizontal, B vertical) or G2 (ch==3: R vertical, B horizontal)
                n_diag = mosaic[r - 1, c - 1] + mosaic[r - 1, c + 1] + mosaic[r + 1, c - 1] + mosaic[r + 1, c + 1]
                h1 = mosaic[r, c - 1] + mosaic[r, c + 1]
                v1 = mosaic[r - 1, c] + mosaic[r + 1, c]
                h2 = mosaic[r, c - 2] + mosaic[r, c + 2]
                v2 = mosaic[r - 2, c] + mosaic[r + 2, c]

                # Horizontal target color: (5*c0 + 4*h1 - n_diag - h2 + 0.5*v2) / 8
                h_val = clamp((5.0f0 * c0 + 4.0f0 * h1 - n_diag - h2 + 0.5f0 * v2) * 0.125f0, 0.0f0, 1.0f0)
                # Vertical target color:   (5*c0 + 4*v1 - n_diag - v2 + 0.5*h2) / 8
                v_val = clamp((5.0f0 * c0 + 4.0f0 * v1 - n_diag - v2 + 0.5f0 * h2) * 0.125f0, 0.0f0, 1.0f0)

                if ch == 2 # G1: R horizontal, B vertical
                    rgb[r, c, 1] = h_val
                    rgb[r, c, 2] = c0
                    rgb[r, c, 3] = v_val
                else # G2: R vertical, B horizontal
                    rgb[r, c, 1] = v_val
                    rgb[r, c, 2] = c0
                    rgb[r, c, 3] = h_val
                end
            end
        end
    end

    # 2-pixel border handled with exact parity-preserving mirror
    @inbounds for r in 1:h, c in 1:w
        (3 <= r <= h - 2 && 3 <= c <= w - 2) && continue
        ch = phase_to_ch[((r - 1) & 1) + 1, ((c - 1) & 1) + 1]
        rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
        rm2 = _mirror_bayer(r - 2, h); rp2 = _mirror_bayer(r + 2, h)
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm2 = _mirror_bayer(c - 2, w); cp2 = _mirror_bayer(c + 2, w)
        c0 = mosaic[r, c]

        if ch == 1 || ch == 4
            n_orth = mosaic[rm1, c] + mosaic[rp1, c] + mosaic[r, cm1] + mosaic[r, cp1]
            n_diag = mosaic[rm1, cm1] + mosaic[rm1, cp1] + mosaic[rp1, cm1] + mosaic[rp1, cp1]
            n_card2 = mosaic[rm2, c] + mosaic[rp2, c] + mosaic[r, cm2] + mosaic[r, cp2]
            g_val = clamp((4.0f0 * c0 + 2.0f0 * n_orth - n_card2) * 0.125f0, 0.0f0, 1.0f0)
            opp_val = clamp((6.0f0 * c0 + 2.0f0 * n_diag - 1.5f0 * n_card2) * 0.125f0, 0.0f0, 1.0f0)
            if ch == 1
                rgb[r, c, 1] = c0; rgb[r, c, 2] = g_val; rgb[r, c, 3] = opp_val
            else
                rgb[r, c, 1] = opp_val; rgb[r, c, 2] = g_val; rgb[r, c, 3] = c0
            end
        else
            n_diag = mosaic[rm1, cm1] + mosaic[rm1, cp1] + mosaic[rp1, cm1] + mosaic[rp1, cp1]
            h1 = mosaic[r, cm1] + mosaic[r, cp1]
            v1 = mosaic[rm1, c] + mosaic[rp1, c]
            h2 = mosaic[r, cm2] + mosaic[r, cp2]
            v2 = mosaic[rm2, c] + mosaic[rp2, c]
            h_val = clamp((5.0f0 * c0 + 4.0f0 * h1 - n_diag - h2 + 0.5f0 * v2) * 0.125f0, 0.0f0, 1.0f0)
            v_val = clamp((5.0f0 * c0 + 4.0f0 * v1 - n_diag - v2 + 0.5f0 * h2) * 0.125f0, 0.0f0, 1.0f0)
            if ch == 2
                rgb[r, c, 1] = h_val; rgb[r, c, 2] = c0; rgb[r, c, 3] = v_val
            else
                rgb[r, c, 1] = v_val; rgb[r, c, 2] = c0; rgb[r, c, 3] = h_val
            end
        end
    end

    return rgb
end

# Fast branch-free 9-element median sorting network (zero heap allocations)
@inline function _swap2(a::Float32, b::Float32)
    return a < b ? (a, b) : (b, a)
end

@inline function _median9(
    x1::Float32, x2::Float32, x3::Float32,
    x4::Float32, x5::Float32, x6::Float32,
    x7::Float32, x8::Float32, x9::Float32,
)::Float32
    x2, x3 = _swap2(x2, x3); x5, x6 = _swap2(x5, x6); x8, x9 = _swap2(x8, x9)
    x1, x2 = _swap2(x1, x2); x4, x5 = _swap2(x4, x5); x7, x8 = _swap2(x7, x8)
    x2, x3 = _swap2(x2, x3); x5, x6 = _swap2(x5, x6); x8, x9 = _swap2(x8, x9)
    x1, x4 = _swap2(x1, x4); x4, x7 = _swap2(x4, x7); x1, x4 = _swap2(x1, x4)
    x2, x5 = _swap2(x2, x5); x5, x8 = _swap2(x5, x8); x2, x5 = _swap2(x2, x5)
    x3, x6 = _swap2(x3, x6); x6, x9 = _swap2(x6, x9); x3, x6 = _swap2(x3, x6)
    x3, x5 = _swap2(x3, x5); x5, x7 = _swap2(x5, x7); x3, x5 = _swap2(x3, x5)
    return x5
end

# --- Stage 3d: Hamilton-Adams Directional + Color-Difference Median (Adobe DNG SDK / Classic ACR Style) ---

function _ha_green_pass!(
    G::Matrix{Float32},
    mosaic::Matrix{Float32},
    phase_to_ch::Matrix{Int},
)
    h, w = size(mosaic)
    eps = 1.0f-5
    Threads.@threads for c in 1:w
        cp = ((c - 1) & 1) + 1
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm2 = _mirror_bayer(c - 2, w); cp2 = _mirror_bayer(c + 2, w)
        @inbounds for r in 1:h
            ch = phase_to_ch[((r - 1) & 1) + 1, cp]
            if ch == 2 || ch == 3
                G[r, c] = mosaic[r, c]
            else
                rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
                rm2 = _mirror_bayer(r - 2, h); rp2 = _mirror_bayer(r + 2, h)
                c0 = mosaic[r, c]
                gw = mosaic[r, cm1]; ge = mosaic[r, cp1]
                gn = mosaic[rm1, c]; gs = mosaic[rp1, c]
                cw = mosaic[r, cm2]; ce = mosaic[r, cp2]
                cn = mosaic[rm2, c]; cs = mosaic[rp2, c]

                dh = abs(gw - ge) + abs(2.0f0 * c0 - cw - ce)
                dv = abs(gn - gs) + abs(2.0f0 * c0 - cn - cs)
                gh = 0.5f0 * (gw + ge) + 0.25f0 * (2.0f0 * c0 - cw - ce)
                gv = 0.5f0 * (gn + gs) + 0.25f0 * (2.0f0 * c0 - cn - cs)

                wh = 1.0f0 / ((dh + eps) * (dh + eps))
                wv = 1.0f0 / ((dv + eps) * (dv + eps))
                g_est = (wh * gh + wv * gv) / (wh + wv)
                G[r, c] = clamp(g_est, 0.0f0, 1.0f0)
            end
        end
    end
    return G
end

function _ha_chroma_pass!(
    dR::Matrix{Float32},
    dB::Matrix{Float32},
    mosaic::Matrix{Float32},
    G::Matrix{Float32},
    phase_to_ch::Matrix{Int},
)
    h, w = size(mosaic)
    eps = 1.0f-5
    Threads.@threads for c in 1:w
        cp = ((c - 1) & 1) + 1
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        @inbounds for r in 1:h
            ch = phase_to_ch[((r - 1) & 1) + 1, cp]
            rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
            g0 = G[r, c]
            if ch == 1 # R site: R known, B via diagonal directional color-diff
                dR[r, c] = mosaic[r, c] - g0
                b_nw = mosaic[rm1, cm1]; g_nw = G[rm1, cm1]
                b_se = mosaic[rp1, cp1]; g_se = G[rp1, cp1]
                b_ne = mosaic[rm1, cp1]; g_ne = G[rm1, cp1]
                b_sw = mosaic[rp1, cm1]; g_sw = G[rp1, cm1]
                d_nw = abs(b_nw - b_se) + abs(2.0f0 * g0 - g_nw - g_se)
                d_ne = abs(b_ne - b_sw) + abs(2.0f0 * g0 - g_ne - g_sw)
                w_nw = 1.0f0 / ((d_nw + eps) * (d_nw + eps))
                w_ne = 1.0f0 / ((d_ne + eps) * (d_ne + eps))
                cd_nw = 0.5f0 * ((b_nw - g_nw) + (b_se - g_se))
                cd_ne = 0.5f0 * ((b_ne - g_ne) + (b_sw - g_sw))
                dB[r, c] = (w_nw * cd_nw + w_ne * cd_ne) / (w_nw + w_ne)
            elseif ch == 4 # B site: B known, R via diagonal directional color-diff
                dB[r, c] = mosaic[r, c] - g0
                r_nw = mosaic[rm1, cm1]; g_nw = G[rm1, cm1]
                r_se = mosaic[rp1, cp1]; g_se = G[rp1, cp1]
                r_ne = mosaic[rm1, cp1]; g_ne = G[rm1, cp1]
                r_sw = mosaic[rp1, cm1]; g_sw = G[rp1, cm1]
                d_nw = abs(r_nw - r_se) + abs(2.0f0 * g0 - g_nw - g_se)
                d_ne = abs(r_ne - r_sw) + abs(2.0f0 * g0 - g_ne - g_sw)
                w_nw = 1.0f0 / ((d_nw + eps) * (d_nw + eps))
                w_ne = 1.0f0 / ((d_ne + eps) * (d_ne + eps))
                cd_nw = 0.5f0 * ((r_nw - g_nw) + (r_se - g_se))
                cd_ne = 0.5f0 * ((r_ne - g_ne) + (r_sw - g_sw))
                dR[r, c] = (w_nw * cd_nw + w_ne * cd_ne) / (w_nw + w_ne)
            elseif ch == 2 # G1: R horizontal, B vertical
                dR[r, c] = 0.5f0 * ((mosaic[r, cm1] - G[r, cm1]) + (mosaic[r, cp1] - G[r, cp1]))
                dB[r, c] = 0.5f0 * ((mosaic[rm1, c] - G[rm1, c]) + (mosaic[rp1, c] - G[rp1, c]))
            else # G2: R vertical, B horizontal
                dR[r, c] = 0.5f0 * ((mosaic[rm1, c] - G[rm1, c]) + (mosaic[rp1, c] - G[rp1, c]))
                dB[r, c] = 0.5f0 * ((mosaic[r, cm1] - G[r, cm1]) + (mosaic[r, cp1] - G[r, cp1]))
            end
        end
    end
    return nothing
end

function _ha_median_assemble!(
    rgb::Array{Float32, 3},
    G::Matrix{Float32},
    dR::Matrix{Float32},
    dB::Matrix{Float32},
)
    h, w = size(G)
    Threads.@threads for c in 1:w
        cm1 = max(1, c - 1); cp1 = min(w, c + 1)
        @inbounds for r in 1:h
            rm1 = max(1, r - 1); rp1 = min(h, r + 1)
            g0 = G[r, c]
            mdR = _median9(
                dR[rm1, cm1], dR[rm1, c], dR[rm1, cp1],
                dR[r,   cm1], dR[r,   c], dR[r,   cp1],
                dR[rp1, cm1], dR[rp1, c], dR[rp1, cp1],
            )
            mdB = _median9(
                dB[rm1, cm1], dB[rm1, c], dB[rm1, cp1],
                dB[r,   cm1], dB[r,   c], dB[r,   cp1],
                dB[rp1, cm1], dB[rp1, c], dB[rp1, cp1],
            )
            rgb[r, c, 1] = clamp(g0 + mdR, 0.0f0, 1.0f0)
            rgb[r, c, 2] = g0
            rgb[r, c, 3] = clamp(g0 + mdB, 0.0f0, 1.0f0)
        end
    end
    return rgb
end

function _demosaic_hamilton_adams(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    h, w = size(mosaic)
    phase_to_ch, _, _ = _cfa_phase_maps(pat)
    G = Matrix{Float32}(undef, h, w)
    dR = Matrix{Float32}(undef, h, w)
    dB = Matrix{Float32}(undef, h, w)
    rgb = Array{Float32, 3}(undef, h, w, 3)

    _ha_green_pass!(G, mosaic, phase_to_ch)
    _ha_chroma_pass!(dR, dB, mosaic, G, phase_to_ch)
    _ha_median_assemble!(rgb, G, dR, dB)
    return rgb
end

# --- Stage 3e: RCD — Ratio-Corrected Demosaicing (Sanz Rodriguez 2017; Capture One-Style Crisp Detail) ---

function _rcd_lowpass_and_vh!(
    LP::Matrix{Float32},
    VH_raw::Matrix{Float32},
    mosaic::Matrix{Float32},
)
    h, w = size(mosaic)
    eps = 1.0f-10
    # Step 1a: Bayer-balanced 3x3 low-pass filter [1 2 1; 2 4 2; 1 2 1] / 16
    Threads.@threads for c in 1:w
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        @inbounds for r in 1:h
            rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
            LP[r, c] = 0.0625f0 * (
                4.0f0 * mosaic[r, c] +
                2.0f0 * (mosaic[rm1, c] + mosaic[rp1, c] + mosaic[r, cm1] + mosaic[r, cp1]) +
                mosaic[rm1, cm1] + mosaic[rm1, cp1] + mosaic[rp1, cm1] + mosaic[rp1, cp1]
            )
        end
    end

    # Step 1b: 5x5 V/H directional discrimination (Sanz Rodriguez RCD)
    Threads.@threads for c in 1:w
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm2 = _mirror_bayer(c - 2, w); cp2 = _mirror_bayer(c + 2, w)
        @inbounds for r in 1:h
            rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
            rm2 = _mirror_bayer(r - 2, h); rp2 = _mirror_bayer(r + 2, h)
            c0 = mosaic[r, c]

            # Vertical and horizontal second-order cross-channel directional energy
            v_cent = 4.0f0 * c0 - 2.0f0 * (mosaic[rm1, c] + mosaic[rp1, c]) - (mosaic[rm2, c] + mosaic[rp2, c])
            v_left = mosaic[rm1, cm1] - 2.0f0 * mosaic[r, cm1] + mosaic[rp1, cm1]
            v_rght = mosaic[rm1, cp1] - 2.0f0 * mosaic[r, cp1] + mosaic[rp1, cp1]
            v_stat = max(eps, v_cent * v_cent + 0.5f0 * (v_left * v_left + v_rght * v_rght))

            h_cent = 4.0f0 * c0 - 2.0f0 * (mosaic[r, cm1] + mosaic[r, cp1]) - (mosaic[r, cm2] + mosaic[r, cp2])
            h_top  = mosaic[rm1, cm1] - 2.0f0 * mosaic[rm1, c] + mosaic[rm1, cp1]
            h_bot  = mosaic[rp1, cm1] - 2.0f0 * mosaic[rp1, c] + mosaic[rp1, cp1]
            h_stat = max(eps, h_cent * h_cent + 0.5f0 * (h_top * h_top + h_bot * h_bot))

            # VH_raw close to 1.0 => vertical variation high => interpolate HORIZONTALLY
            # VH_raw close to 0.0 => horizontal variation high => interpolate VERTICALLY
            VH_raw[r, c] = v_stat / (v_stat + h_stat)
        end
    end
    return nothing
end

function _rcd_smooth_vh!(VH::Matrix{Float32}, VH_raw::Matrix{Float32})
    h, w = size(VH_raw)
    Threads.@threads for c in 1:w
        cm1 = max(1, c - 1); cp1 = min(w, c + 1)
        @inbounds for r in 1:h
            rm1 = max(1, r - 1); rp1 = min(h, r + 1)
            VH[r, c] = 0.0625f0 * (
                4.0f0 * VH_raw[r, c] +
                2.0f0 * (VH_raw[rm1, c] + VH_raw[rp1, c] + VH_raw[r, cm1] + VH_raw[r, cp1]) +
                VH_raw[rm1, cm1] + VH_raw[rm1, cp1] + VH_raw[rp1, cm1] + VH_raw[rp1, cp1]
            )
        end
    end
    return VH
end

function _rcd_green_pass!(
    G::Matrix{Float32},
    mosaic::Matrix{Float32},
    LP::Matrix{Float32},
    VH::Matrix{Float32},
    phase_to_ch::Matrix{Int},
)
    h, w = size(mosaic)
    eps = 1.0f-5
    Threads.@threads for c in 1:w
        cp = ((c - 1) & 1) + 1
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm2 = _mirror_bayer(c - 2, w); cp2 = _mirror_bayer(c + 2, w)
        cm3 = _mirror_bayer(c - 3, w); cp3 = _mirror_bayer(c + 3, w)
        @inbounds for r in 1:h
            ch = phase_to_ch[((r - 1) & 1) + 1, cp]
            if ch == 2 || ch == 3
                G[r, c] = mosaic[r, c]
            else
                rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
                rm2 = _mirror_bayer(r - 2, h); rp2 = _mirror_bayer(r + 2, h)
                rm3 = _mirror_bayer(r - 3, h); rp3 = _mirror_bayer(r + 3, h)

                c0 = mosaic[r, c]
                gn = mosaic[rm1, c]; gs = mosaic[rp1, c]
                gw = mosaic[r, cm1]; ge = mosaic[r, cp1]
                cn = mosaic[rm2, c]; cs = mosaic[rp2, c]
                cw = mosaic[r, cm2]; ce = mosaic[r, cp2]

                # One-sided directional gradients prevent halo/overshoot across sharp silhouettes
                n_grad = eps + abs(gn - gs) + abs(c0 - cn) + abs(gn - mosaic[rm3, c]) +
                         0.5f0 * abs(mosaic[rm1, cm1] - mosaic[rm1, cp1])
                s_grad = eps + abs(gs - gn) + abs(c0 - cs) + abs(gs - mosaic[rp3, c]) +
                         0.5f0 * abs(mosaic[rp1, cm1] - mosaic[rp1, cp1])
                w_grad = eps + abs(gw - ge) + abs(c0 - cw) + abs(gw - mosaic[r, cm3]) +
                         0.5f0 * abs(mosaic[rm1, cm1] - mosaic[rp1, cm1])
                e_grad = eps + abs(ge - gw) + abs(c0 - ce) + abs(ge - mosaic[r, cp3]) +
                         0.5f0 * abs(mosaic[rm1, cp1] - mosaic[rp1, cp1])

                # Low-pass ratio correction term (stabilized in deep shadows)
                lp0 = LP[r, c]
                lp_n = LP[rm1, c]; lp_s = LP[rp1, c]
                lp_w = LP[r, cm1]; lp_e = LP[r, cp1]

                # Directional ratio-corrected estimates (blending additive & multiplicative via LP)
                n_est = gn * (1.0f0 + clamp((lp0 - lp_n) / (lp_n + 0.05f0), -0.5f0, 0.5f0)) + 0.25f0 * (c0 - cn)
                s_est = gs * (1.0f0 + clamp((lp0 - lp_s) / (lp_s + 0.05f0), -0.5f0, 0.5f0)) + 0.25f0 * (c0 - cs)
                w_est = gw * (1.0f0 + clamp((lp0 - lp_w) / (lp_w + 0.05f0), -0.5f0, 0.5f0)) + 0.25f0 * (c0 - cw)
                e_est = ge * (1.0f0 + clamp((lp0 - lp_e) / (lp_e + 0.05f0), -0.5f0, 0.5f0)) + 0.25f0 * (c0 - ce)

                # Weight inversely by one-sided gradient
                v_est = (s_grad * n_est + n_grad * s_est) / (n_grad + s_grad)
                h_est = (e_grad * w_est + w_grad * e_est) / (w_grad + e_grad)

                vh = VH[r, c]
                g_val = vh * h_est + (1.0f0 - vh) * v_est
                G[r, c] = clamp(g_val, 0.0f0, 1.0f0)
            end
        end
    end
    return G
end

function _rcd_rb_at_rb_pass!(
    R::Matrix{Float32},
    B::Matrix{Float32},
    mosaic::Matrix{Float32},
    G::Matrix{Float32},
    phase_to_ch::Matrix{Int},
)
    h, w = size(mosaic)
    eps = 1.0f-5
    # Step 3: Populate R at B sites and B at R sites via one-sided diagonal PQ gradients
    Threads.@threads for c in 1:w
        cp = ((c - 1) & 1) + 1
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm2 = _mirror_bayer(c - 2, w); cp2 = _mirror_bayer(c + 2, w)
        cm3 = _mirror_bayer(c - 3, w); cp3 = _mirror_bayer(c + 3, w)
        @inbounds for r in 1:h
            ch = phase_to_ch[((r - 1) & 1) + 1, cp]
            if ch == 1 || ch == 4
                rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
                rm2 = _mirror_bayer(r - 2, h); rp2 = _mirror_bayer(r + 2, h)
                rm3 = _mirror_bayer(r - 3, h); rp3 = _mirror_bayer(r + 3, h)

                g0 = G[r, c]
                c0 = mosaic[r, c]

                # 4 diagonal neighbors of the opposite color
                d_nw = mosaic[rm1, cm1] - G[rm1, cm1]
                d_se = mosaic[rp1, cp1] - G[rp1, cp1]
                d_ne = mosaic[rm1, cp1] - G[rm1, cp1]
                d_sw = mosaic[rp1, cm1] - G[rp1, cm1]

                # Diagonal PQ (NW-SE vs NE-SW) directional discrimination
                p_stat = eps + abs(mosaic[rm1, cm1] - mosaic[rp1, cp1]) +
                         abs(2.0f0 * g0 - G[rm1, cm1] - G[rp1, cp1]) +
                         abs(2.0f0 * c0 - mosaic[rm2, cm2] - mosaic[rp2, cp2])
                q_stat = eps + abs(mosaic[rm1, cp1] - mosaic[rp1, cm1]) +
                         abs(2.0f0 * g0 - G[rm1, cp1] - G[rp1, cm1]) +
                         abs(2.0f0 * c0 - mosaic[rm2, cp2] - mosaic[rp2, cm2])
                pq_dir = (p_stat * p_stat) / (p_stat * p_stat + q_stat * q_stat)

                # One-sided diagonal gradients
                nw_grad = eps + abs(d_nw - d_se) + abs(c0 - mosaic[rm2, cm2]) + abs(mosaic[rm1, cm1] - mosaic[rm3, cm3])
                se_grad = eps + abs(d_se - d_nw) + abs(c0 - mosaic[rp2, cp2]) + abs(mosaic[rp1, cp1] - mosaic[rp3, cp3])
                ne_grad = eps + abs(d_ne - d_sw) + abs(c0 - mosaic[rm2, cp2]) + abs(mosaic[rm1, cp1] - mosaic[rm3, cp3])
                sw_grad = eps + abs(d_sw - d_ne) + abs(c0 - mosaic[rp2, cm2]) + abs(mosaic[rp1, cm1] - mosaic[rp3, cm3])

                p_est = (se_grad * d_nw + nw_grad * d_se) / (nw_grad + se_grad)
                q_est = (sw_grad * d_ne + ne_grad * d_sw) / (ne_grad + sw_grad)
                opp = clamp(g0 + pq_dir * q_est + (1.0f0 - pq_dir) * p_est, 0.0f0, 1.0f0)

                if ch == 1
                    R[r, c] = c0
                    B[r, c] = opp
                else
                    R[r, c] = opp
                    B[r, c] = c0
                end
            end
        end
    end
    return nothing
end

function _rcd_rb_at_g_pass!(
    rgb::Array{Float32, 3},
    R::Matrix{Float32},
    B::Matrix{Float32},
    G::Matrix{Float32},
    VH::Matrix{Float32},
    phase_to_ch::Matrix{Int},
)
    h, w = size(G)
    eps = 1.0f-5
    # Step 4: Interpolate R & B at G sites using one-sided H/V color-difference gradients + VH_Dir
    Threads.@threads for c in 1:w
        cp = ((c - 1) & 1) + 1
        cm1 = _mirror_bayer(c - 1, w); cp1 = _mirror_bayer(c + 1, w)
        cm3 = _mirror_bayer(c - 3, w); cp3 = _mirror_bayer(c + 3, w)
        @inbounds for r in 1:h
            ch = phase_to_ch[((r - 1) & 1) + 1, cp]
            g0 = G[r, c]
            if ch == 1 || ch == 4
                rgb[r, c, 1] = R[r, c]
                rgb[r, c, 2] = g0
                rgb[r, c, 3] = B[r, c]
            else
                rm1 = _mirror_bayer(r - 1, h); rp1 = _mirror_bayer(r + 1, h)
                rm3 = _mirror_bayer(r - 3, h); rp3 = _mirror_bayer(r + 3, h)
                vh = VH[r, c]

                # R color differences on 4 cardinal neighbors (all R already populated at R and B sites)
                dr_n = R[rm1, c] - G[rm1, c]; dr_s = R[rp1, c] - G[rp1, c]
                dr_w = R[r, cm1] - G[r, cm1]; dr_e = R[r, cp1] - G[r, cp1]
                rn_g = eps + abs(dr_n - dr_s) + abs(R[rm1, c] - R[rm3, c])
                rs_g = eps + abs(dr_s - dr_n) + abs(R[rp1, c] - R[rp3, c])
                rw_g = eps + abs(dr_w - dr_e) + abs(R[r, cm1] - R[r, cm3])
                re_g = eps + abs(dr_e - dr_w) + abs(R[r, cp1] - R[r, cp3])
                dr_v = (rs_g * dr_n + rn_g * dr_s) / (rn_g + rs_g)
                dr_h = (re_g * dr_w + rw_g * dr_e) / (rw_g + re_g)

                # B color differences on 4 cardinal neighbors
                db_n = B[rm1, c] - G[rm1, c]; db_s = B[rp1, c] - G[rp1, c]
                db_w = B[r, cm1] - G[r, cm1]; db_e = B[r, cp1] - G[r, cp1]
                bn_g = eps + abs(db_n - db_s) + abs(B[rm1, c] - B[rm3, c])
                bs_g = eps + abs(db_s - db_n) + abs(B[rp1, c] - B[rp3, c])
                bw_g = eps + abs(db_w - db_e) + abs(B[r, cm1] - B[r, cm3])
                be_g = eps + abs(db_e - db_w) + abs(B[r, cp1] - B[r, cp3])
                db_v = (bs_g * db_n + bn_g * db_s) / (bn_g + bs_g)
                db_h = (be_g * db_w + bw_g * db_e) / (bw_g + be_g)

                rgb[r, c, 1] = clamp(g0 + vh * dr_h + (1.0f0 - vh) * dr_v, 0.0f0, 1.0f0)
                rgb[r, c, 2] = g0
                rgb[r, c, 3] = clamp(g0 + vh * db_h + (1.0f0 - vh) * db_v, 0.0f0, 1.0f0)
            end
        end
    end
    return rgb
end

function _demosaic_rcd(mosaic::Matrix{Float32}, pat::NTuple{4, UInt8})::Array{Float32, 3}
    h, w = size(mosaic)
    phase_to_ch, _, _ = _cfa_phase_maps(pat)
    LP = Matrix{Float32}(undef, h, w)
    VH_raw = Matrix{Float32}(undef, h, w)
    VH = Matrix{Float32}(undef, h, w)
    G = Matrix{Float32}(undef, h, w)
    R = Matrix{Float32}(undef, h, w)
    B = Matrix{Float32}(undef, h, w)
    rgb = Array{Float32, 3}(undef, h, w, 3)

    _rcd_lowpass_and_vh!(LP, VH_raw, mosaic)
    _rcd_smooth_vh!(VH, VH_raw)
    _rcd_green_pass!(G, mosaic, LP, VH, phase_to_ch)
    _rcd_rb_at_rb_pass!(R, B, mosaic, G, phase_to_ch)
    _rcd_rb_at_g_pass!(rgb, R, B, G, VH, phase_to_ch)
    return rgb
end

function _stage_color_matrix!(
    rgb::Array{Float32, 3},
    calib::ColorCalibration,
    color_space::Symbol,
    clamp_upper::Bool,
)
    color_space === :camera_raw && return rgb

    M = color_space === :display_p3 ? calib.camera_to_p3 : calib.camera_to_srgb
    (size(M) == (3, 3) && all(isfinite, M)) || return rgb

    m11 = Float32(M[1, 1]); m12 = Float32(M[1, 2]); m13 = Float32(M[1, 3])
    m21 = Float32(M[2, 1]); m22 = Float32(M[2, 2]); m23 = Float32(M[2, 3])
    m31 = Float32(M[3, 1]); m32 = Float32(M[3, 2]); m33 = Float32(M[3, 3])

    h, w, _ = size(rgb)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            cr = rgb[r, c, 1]
            cg = rgb[r, c, 2]
            cb = rgb[r, c, 3]
            or = m11 * cr + m12 * cg + m13 * cb
            og = m21 * cr + m22 * cg + m23 * cb
            ob = m31 * cr + m32 * cg + m33 * cb
            if clamp_upper
                rgb[r, c, 1] = clamp(or, 0.0f0, 1.0f0)
                rgb[r, c, 2] = clamp(og, 0.0f0, 1.0f0)
                rgb[r, c, 3] = clamp(ob, 0.0f0, 1.0f0)
            else
                rgb[r, c, 1] = max(or, 0.0f0)
                rgb[r, c, 2] = max(og, 0.0f0)
                rgb[r, c, 3] = max(ob, 0.0f0)
            end
        end
    end
    return rgb
end

# --- Stage 5: Exposure & Tone Mapping ---

function _apply_tone_profile!(rgb::Array{Float32, 3}, gain::Float32, lut::Vector{Float32})
    h, w, _ = size(rgb)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            rgb[r, c, 1] = _srgb_oetf_f32(_eval_lut_f32(lut, rgb[r, c, 1] * gain))
            rgb[r, c, 2] = _srgb_oetf_f32(_eval_lut_f32(lut, rgb[r, c, 2] * gain))
            rgb[r, c, 3] = _srgb_oetf_f32(_eval_lut_f32(lut, rgb[r, c, 3] * gain))
        end
    end
    return rgb
end

function _stage_exposure_and_tone!(
    rgb::Array{Float32, 3},
    calib::ColorCalibration,
    params::PipelineParams,
)
    ev = Float32(params.exposure_ev) + (params.apply_baseline_exposure ? Float32(calib.baseline_exposure) : 0.0f0)
    gain = exp2(ev)
    tc = params.tone_curve
    lut = tc === :profile ? _build_tone_curve_lut(calib.profile_tone_curve) : nothing

    h, w, _ = size(rgb)
    if tc === :linear
        Threads.@threads for c in 1:w
            @inbounds for r in 1:h
                rgb[r, c, 1] = clamp(rgb[r, c, 1] * gain, 0.0f0, 1.0f0)
                rgb[r, c, 2] = clamp(rgb[r, c, 2] * gain, 0.0f0, 1.0f0)
                rgb[r, c, 3] = clamp(rgb[r, c, 3] * gain, 0.0f0, 1.0f0)
            end
        end
    elseif tc === :filmic
        Threads.@threads for c in 1:w
            @inbounds for r in 1:h
                rgb[r, c, 1] = _srgb_oetf_f32(_aces_filmic_f32(rgb[r, c, 1] * gain))
                rgb[r, c, 2] = _srgb_oetf_f32(_aces_filmic_f32(rgb[r, c, 2] * gain))
                rgb[r, c, 3] = _srgb_oetf_f32(_aces_filmic_f32(rgb[r, c, 3] * gain))
            end
        end
    elseif tc === :profile && lut !== nothing
        _apply_tone_profile!(rgb, gain, lut)
    else # :srgb (and fallback when :profile has no curve)
        Threads.@threads for c in 1:w
            @inbounds for r in 1:h
                rgb[r, c, 1] = _srgb_oetf_f32(rgb[r, c, 1] * gain)
                rgb[r, c, 2] = _srgb_oetf_f32(rgb[r, c, 2] * gain)
                rgb[r, c, 3] = _srgb_oetf_f32(rgb[r, c, 3] * gain)
            end
        end
    end
    return rgb
end

function _apply_default_crop(
    rgb::Array{Float32, 3},
    raw::RawSensorData,
    calib::ColorCalibration,
)::Array{Float32, 3}
    calib.default_crop_size === nothing && return rgb
    cur_h, cur_w, _ = size(rgb)
    ox_full, oy_full = calib.default_crop_origin
    cw_full, ch_full = calib.default_crop_size
    (cw_full > 0.0 && ch_full > 0.0) || return rgb

    sx = Float64(cur_w) / Float64(max(raw.width, 1))
    sy = Float64(cur_h) / Float64(max(raw.height, 1))

    c0 = clamp(round(Int, ox_full * sx) + 1, 1, cur_w)
    r0 = clamp(round(Int, oy_full * sy) + 1, 1, cur_h)
    cw = clamp(round(Int, cw_full * sx), 1, cur_w - c0 + 1)
    ch = clamp(round(Int, ch_full * sy), 1, cur_h - r0 + 1)

    if r0 == 1 && c0 == 1 && ch == cur_h && cw == cur_w
        return rgb
    end
    return copy(@view rgb[r0:(r0 + ch - 1), c0:(c0 + cw - 1), :])
end

"""
    _apply_orientation(img::Array{Float32, 3}, orientation::Int) -> Array{Float32, 3}

Applies TIFF/EXIF Orientation tag (1..8) to an `(H, W, 3)` image so Pure-Julia output
matches LibRaw Reference and upright viewing geometry.
"""
function _apply_orientation(img::Array{Float32, 3}, orientation::Int)::Array{Float32, 3}
    (orientation <= 1 || orientation > 8) && return img
    h, w, _ = size(img)
    if orientation == 2 # Flip horizontal
        out = Array{Float32, 3}(undef, h, w, 3)
        let out = out
            Threads.@threads for c in 1:w
                sc = w - c + 1
                @inbounds for r in 1:h
                    out[r, c, 1] = img[r, sc, 1]
                    out[r, c, 2] = img[r, sc, 2]
                    out[r, c, 3] = img[r, sc, 3]
                end
            end
        end
        return out
    elseif orientation == 3 # Rotate 180
        out = Array{Float32, 3}(undef, h, w, 3)
        let out = out
            Threads.@threads for c in 1:w
                sc = w - c + 1
                @inbounds for r in 1:h
                    sr = h - r + 1
                    out[r, c, 1] = img[sr, sc, 1]
                    out[r, c, 2] = img[sr, sc, 2]
                    out[r, c, 3] = img[sr, sc, 3]
                end
            end
        end
        return out
    elseif orientation == 4 # Flip vertical
        out = Array{Float32, 3}(undef, h, w, 3)
        let out = out
            Threads.@threads for c in 1:w
                @inbounds for r in 1:h
                    sr = h - r + 1
                    out[r, c, 1] = img[sr, c, 1]
                    out[r, c, 2] = img[sr, c, 2]
                    out[r, c, 3] = img[sr, c, 3]
                end
            end
        end
        return out
    elseif orientation == 5 # Transpose
        out = Array{Float32, 3}(undef, w, h, 3)
        let out = out
            Threads.@threads for r in 1:h
                @inbounds for c in 1:w
                    out[c, r, 1] = img[r, c, 1]
                    out[c, r, 2] = img[r, c, 2]
                    out[c, r, 3] = img[r, c, 3]
                end
            end
        end
        return out
    elseif orientation == 6 # Rotate 90 CW
        out = Array{Float32, 3}(undef, w, h, 3)
        let out = out
            Threads.@threads for r in 1:h
                dc = h - r + 1
                @inbounds for c in 1:w
                    out[c, dc, 1] = img[r, c, 1]
                    out[c, dc, 2] = img[r, c, 2]
                    out[c, dc, 3] = img[r, c, 3]
                end
            end
        end
        return out
    elseif orientation == 7 # Transverse
        out = Array{Float32, 3}(undef, w, h, 3)
        let out = out
            Threads.@threads for r in 1:h
                dc = h - r + 1
                @inbounds for c in 1:w
                    dr = w - c + 1
                    out[dr, dc, 1] = img[r, c, 1]
                    out[dr, dc, 2] = img[r, c, 2]
                    out[dr, dc, 3] = img[r, c, 3]
                end
            end
        end
        return out
    elseif orientation == 8 # Rotate 270 CW (90 CCW)
        out = Array{Float32, 3}(undef, w, h, 3)
        let out = out
            Threads.@threads for r in 1:h
                @inbounds for c in 1:w
                    dr = w - c + 1
                    out[dr, r, 1] = img[r, c, 1]
                    out[dr, r, 2] = img[r, c, 2]
                    out[dr, r, 3] = img[r, c, 3]
                end
            end
        end
        return out
    end
    return img
end

"""
    run_pipeline(raw::RawSensorData, calib::ColorCalibration, params::PipelineParams=PipelineParams()) -> PipelineResult

Executes the educational step-by-step pure-Julia raw conversion pipeline up to `params.stage`
(`:raw_norm`, `:white_balance`, `:demosaic`, `:color_matrix`, or `:final`), recording accurate
per-stage timings and 256-bin RGB output histograms.
"""
function _run_pipeline_monochrome(
    raw::RawSensorData,
    calib::ColorCalibration,
    params::PipelineParams,
    rx0::Int, ry0::Int, rw0::Int, rh0::Int,
    cropped_at_stage1::Bool,
    should_orient::Bool,
    t_total_start::UInt64,
)::PipelineResult
    timings = Pair{String, Float64}[]
    sensor_h, sensor_w = size(raw.raw)

    # Stage 1: Linearize + Black/White Normalization (box-averaged if preview_max_dim > 0)
    t0 = time_ns()
    plane = _stage_normalize_mono(raw, calib, rx0, ry0, rw0, rh0, params.preview_max_dim)
    push!(timings, "normalize" => (time_ns() - t0) / 1.0e6)

    if params.stage === :raw_norm
        img = _mono_to_visual_rgb(plane, true)
        should_orient && (img = _apply_orientation(img, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), params.stage, :none, timings, total_ms, hr, hg, hb)
    end

    # Stage 2: White Balance (bypassed — monochrome sensor has a single luminance channel)
    push!(timings, "white_balance (bypassed — mono)" => 0.0)
    if params.stage === :white_balance
        img = _mono_to_visual_rgb(plane, true)
        should_orient && (img = _apply_orientation(img, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), params.stage, :none, timings, total_ms, hr, hg, hb)
    end

    # Stage 3: Demosaicing (bypassed — no Bayer CFA, full native luminance resolution preserved)
    push!(timings, "demosaic (bypassed — mono)" => 0.0)

    # Optional Stage 3b: DNG OpcodeList Geometric Warp (single luminance plane)
    if params.apply_warp && params.crop_rect === nothing
        warps = _extract_warp_opcodes(calib.opcodes)
        if !isempty(warps)
            t_w = time_ns()
            mh, mw = size(plane)
            plane = _warp_mono_image(
                plane, warps,
                Float64(rx0), Float64(ry0), Float64(rw0), Float64(rh0),
                Float64(rx0), Float64(ry0), Float64(rw0), Float64(rh0),
                mh, mw, sensor_w, sensor_h,
            )
            push!(timings, "lens_warp" => (time_ns() - t_w) / 1.0e6)
        end
    end

    rgb = _mono_to_visual_rgb(plane, false)
    if params.stage === :demosaic
        should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(rgb)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, :none, timings, total_ms, hr, hg, hb)
    end

    # Stage 4: Color Matrix Transform (bypassed — neutral monochrome luminance)
    push!(timings, "color_matrix (bypassed — mono)" => 0.0)
    if params.stage === :color_matrix
        should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(rgb)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, :none, timings, total_ms, hr, hg, hb)
    end

    # Stage 5: Exposure, Tone Mapping, Crop & Orientation
    t0 = time_ns()
    _stage_exposure_and_tone!(rgb, calib, params)
    if params.apply_crop && params.crop_rect === nothing && !cropped_at_stage1
        rgb = _apply_default_crop(rgb, raw, calib)
    end
    should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
    push!(timings, "tone_curve ($(params.tone_curve))" => (time_ns() - t0) / 1.0e6)

    hr, hg, hb = _compute_rgb_histograms(rgb)
    total_ms = (time_ns() - t_total_start) / 1.0e6
    return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, :none, timings, total_ms, hr, hg, hb)
end

function run_pipeline(
    raw::RawSensorData,
    calib::ColorCalibration,
    params::PipelineParams=PipelineParams(),
)::PipelineResult
    params.stage in (:raw_norm, :white_balance, :demosaic, :color_matrix, :final) ||
        throw(ArgumentError("Unsupported pipeline stage: $(params.stage)"))
    params.demosaic in (:none, :half, :bilinear, :malvar, :hamilton_adams, :rcd) ||
        throw(ArgumentError("Unsupported demosaic algorithm: $(params.demosaic)"))
    params.wb_mode in (:as_shot, :none, :custom) ||
        throw(ArgumentError("Unsupported wb_mode: $(params.wb_mode)"))
    params.color_space in (:srgb, :display_p3, :camera_raw) ||
        throw(ArgumentError("Unsupported color_space: $(params.color_space)"))
    params.tone_curve in (:srgb, :linear, :filmic, :profile) ||
        throw(ArgumentError("Unsupported tone_curve: $(params.tone_curve)"))

    t_total_start = time_ns()
    timings = Pair{String, Float64}[]

    sensor_h, sensor_w = size(raw.raw)
    cropped_at_stage1 = false
    if params.crop_rect !== nothing
        rx, ry, rw, rh = params.crop_rect
        rx0 = clamp(rx & ~1, 0, max(0, sensor_w - 2))
        ry0 = clamp(ry & ~1, 0, max(0, sensor_h - 2))
        rw0 = clamp(rw, 2, sensor_w - rx0)
        rh0 = clamp(rh, 2, sensor_h - ry0)
    elseif params.apply_crop && calib.default_crop_size !== nothing
        ox_f, oy_f = calib.default_crop_origin
        cw_f, ch_f = calib.default_crop_size
        if cw_f >= 2.0 && ch_f >= 2.0
            # Keep ROI strictly inside DefaultCrop with even origin to preserve 2x2 Bayer phase
            # and prevent non-image sensor borders from bleeding into preview downsampling.
            rx0 = clamp(ceil(Int, ox_f), 0, max(0, sensor_w - 2))
            if isodd(rx0) && rx0 + 1 <= sensor_w - 2
                rx0 += 1
            else
                rx0 = rx0 & ~1
            end
            ry0 = clamp(ceil(Int, oy_f), 0, max(0, sensor_h - 2))
            if isodd(ry0) && ry0 + 1 <= sensor_h - 2
                ry0 += 1
            else
                ry0 = ry0 & ~1
            end
            x_end = clamp(floor(Int, ox_f + cw_f), rx0 + 2, sensor_w)
            y_end = clamp(floor(Int, oy_f + ch_f), ry0 + 2, sensor_h)
            rw0 = max(2, (x_end - rx0) & ~1)
            rh0 = max(2, (y_end - ry0) & ~1)
            cropped_at_stage1 = true
        else
            rx0 = 0
            ry0 = 0
            rw0 = sensor_w
            rh0 = sensor_h
        end
    else
        rx0 = 0
        ry0 = 0
        rw0 = sensor_w
        rh0 = sensor_h
    end

    # Compute Bayer-block stride when preview_max_dim > 0
    block_stride = 1
    if params.preview_max_dim > 0
        effective_max = (params.demosaic === :half && params.stage in (:demosaic, :color_matrix, :final)) ?
            max(rw0 ÷ 2, rh0 ÷ 2) : max(rw0, rh0)
        if effective_max > params.preview_max_dim
            block_stride = max(1, cld(effective_max, params.preview_max_dim))
        end
    end

    should_orient = (params.crop_rect === nothing && calib.orientation in 2:8)

    if raw.is_monochrome || calib.is_monochrome
        return _run_pipeline_monochrome(
            raw, calib, params, rx0, ry0, rw0, rh0, cropped_at_stage1, should_orient, t_total_start,
        )
    end

    # Stage 1: Linearize + Black/White Normalization
    t0 = time_ns()
    mosaic = _stage_normalize_mosaic(raw, calib, rx0, ry0, rw0, rh0, block_stride)
    push!(timings, "normalize" => (time_ns() - t0) / 1.0e6)

    if params.stage === :raw_norm
        img = _mosaic_to_visual_rgb(mosaic, raw.cfa_pattern)
        should_orient && (img = _apply_orientation(img, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), params.stage, params.demosaic, timings, total_ms, hr, hg, hb)
    end

    # Stage 2: White Balance
    t0 = time_ns()
    wb_gains = _resolve_wb_gains(calib, params)
    _stage_white_balance!(mosaic, raw.cfa_pattern, wb_gains)
    push!(timings, "white_balance" => (time_ns() - t0) / 1.0e6)

    if params.stage === :white_balance
        img = _mosaic_to_visual_rgb(mosaic, raw.cfa_pattern)
        should_orient && (img = _apply_orientation(img, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), params.stage, params.demosaic, timings, total_ms, hr, hg, hb)
    end

    # Stage 3: Demosaicing
    t0 = time_ns()
    rgb = if params.demosaic === :half
        _demosaic_half(mosaic, raw.cfa_pattern)
    elseif params.demosaic === :bilinear
        _demosaic_bilinear(mosaic, raw.cfa_pattern)
    elseif params.demosaic === :hamilton_adams
        _demosaic_hamilton_adams(mosaic, raw.cfa_pattern)
    elseif params.demosaic === :rcd
        _demosaic_rcd(mosaic, raw.cfa_pattern)
    else
        _demosaic_malvar(mosaic, raw.cfa_pattern)
    end
    push!(timings, "demosaic ($(params.demosaic))" => (time_ns() - t0) / 1.0e6)

    # Optional Stage 3b: DNG OpcodeList Geometric Warp (post-demosaic, linear camera RGB)
    if params.apply_warp && params.crop_rect === nothing
        warps = _extract_warp_opcodes(calib.opcodes)
        if !isempty(warps)
            t_w = time_ns()
            mh, mw, _ = size(rgb)
            rgb = _warp_rgb_image(
                rgb, warps,
                Float64(rx0), Float64(ry0), Float64(rw0), Float64(rh0),
                Float64(rx0), Float64(ry0), Float64(rw0), Float64(rh0),
                mh, mw, sensor_w, sensor_h,
            )
            push!(timings, "lens_warp" => (time_ns() - t_w) / 1.0e6)
        end
    end

    if params.stage === :demosaic
        should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(rgb)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, params.demosaic, timings, total_ms, hr, hg, hb)
    end

    # Stage 4: Color Matrix Transform
    t0 = time_ns()
    is_final = (params.stage === :final)
    _stage_color_matrix!(rgb, calib, params.color_space, !is_final)
    push!(timings, "color_matrix ($(params.color_space))" => (time_ns() - t0) / 1.0e6)

    if params.stage === :color_matrix
        should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
        hr, hg, hb = _compute_rgb_histograms(rgb)
        total_ms = (time_ns() - t_total_start) / 1.0e6
        return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, params.demosaic, timings, total_ms, hr, hg, hb)
    end

    # Stage 5: Exposure, Tone Mapping & Orientation
    t0 = time_ns()
    _stage_exposure_and_tone!(rgb, calib, params)
    if params.apply_crop && params.crop_rect === nothing && !cropped_at_stage1
        rgb = _apply_default_crop(rgb, raw, calib)
    end
    should_orient && (rgb = _apply_orientation(rgb, calib.orientation))
    push!(timings, "tone_curve ($(params.tone_curve))" => (time_ns() - t0) / 1.0e6)

    hr, hg, hb = _compute_rgb_histograms(rgb)
    total_ms = (time_ns() - t_total_start) / 1.0e6
    return PipelineResult(rgb, size(rgb, 2), size(rgb, 1), params.stage, params.demosaic, timings, total_ms, hr, hg, hb)
end

# --- High-Level Converter (Pure-Julia or LibRaw Reference) ---

function _downsample_rgb_f32(img::Array{Float32, 3}, max_dim::Int)::Array{Float32, 3}
    h, w, _ = size(img)
    (max_dim <= 0 || max(h, w) <= max_dim) && return img
    scale = Float64(max_dim) / Float64(max(h, w))
    out_w = max(1, round(Int, w * scale))
    out_h = max(1, round(Int, h * scale))
    out = Array{Float32, 3}(undef, out_h, out_w, 3)
    sx = Float64(w) / Float64(out_w)
    sy = Float64(h) / Float64(out_h)

    Threads.@threads for ox in 1:out_w
        x0 = clamp(floor(Int, (ox - 1) * sx) + 1, 1, w)
        x1 = clamp(floor(Int, ox * sx), x0, w)
        @inbounds for oy in 1:out_h
            y0 = clamp(floor(Int, (oy - 1) * sy) + 1, 1, h)
            y1 = clamp(floor(Int, oy * sy), y0, h)
            sr = 0.0f0; sg = 0.0f0; sb = 0.0f0
            cnt = 0
            for ix in x0:x1, iy in y0:y1
                sr += img[iy, ix, 1]
                sg += img[iy, ix, 2]
                sb += img[iy, ix, 3]
                cnt += 1
            end
            inv_c = 1.0f0 / Float32(cnt)
            out[oy, ox, 1] = sr * inv_c
            out[oy, ox, 2] = sg * inv_c
            out[oy, ox, 3] = sb * inv_c
        end
    end
    return out
end

function _compute_stage1_crop(
    sensor_w::Int,
    sensor_h::Int,
    calib::ColorCalibration,
    apply_crop::Bool,
)::Tuple{Int, Int, Int, Int, Bool}
    if apply_crop && calib.default_crop_size !== nothing
        ox_f, oy_f = calib.default_crop_origin
        cw_f, ch_f = calib.default_crop_size
        if cw_f >= 2.0 && ch_f >= 2.0
            rx0 = clamp(ceil(Int, ox_f), 0, max(0, sensor_w - 2))
            if isodd(rx0) && rx0 + 1 <= sensor_w - 2
                rx0 += 1
            else
                rx0 = rx0 & ~1
            end
            ry0 = clamp(ceil(Int, oy_f), 0, max(0, sensor_h - 2))
            if isodd(ry0) && ry0 + 1 <= sensor_h - 2
                ry0 += 1
            else
                ry0 = ry0 & ~1
            end
            x_end = clamp(floor(Int, ox_f + cw_f), rx0 + 2, sensor_w)
            y_end = clamp(floor(Int, oy_f + ch_f), ry0 + 2, sensor_h)
            rw0 = max(2, (x_end - rx0) & ~1)
            rh0 = max(2, (y_end - ry0) & ~1)
            return (rx0, ry0, rw0, rh0, true)
        end
    end
    return (0, 0, sensor_w, sensor_h, false)
end

@inline function _fwd_orient_point(x::Int, y::Int, w::Int, h::Int, orientation::Int)::Tuple{Int, Int}
    if orientation == 2
        return (w - 1 - x, y)
    elseif orientation == 3
        return (w - 1 - x, h - 1 - y)
    elseif orientation == 4
        return (x, h - 1 - y)
    elseif orientation == 5
        return (y, x)
    elseif orientation == 6
        return (h - 1 - y, x)
    elseif orientation == 7
        return (h - 1 - y, w - 1 - x)
    elseif orientation == 8
        return (y, w - 1 - x)
    end
    return (x, y)
end

@inline function _inv_orient_point(ux::Int, uy::Int, w::Int, h::Int, orientation::Int)::Tuple{Int, Int}
    if orientation == 2
        return (w - 1 - ux, uy)
    elseif orientation == 3
        return (w - 1 - ux, h - 1 - uy)
    elseif orientation == 4
        return (ux, h - 1 - uy)
    elseif orientation == 5
        return (uy, ux)
    elseif orientation == 6
        return (uy, h - 1 - ux)
    elseif orientation == 7
        return (w - 1 - uy, h - 1 - ux)
    elseif orientation == 8
        return (w - 1 - uy, ux)
    end
    return (ux, uy)
end

function _fwd_orient_rect(rx::Int, ry::Int, rw::Int, rh::Int, w::Int, h::Int, orientation::Int)::NTuple{4, Int}
    x0, y0 = _fwd_orient_point(rx, ry, w, h, orientation)
    x1, y1 = _fwd_orient_point(rx + rw - 1, ry + rh - 1, w, h, orientation)
    ux0 = min(x0, x1)
    uy0 = min(y0, y1)
    return (ux0, uy0, abs(x1 - x0) + 1, abs(y1 - y0) + 1)
end

function _inv_orient_rect(ux::Int, uy::Int, uw::Int, uh::Int, w::Int, h::Int, orientation::Int)::NTuple{4, Int}
    x0, y0 = _inv_orient_point(ux, uy, w, h, orientation)
    x1, y1 = _inv_orient_point(ux + uw - 1, uy + uh - 1, w, h, orientation)
    rx0 = min(x0, x1)
    ry0 = min(y0, y1)
    return (rx0, ry0, abs(x1 - x0) + 1, abs(y1 - y0) + 1)
end

function _full_upright_frame(
    sensor_w::Int,
    sensor_h::Int,
    calib::ColorCalibration,
    apply_crop::Bool,
)
    base_rx0, base_ry0, base_rw, base_rh, _ = _compute_stage1_crop(sensor_w, sensor_h, calib, apply_crop)
    orient = calib.orientation
    crop_ux0, crop_uy0, full_w, full_h = _fwd_orient_rect(base_rx0, base_ry0, base_rw, base_rh, sensor_w, sensor_h, orient)
    return (
        base_rx0 = base_rx0,
        base_ry0 = base_ry0,
        base_rw = base_rw,
        base_rh = base_rh,
        crop_ux0 = crop_ux0,
        crop_uy0 = crop_uy0,
        full_w = full_w,
        full_h = full_h,
    )
end

function _upscale_2x_nearest(img::Array{Float32, 3}, target_h::Int, target_w::Int)::Array{Float32, 3}
    sh, sw, _ = size(img)
    out = Array{Float32, 3}(undef, target_h, target_w, 3)
    Threads.@threads for c in 1:target_w
        sc = clamp((c + 1) >> 1, 1, sw)
        @inbounds for r in 1:target_h
            sr = clamp((r + 1) >> 1, 1, sh)
            out[r, c, 1] = img[sr, sc, 1]
            out[r, c, 2] = img[sr, sc, 2]
            out[r, c, 3] = img[sr, sc, 3]
        end
    end
    return out
end

"""
    render_pipeline_roi(raw::RawSensorData, calib::ColorCalibration, params::PipelineParams, roi::NTuple{4, Int}) -> PipelineResult

Renders a true native 1:1 sensor region-of-interest `roi = (ux, uy, uw, uh)` specified in
0-based upright output coordinates (accounting for `params.apply_crop` and `calib.orientation`).
Adds a 6-pixel even-aligned border margin prior to demosaicing and trims after orientation so
5x5 Malvar-He-Cutler kernels have zero edge artifacts.
"""
function render_pipeline_roi(
    raw::RawSensorData,
    calib::ColorCalibration,
    params::PipelineParams,
    roi::NTuple{4, Int},
)::PipelineResult
    sensor_h, sensor_w = size(raw.raw)
    frame = _full_upright_frame(sensor_w, sensor_h, calib, params.apply_crop)

    ux = clamp(roi[1], 0, max(0, frame.full_w - 1))
    uy = clamp(roi[2], 0, max(0, frame.full_h - 1))
    uw = clamp(roi[3], 2, max(2, frame.full_w - ux))
    uh = clamp(roi[4], 2, max(2, frame.full_h - uy))

    # Map upright ROI back into raw sensor coordinates relative to base crop box
    rel_sx0, rel_sy0, sw, sh = _inv_orient_rect(ux, uy, uw, uh, frame.base_rw, frame.base_rh, calib.orientation)
    sx0 = frame.base_rx0 + rel_sx0
    sy0 = frame.base_ry0 + rel_sy0

    warps = (params.apply_warp && params.stage in (:demosaic, :color_matrix, :final)) ?
        _extract_warp_opcodes(calib.opcodes) : _WarpOpcode[]

    is_mono = raw.is_monochrome || calib.is_monochrome

    if !isempty(warps)
        t0 = time_ns()
        px0, py0, pw, ph = _warp_source_bbox(warps, sx0, sy0, sw, sh, sensor_w, sensor_h; pad=8)
        roi_params = PipelineParams(
            stage = :demosaic,
            demosaic = is_mono ? :none : params.demosaic,
            wb_mode = params.wb_mode,
            wb_gains = params.wb_gains,
            exposure_ev = params.exposure_ev,
            apply_baseline_exposure = params.apply_baseline_exposure,
            color_space = params.color_space,
            tone_curve = params.tone_curve,
            apply_crop = false,
            apply_warp = false,
            preview_max_dim = 0,
            crop_rect = (px0, py0, pw, ph),
        )
        res_dm = run_pipeline(raw, calib, roi_params)
        timings = copy(res_dm.timings_ms)
        src_rgb = res_dm.image
        if !is_mono && params.demosaic === :half
            src_rgb = _upscale_2x_nearest(src_rgb, ph, pw)
        end

        t_w = time_ns()
        img = if is_mono
            warped_plane = _warp_mono_image(
                copy(@view src_rgb[:, :, 1]), warps,
                Float64(px0), Float64(py0), Float64(pw), Float64(ph),
                Float64(sx0), Float64(sy0), Float64(sw), Float64(sh),
                sh, sw, sensor_w, sensor_h,
            )
            _mono_to_visual_rgb(warped_plane, false)
        else
            _warp_rgb_image(
                src_rgb, warps,
                Float64(px0), Float64(py0), Float64(pw), Float64(ph),
                Float64(sx0), Float64(sy0), Float64(sw), Float64(sh),
                sh, sw, sensor_w, sensor_h,
            )
        end
        push!(timings, "lens_warp" => (time_ns() - t_w) / 1.0e6)

        if params.stage === :color_matrix || params.stage === :final
            if is_mono
                push!(timings, "color_matrix (bypassed — mono)" => 0.0)
            else
                t_cm = time_ns()
                is_final = (params.stage === :final)
                _stage_color_matrix!(img, calib, params.color_space, !is_final)
                push!(timings, "color_matrix ($(params.color_space))" => (time_ns() - t_cm) / 1.0e6)
            end
        end
        if params.stage === :final
            t_tc = time_ns()
            _stage_exposure_and_tone!(img, calib, params)
            push!(timings, "tone_curve ($(params.tone_curve))" => (time_ns() - t_tc) / 1.0e6)
        end
        if calib.orientation in 2:8
            img = _apply_orientation(img, calib.orientation)
        end
        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t0) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), params.stage, is_mono ? :none : params.demosaic, timings, total_ms, hr, hg, hb)
    end

    # Even-aligned 8px margin strictly inside valid crop box (protects 5x5 Malvar / 7x7 RCD & avoids junk borders)
    pad = 8
    max_x = frame.base_rx0 + frame.base_rw
    max_y = frame.base_ry0 + frame.base_rh
    px0 = max(frame.base_rx0, (sx0 - pad) & ~1)
    py0 = max(frame.base_ry0, (sy0 - pad) & ~1)
    px1 = min(max_x, (sx0 + sw + pad + 1) & ~1)
    py1 = min(max_y, (sy0 + sh + pad + 1) & ~1)
    pw = max(2, (px1 - px0) & ~1)
    ph = max(2, (py1 - py0) & ~1)

    roi_params = PipelineParams(
        stage = params.stage,
        demosaic = params.demosaic,
        wb_mode = params.wb_mode,
        wb_gains = params.wb_gains,
        exposure_ev = params.exposure_ev,
        apply_baseline_exposure = params.apply_baseline_exposure,
        color_space = params.color_space,
        tone_curve = params.tone_curve,
        apply_crop = false,
        apply_warp = false,
        preview_max_dim = 0,
        crop_rect = (px0, py0, pw, ph),
    )

    t0 = time_ns()
    res = run_pipeline(raw, calib, roi_params)
    img = res.image

    # Keep :half demosaic at matching 1:1 sensor footprint (2x2 superpixel blocks) for exact split/diff alignment
    if !is_mono && params.demosaic === :half && params.stage in (:demosaic, :color_matrix, :final)
        img = _upscale_2x_nearest(img, ph, pw)
    end

    if calib.orientation in 2:8
        img = _apply_orientation(img, calib.orientation)
    end

    # Trim padding back to exact requested upright ROI
    img_h, img_w, _ = size(img)
    trim_ux, trim_uy, trim_uw, trim_uh = _fwd_orient_rect(sx0 - px0, sy0 - py0, sw, sh, pw, ph, calib.orientation)
    r1 = clamp(trim_uy + 1, 1, img_h)
    r2 = clamp(trim_uy + trim_uh, r1, img_h)
    c1 = clamp(trim_ux + 1, 1, img_w)
    c2 = clamp(trim_ux + trim_uw, c1, img_w)
    out_img = copy(@view img[r1:r2, c1:c2, :])

    hr, hg, hb = _compute_rgb_histograms(out_img)
    total_ms = (time_ns() - t0) / 1.0e6
    return PipelineResult(out_img, size(out_img, 2), size(out_img, 1), res.stage, res.demosaic, res.timings_ms, total_ms, hr, hg, hb)
end

function _warp_oriented_ref(
    ref::Array{T, 3},
    inv_max::Float32,
    warps::Vector{_WarpOpcode},
    sensor_w::Int,
    sensor_h::Int,
    orientation::Int,
    ux0::Int,
    uy0::Int,
    sub_w::Int,
    sub_h::Int,
    out_w::Int,
    out_h::Int,
)::Array{Float32, 3} where {T<:Unsigned}
    ref_h, ref_w, _ = size(ref)
    out = Array{Float32, 3}(undef, out_h, out_w, 3)
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    step_x = Float64(sub_w) / Float64(out_w)
    step_y = Float64(sub_h) / Float64(out_h)
    max_rx = Float64(ref_w)
    max_ry = Float64(ref_h)

    Threads.@threads for ox in 1:out_w
        full_ux = Float64(ux0) + (Float64(ox) - 0.5) * step_x
        @inbounds for oy in 1:out_h
            full_uy = Float64(uy0) + (Float64(oy) - 0.5) * step_y
            xd, yd = _inv_orient_point_f64(full_ux, full_uy, sw_f, sh_f, orientation)
            for ch in 1:3
                xs, ys = _eval_warp_chain(warps, ch, xd, yd, sw_f, sh_f)
                rx, ry = _fwd_orient_point_f64(xs, ys, sw_f, sh_f, orientation)
                fx = rx + 0.5
                fy = ry + 0.5
                if fx < 0.5 || fx > max_rx + 0.5 || fy < 0.5 || fy > max_ry + 0.5
                    out[oy, ox, ch] = 0.0f0
                else
                    cx = clamp(fx, 1.0, max_rx)
                    cy = clamp(fy, 1.0, max_ry)
                    x0 = floor(Int, cx); y0 = floor(Int, cy)
                    x1 = min(x0 + 1, ref_w); y1 = min(y0 + 1, ref_h)
                    tx = Float32(cx - x0); ty = Float32(cy - y0)
                    v00 = Float32(ref[y0, x0, ch]) * inv_max
                    v10 = Float32(ref[y0, x1, ch]) * inv_max
                    v01 = Float32(ref[y1, x0, ch]) * inv_max
                    v11 = Float32(ref[y1, x1, ch]) * inv_max
                    top = v00 + tx * (v10 - v00)
                    bot = v01 + tx * (v11 - v01)
                    out[oy, ox, ch] = top + ty * (bot - top)
                end
            end
        end
    end
    return out
end

function _slice_libraw_to_result(
    ref::Array{T, 3},
    raw::RawSensorData,
    calib::ColorCalibration,
    params::PipelineParams,
    roi::Union{NTuple{4, Int}, Nothing},
    libraw_ms::Float64,
)::PipelineResult where {T<:Unsigned}
    t0 = time_ns()
    sensor_h, sensor_w = size(raw.raw)
    frame = _full_upright_frame(sensor_w, sensor_h, calib, params.apply_crop)
    ref_h, ref_w, _ = size(ref)
    inv_max = T === UInt16 ? (1.0f0 / 65535.0f0) : (1.0f0 / 255.0f0)
    warps = params.apply_warp ? _extract_warp_opcodes(calib.opcodes) : _WarpOpcode[]

    if roi !== nothing
        ux = clamp(roi[1], 0, max(0, frame.full_w - 1))
        uy = clamp(roi[2], 0, max(0, frame.full_h - 1))
        uw = clamp(roi[3], 2, max(2, frame.full_w - ux))
        uh = clamp(roi[4], 2, max(2, frame.full_h - uy))
        c1 = clamp(frame.crop_ux0 + ux + 1, 1, ref_w)
        c2 = clamp(frame.crop_ux0 + ux + uw, c1, ref_w)
        r1 = clamp(frame.crop_uy0 + uy + 1, 1, ref_h)
        r2 = clamp(frame.crop_uy0 + uy + uh, r1, ref_h)
        sub_h = r2 - r1 + 1
        sub_w = c2 - c1 + 1
        if !isempty(warps)
            img = _warp_oriented_ref(
                ref, inv_max, warps, sensor_w, sensor_h, calib.orientation,
                c1 - 1, r1 - 1, sub_w, sub_h, sub_w, sub_h,
            )
        else
            img = Array{Float32, 3}(undef, sub_h, sub_w, 3)
            Threads.@threads for c in 1:sub_w
                sc = c1 + c - 1
                @inbounds for r in 1:sub_h
                    sr = r1 + r - 1
                    img[r, c, 1] = Float32(ref[sr, sc, 1]) * inv_max
                    img[r, c, 2] = Float32(ref[sr, sc, 2]) * inv_max
                    img[r, c, 3] = Float32(ref[sr, sc, 3]) * inv_max
                end
            end
        end
    else
        # Apply oriented DefaultCrop to full-frame LibRaw so Fit mode aligns pixel-for-pixel with Pure-Julia
        c1 = clamp(frame.crop_ux0 + 1, 1, ref_w)
        c2 = clamp(frame.crop_ux0 + frame.full_w, c1, ref_w)
        r1 = clamp(frame.crop_uy0 + 1, 1, ref_h)
        r2 = clamp(frame.crop_uy0 + frame.full_h, r1, ref_h)
        sub_h = r2 - r1 + 1
        sub_w = c2 - c1 + 1
        if !isempty(warps)
            out_w, out_h = if params.preview_max_dim > 0 && max(sub_h, sub_w) > params.preview_max_dim
                sc = Float64(params.preview_max_dim) / Float64(max(sub_h, sub_w))
                (max(1, round(Int, sub_w * sc)), max(1, round(Int, sub_h * sc)))
            else
                (sub_w, sub_h)
            end
            img = _warp_oriented_ref(
                ref, inv_max, warps, sensor_w, sensor_h, calib.orientation,
                c1 - 1, r1 - 1, sub_w, sub_h, out_w, out_h,
            )
        else
            img_full = Array{Float32, 3}(undef, sub_h, sub_w, 3)
            Threads.@threads for c in 1:sub_w
                sc = c1 + c - 1
                @inbounds for r in 1:sub_h
                    sr = r1 + r - 1
                    img_full[r, c, 1] = Float32(ref[sr, sc, 1]) * inv_max
                    img_full[r, c, 2] = Float32(ref[sr, sc, 2]) * inv_max
                    img_full[r, c, 3] = Float32(ref[sr, sc, 3]) * inv_max
                end
            end
            img = params.preview_max_dim > 0 ? _downsample_rgb_f32(img_full, params.preview_max_dim) : img_full
        end
    end

    slice_ms = (time_ns() - t0) / 1.0e6
    timings = Pair{String, Float64}[
        "libraw_dcraw_process" => libraw_ms,
        isempty(warps) ? ("slice_float32" => slice_ms) : ("slice_and_warp" => slice_ms),
    ]
    hr, hg, hb = _compute_rgb_histograms(img)
    return PipelineResult(img, size(img, 2), size(img, 1), :final, :libraw, timings, libraw_ms + slice_ms, hr, hg, hb)
end

function _ref_to_f32(ref::Array{T, 3}, inv_max::Float32)::Array{Float32, 3} where {T<:Unsigned}
    h, w, _ = size(ref)
    out = Array{Float32, 3}(undef, h, w, 3)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            out[r, c, 1] = Float32(ref[r, c, 1]) * inv_max
            out[r, c, 2] = Float32(ref[r, c, 2]) * inv_max
            out[r, c, 3] = Float32(ref[r, c, 3]) * inv_max
        end
    end
    return out
end

"""
    convert_dng(path::AbstractString; params::PipelineParams=PipelineParams(), engine::Symbol=:julia, output_bps::Int=8) -> PipelineResult

Converts a DNG file end-to-end using either the pure-Julia pipeline (`engine=:julia`)
or LibRaw's reference renderer (`engine=:libraw`).
"""
function convert_dng(
    path::AbstractString;
    params::PipelineParams=PipelineParams(),
    engine::Symbol=:julia,
    output_bps::Int=8,
)::PipelineResult
    engine in (:julia, :libraw) || throw(ArgumentError("Unsupported engine: $(engine); expected :julia or :libraw"))

    if engine === :julia
        doc = parse_dng(path)
        calib = extract_calibration(doc)
        raw = decode_raw(path)
        return run_pipeline(raw, calib, params)
    else
        t_start = time_ns()
        timings = Pair{String, Float64}[]
        use_cam_wb = (params.wb_mode !== :none)
        out_color = params.color_space === :camera_raw ? 0 : 1

        t0 = time_ns()
        ref = render_libraw_reference(path; output_bps=output_bps, use_camera_wb=use_cam_wb, output_color=out_color)
        push!(timings, "libraw_dcraw_process" => (time_ns() - t0) / 1.0e6)

        t0 = time_ns()
        inv_max = output_bps == 16 ? (1.0f0 / 65535.0f0) : (1.0f0 / 255.0f0)
        if params.apply_warp
            doc = parse_dng(path)
            calib = extract_calibration(doc)
            warps = _extract_warp_opcodes(calib.opcodes)
            if !isempty(warps)
                ref_h, ref_w, _ = size(ref)
                sw_s, sh_s = (calib.orientation in 5:8) ? (ref_h, ref_w) : (ref_w, ref_h)
                out_w, out_h = if params.preview_max_dim > 0 && max(ref_h, ref_w) > params.preview_max_dim
                    sc = Float64(params.preview_max_dim) / Float64(max(ref_h, ref_w))
                    (max(1, round(Int, ref_w * sc)), max(1, round(Int, ref_h * sc)))
                else
                    (ref_w, ref_h)
                end
                img = _warp_oriented_ref(ref, inv_max, warps, sw_s, sh_s, calib.orientation, 0, 0, ref_w, ref_h, out_w, out_h)
                push!(timings, "convert_and_warp" => (time_ns() - t0) / 1.0e6)
            else
                img_full = _ref_to_f32(ref, inv_max)
                img = params.preview_max_dim > 0 ? _downsample_rgb_f32(img_full, params.preview_max_dim) : img_full
                push!(timings, "convert_float32" => (time_ns() - t0) / 1.0e6)
            end
        else
            img_full = _ref_to_f32(ref, inv_max)
            img = params.preview_max_dim > 0 ? _downsample_rgb_f32(img_full, params.preview_max_dim) : img_full
            push!(timings, "convert_float32" => (time_ns() - t0) / 1.0e6)
        end

        hr, hg, hb = _compute_rgb_histograms(img)
        total_ms = (time_ns() - t_start) / 1.0e6
        return PipelineResult(img, size(img, 2), size(img, 1), :final, :libraw, timings, total_ms, hr, hg, hb)
    end
end

# --- Image Conversion & Export Helpers ---

function _to_rgb_n0f8(img::Array{UInt8, 3})::Matrix{RGB{N0f8}}
    h, w, ch = size(img)
    ch == 3 || throw(ArgumentError("Expected 3-channel RGB image, got $(ch)"))
    out = Matrix{RGB{N0f8}}(undef, h, w)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            out[r, c] = RGB{N0f8}(
                reinterpret(N0f8, img[r, c, 1]),
                reinterpret(N0f8, img[r, c, 2]),
                reinterpret(N0f8, img[r, c, 3]),
            )
        end
    end
    return out
end

function _to_rgb_n0f8(img::Array{Float32, 3})::Matrix{RGB{N0f8}}
    h, w, ch = size(img)
    ch == 3 || throw(ArgumentError("Expected 3-channel RGB image, got $(ch)"))
    out = Matrix{RGB{N0f8}}(undef, h, w)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            r8 = round(UInt8, 255.0f0 * clamp(img[r, c, 1], 0.0f0, 1.0f0))
            g8 = round(UInt8, 255.0f0 * clamp(img[r, c, 2], 0.0f0, 1.0f0))
            b8 = round(UInt8, 255.0f0 * clamp(img[r, c, 3], 0.0f0, 1.0f0))
            out[r, c] = RGB{N0f8}(
                reinterpret(N0f8, r8),
                reinterpret(N0f8, g8),
                reinterpret(N0f8, b8),
            )
        end
    end
    return out
end

function _to_rgb_n0f16(img::Array{Float32, 3})::Matrix{RGB{N0f16}}
    h, w, ch = size(img)
    ch == 3 || throw(ArgumentError("Expected 3-channel RGB image, got $(ch)"))
    out = Matrix{RGB{N0f16}}(undef, h, w)
    Threads.@threads for c in 1:w
        @inbounds for r in 1:h
            r16 = round(UInt16, 65535.0f0 * clamp(img[r, c, 1], 0.0f0, 1.0f0))
            g16 = round(UInt16, 65535.0f0 * clamp(img[r, c, 2], 0.0f0, 1.0f0))
            b16 = round(UInt16, 65535.0f0 * clamp(img[r, c, 3], 0.0f0, 1.0f0))
            out[r, c] = RGB{N0f16}(
                reinterpret(N0f16, r16),
                reinterpret(N0f16, g16),
                reinterpret(N0f16, b16),
            )
        end
    end
    return out
end

function _infer_export_format(out_path::AbstractString, format::Symbol)::Symbol
    if format !== :auto
        format in (:png, :tiff, :jpeg) || throw(ArgumentError("Unsupported export format: $(format)"))
        return format
    end
    ext = lowercase(splitext(out_path)[2])
    if ext == ".png"
        return :png
    elseif ext == ".tif" || ext == ".tiff"
        return :tiff
    elseif ext == ".jpg" || ext == ".jpeg"
        return :jpeg
    else
        throw(ArgumentError("Cannot infer export format from extension '$(ext)'; specify format=:png, :tiff, or :jpeg"))
    end
end

"""
    export_image(img::Array{Float32, 3}, out_path::AbstractString;
                 format::Symbol=:auto, bit_depth::Int=8, jpeg_quality::Int=92) -> String

Exports an `(H, W, 3)` `Float32` RGB image in `[0, 1]` to PNG (8- or 16-bit),
TIFF (8- or 16-bit), or JPEG (configurable quality `1..100`). Returns `abspath(out_path)`.
"""
function export_image(
    img::Array{Float32, 3},
    out_path::AbstractString;
    format::Symbol=:auto,
    bit_depth::Int=8,
    jpeg_quality::Int=92,
)::String
    (bit_depth == 8 || bit_depth == 16) || throw(ArgumentError("bit_depth must be 8 or 16, got $(bit_depth)"))
    fmt = _infer_export_format(out_path, format)
    abs_out = abspath(String(out_path))
    parent = dirname(abs_out)
    !isempty(parent) && !isdir(parent) && mkpath(parent)

    if fmt === :png
        if bit_depth == 16
            PNGFiles.save(abs_out, _to_rgb_n0f16(img))
        else
            PNGFiles.save(abs_out, _to_rgb_n0f8(img))
        end
    elseif fmt === :tiff
        if bit_depth == 16
            TiffImages.save(abs_out, _to_rgb_n0f16(img))
        else
            TiffImages.save(abs_out, _to_rgb_n0f8(img))
        end
    elseif fmt === :jpeg
        q = clamp(jpeg_quality, 1, 100)
        JpegTurbo.jpeg_encode(abs_out, _to_rgb_n0f8(img); quality=q)
    end

    return abs_out
end

"""
    encode_png_bytes(img::Array{UInt8, 3}) -> Vector{UInt8}
    encode_png_bytes(img::Array{Float32, 3}) -> Vector{UInt8}

Encodes an `(H, W, 3)` RGB image directly to in-memory PNG bytes for HTTP API responses.
"""
function encode_png_bytes(img::Array{UInt8, 3})::Vector{UInt8}
    io = IOBuffer()
    PNGFiles.save(io, _to_rgb_n0f8(img))
    return take!(io)
end

function encode_png_bytes(img::Array{Float32, 3})::Vector{UInt8}
    io = IOBuffer()
    PNGFiles.save(io, _to_rgb_n0f8(img))
    return take!(io)
end
