# Multithreaded raw CFA sensor analysis, pixel probing, and fast Bayer viewport rendering

const _CHANNEL_NAMES = ("R", "G1", "G2", "B")

"""
Returns a 2x2 matrix of CFA channel labels (`"R"`, `"G1"`, `"G2"`, `"B"`)
indexed by 1-based `(row_phase, col_phase)` where `G1` is green on the R row
and `G2` is green on the B row.
"""
function _cfa_phase_label_matrix(pat::NTuple{4, UInt8})::Matrix{String}
    # pat = (TL, TR, BL, BR) with 0=R, 1=G, 2=B
    row0_has_r = (pat[1] == 0x00) || (pat[2] == 0x00)
    labels = Matrix{String}(undef, 2, 2)
    coords = ((1, 1, pat[1], true), (1, 2, pat[2], true), (2, 1, pat[3], false), (2, 2, pat[4], false))
    for (rp, cp, code, is_row0) in coords
        if code == 0x00
            labels[rp, cp] = "R"
        elseif code == 0x02
            labels[rp, cp] = "B"
        else
            on_r_row = is_row0 ? row0_has_r : !row0_has_r
            labels[rp, cp] = on_r_row ? "G1" : "G2"
        end
    end
    return labels
end

"""
Returns `(phase_to_ch, ch_to_phase)` where:
- `phase_to_ch[rp, cp]` is `1=R, 2=G1, 3=G2, 4=B`
- `ch_to_phase[ch]` is `(rp, cp)` (1-based `1..2`)
"""
function _cfa_phase_maps(pat::NTuple{4, UInt8})
    labels = _cfa_phase_label_matrix(pat)
    phase_to_ch = Matrix{Int}(undef, 2, 2)
    ch_to_phase = Vector{Tuple{Int, Int}}(undef, 4)
    fill!(ch_to_phase, (1, 1))
    for rp in 1:2, cp in 1:2
        lbl = labels[rp, cp]
        ch = lbl == "R" ? 1 : (lbl == "G1" ? 2 : (lbl == "G2" ? 3 : 4))
        phase_to_ch[rp, cp] = ch
        ch_to_phase[ch] = (rp, cp)
    end
    return phase_to_ch, ch_to_phase, labels
end

@inline function _phase_black_level(bl::Matrix{Float64}, rp::Int, cp::Int)::Float64
    nr, nc = size(bl)
    if nr == 0 || nc == 0
        return 0.0
    end
    return bl[min(rp, nr), min(cp, nc)]
end

@inline function _effective_white_level(raw::RawSensorData, calib::ColorCalibration)::Float64
    if calib.white_level > 0.0 && isfinite(calib.white_level)
        return calib.white_level
    end
    return Float64(max(raw.color_maximum, 1))
end

function _quantile_from_hist(counts::AbstractVector{Int}, total::Int, q::Float64)::Float64
    total <= 0 && return 0.0
    if total == 1
        idx = findfirst(>(0), counts)
        return idx === nothing ? 0.0 : Float64(idx - 1)
    end
    pos = 1.0 + clamp(q, 0.0, 1.0) * (total - 1)
    lo_rank = floor(Int, pos)
    hi_rank = ceil(Int, pos)
    frac = pos - lo_rank

    acc = 0
    lo_val = 0.0
    hi_val = 0.0
    found_lo = false
    @inbounds for i in 1:length(counts)
        c = counts[i]
        c == 0 && continue
        acc += c
        if !found_lo && acc >= lo_rank
            lo_val = Float64(i - 1)
            found_lo = true
        end
        if acc >= hi_rank
            hi_val = Float64(i - 1)
            break
        end
    end
    return lo_val + frac * (hi_val - lo_val)
end

"""
    analyze_raw(raw::RawSensorData, calib::ColorCalibration; bins::Int=256) -> RawAnalysis

Computes exact per-channel (`R`, `G1`, `G2`, `B`) raw sensor statistics and `bins`-bin
linear/log histograms over `[0, white_level]` in a single multithreaded pass.
"""
function _analyze_raw_mono(raw::RawSensorData, calib::ColorCalibration, bins::Int)::RawAnalysis
    h, w = size(raw.raw)
    total_pixels = h * w
    wl = _effective_white_level(raw, calib)
    bl = isempty(calib.black_level) ? 0.0 : (sum(calib.black_level) / length(calib.black_level))

    nchunks = min(max(Threads.nthreads(), 1), max(w, 1))
    local_hists = [zeros(Int, 65536) for _ in 1:nchunks]
    raw_mat = raw.raw

    Threads.@threads for chunk in 1:nchunks
        c_start = div((chunk - 1) * w, nchunks) + 1
        c_end   = div(chunk * w, nchunks)
        lh = local_hists[chunk]
        @inbounds for c in c_start:c_end
            for r in 1:h
                lh[Int(raw_mat[r, c]) + 1] += 1
            end
        end
    end

    cnts = local_hists[1]
    for k in 2:nchunks
        @inbounds cnts .+= local_hists[k]
    end

    hist_edges = [wl * i / bins for i in 0:bins]
    inv_wl_bins = Float64(bins) / max(wl, 1.0)

    n = 0
    min_v = 65535
    max_v = 0
    sum_v = 0.0
    below_black = 0
    clipped = 0
    h_lin = zeros(Int, bins)

    @inbounds for idx in 1:65536
        c = cnts[idx]
        c == 0 && continue
        v = idx - 1
        n += c
        v < min_v && (min_v = v)
        v > max_v && (max_v = v)
        fv = Float64(v)
        sum_v += fv * c
        fv <= bl && (below_black += c)
        fv >= wl && (clipped += c)
        b = clamp(floor(Int, fv * inv_wl_bins) + 1, 1, bins)
        h_lin[b] += c
    end

    if n == 0
        min_v = 0; max_v = 0; mean_v = 0.0; std_v = 0.0
        p1 = 0.0; p50 = 0.0; p99 = 0.0; below_pct = 0.0; clip_pct = 0.0
    else
        mean_v = sum_v / n
        var_acc = 0.0
        @inbounds for idx in 1:65536
            c = cnts[idx]
            c == 0 && continue
            d = Float64(idx - 1) - mean_v
            var_acc += d * d * c
        end
        std_v = n > 1 ? sqrt(var_acc / (n - 1)) : 0.0
        p1  = _quantile_from_hist(cnts, n, 0.01)
        p50 = _quantile_from_hist(cnts, n, 0.50)
        p99 = _quantile_from_hist(cnts, n, 0.99)
        below_pct = 100.0 * below_black / n
        clip_pct  = 100.0 * clipped / n
    end

    ch_stats = ChannelStats(
        "Mono", n, min_v, max_v, mean_v, p50, std_v,
        p1, p50, p99, bl, wl, below_black, below_pct, clipped, clip_pct,
    )
    hist_linear = Dict{String, Vector{Int}}("Mono" => h_lin)
    hist_log = Dict{String, Vector{Float64}}("Mono" => [log10(1.0 + Float64(c)) for c in h_lin])

    return RawAnalysis(
        w, h, total_pixels, true, "Mono",
        copy(calib.black_level), wl, [ch_stats], bins, hist_edges, hist_linear, hist_log,
    )
end

function analyze_raw(raw::RawSensorData, calib::ColorCalibration; bins::Int=256)::RawAnalysis
    bins >= 1 || throw(ArgumentError("bins must be >= 1, got $(bins)"))

    if raw.is_monochrome || calib.is_monochrome
        return _analyze_raw_mono(raw, calib, bins)
    end

    h, w = size(raw.raw)
    total_pixels = h * w
    wl = _effective_white_level(raw, calib)
    phase_to_ch, ch_to_phase, _ = _cfa_phase_maps(raw.cfa_pattern)

    # Exact 16-bit DN frequency counts per channel via column-chunked multithreading
    nchunks = min(max(Threads.nthreads(), 1), max(w, 1))
    local_hists = [zeros(Int, 65536, 4) for _ in 1:nchunks]
    raw_mat = raw.raw

    p11 = phase_to_ch[1, 1]
    p21 = phase_to_ch[2, 1]
    p12 = phase_to_ch[1, 2]
    p22 = phase_to_ch[2, 2]

    Threads.@threads for chunk in 1:nchunks
        c_start = div((chunk - 1) * w, nchunks) + 1
        c_end   = div(chunk * w, nchunks)
        lh = local_hists[chunk]
        @inbounds for c in c_start:c_end
            odd_c = (c & 1) == 1 # 1-based odd col -> 0-based even col (cp=1)
            ch_e = odd_c ? p11 : p12
            ch_o = odd_c ? p21 : p22
            r = 1
            while r + 1 <= h
                lh[Int(raw_mat[r, c]) + 1, ch_e] += 1
                lh[Int(raw_mat[r + 1, c]) + 1, ch_o] += 1
                r += 2
            end
            if r <= h
                lh[Int(raw_mat[r, c]) + 1, ch_e] += 1
            end
        end
    end

    full_counts = local_hists[1]
    for k in 2:nchunks
        @inbounds full_counts .+= local_hists[k]
    end

    hist_edges = [wl * i / bins for i in 0:bins]
    inv_wl_bins = Float64(bins) / max(wl, 1.0)

    channels = Vector{ChannelStats}(undef, 4)
    hist_linear = Dict{String, Vector{Int}}()
    hist_log = Dict{String, Vector{Float64}}()

    for ch in 1:4
        name = _CHANNEL_NAMES[ch]
        rp, cp = ch_to_phase[ch]
        bl = _phase_black_level(calib.black_level, rp, cp)
        cnts = @view full_counts[:, ch]

        n = 0
        min_v = 65535
        max_v = 0
        sum_v = 0.0
        below_black = 0
        clipped = 0
        h_lin = zeros(Int, bins)

        @inbounds for idx in 1:65536
            c = cnts[idx]
            c == 0 && continue
            v = idx - 1
            n += c
            if v < min_v
                min_v = v
            end
            if v > max_v
                max_v = v
            end
            fv = Float64(v)
            sum_v += fv * c
            if fv <= bl
                below_black += c
            end
            if fv >= wl
                clipped += c
            end
            b = clamp(floor(Int, fv * inv_wl_bins) + 1, 1, bins)
            h_lin[b] += c
        end

        if n == 0
            min_v = 0
            max_v = 0
            mean_v = 0.0
            std_v = 0.0
            p1 = 0.0
            p50 = 0.0
            p99 = 0.0
            below_pct = 0.0
            clip_pct = 0.0
        else
            mean_v = sum_v / n
            var_acc = 0.0
            @inbounds for idx in 1:65536
                c = cnts[idx]
                c == 0 && continue
                d = Float64(idx - 1) - mean_v
                var_acc += d * d * c
            end
            std_v = n > 1 ? sqrt(var_acc / (n - 1)) : 0.0
            p1  = _quantile_from_hist(cnts, n, 0.01)
            p50 = _quantile_from_hist(cnts, n, 0.50)
            p99 = _quantile_from_hist(cnts, n, 0.99)
            below_pct = 100.0 * below_black / n
            clip_pct  = 100.0 * clipped / n
        end

        channels[ch] = ChannelStats(
            name,
            n,
            min_v,
            max_v,
            mean_v,
            p50,
            std_v,
            p1,
            p50,
            p99,
            bl,
            wl,
            below_black,
            below_pct,
            clipped,
            clip_pct,
        )
        hist_linear[name] = h_lin
        hist_log[name] = [log10(1.0 + Float64(c)) for c in h_lin]
    end

    return RawAnalysis(
        w,
        h,
        total_pixels,
        false,
        raw.cfa_string,
        copy(calib.black_level),
        wl,
        channels,
        bins,
        hist_edges,
        hist_linear,
        hist_log,
    )
end

"""
    probe_pixel(raw::RawSensorData, calib::ColorCalibration, x::Integer, y::Integer;
                mode::Symbol=:bayer_color, apply_warp::Bool=false) -> PixelProbe

Probes the exact raw sensor DN, CFA channel label (`R`, `G1`, `G2`, `B`), phase black level,
black-subtracted and normalized values, plus the 5x5 sensor neighborhood around 0-based `(x, y)`.
When `apply_warp=true` and `mode !== :bayer_color`, `(x, y)` is mapped through the DNG warp
opcode back to the underlying raw sensor photosite.
"""
function probe_pixel(
    raw::RawSensorData,
    calib::ColorCalibration,
    x::Integer,
    y::Integer;
    mode::Symbol=:bayer_color,
    apply_warp::Bool=false,
)::PixelProbe
    h, w = size(raw.raw)
    is_mono = raw.is_monochrome || calib.is_monochrome
    px = Int(x)
    py = Int(y)
    if apply_warp && (is_mono || mode !== :bayer_color)
        warps = _extract_warp_opcodes(calib.opcodes)
        if !isempty(warps)
            ch = is_mono ? 1 : (mode === :channel_r ? 1 : (mode === :channel_b ? 3 : 2))
            xs, ys = _eval_warp_chain(warps, ch, Float64(px) + 0.5, Float64(py) + 0.5, Float64(w), Float64(h))
            px = floor(Int, xs)
            py = floor(Int, ys)
        end
    end
    cx = clamp(px, 0, w - 1)
    cy = clamp(py, 0, h - 1)

    rp = (cy & 1) + 1
    cp = (cx & 1) + 1

    raw_dn = Int(raw.raw[cy + 1, cx + 1])
    labels = is_mono ? nothing : _cfa_phase_label_matrix(raw.cfa_pattern)
    cfa_label = is_mono ? "Mono" : labels[rp, cp]
    bl = _phase_black_level(calib.black_level, rp, cp)
    wl = _effective_white_level(raw, calib)
    denom = max(wl - bl, 1.0)
    black_sub = Float64(raw_dn) - bl
    norm_val = clamp(black_sub / denom, 0.0, 1.0)

    nb_dn = Matrix{Int}(undef, 5, 5)
    nb_cfa = Matrix{String}(undef, 5, 5)
    @inbounds for dy in -2:2
        ny = cy + dy
        i = dy + 3
        for dx in -2:2
            nx = cx + dx
            j = dx + 3
            if 0 <= ny < h && 0 <= nx < w
                nb_dn[i, j] = Int(raw.raw[ny + 1, nx + 1])
                nb_cfa[i, j] = is_mono ? "Mono" : labels[(ny & 1) + 1, (nx & 1) + 1]
            else
                nb_dn[i, j] = 0
                nb_cfa[i, j] = "-"
            end
        end
    end

    return PixelProbe(
        cx,
        cy,
        cfa_label,
        raw_dn,
        bl,
        black_sub,
        norm_val,
        nb_dn,
        nb_cfa,
    )
end

@inline function _srgb_oetf_f32(x::Float32)::Float32
    x = clamp(x, 0.0f0, 1.0f0)
    return x <= 0.0031308f0 ? 12.92f0 * x : 1.055f0 * (x ^ (1.0f0 / 2.4f0)) - 0.055f0
end

@inline function _apply_view_stretch(t::Float32, stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32)::UInt8
    if stretch === :linear
        v = clamp(t, 0.0f0, 1.0f0)
    elseif stretch === :gamma
        v = _srgb_oetf_f32(t)
    else # :auto
        s = clamp((t - auto_lo) * auto_inv_span, 0.0f0, 1.0f0)
        v = s <= 0.0f0 ? 0.0f0 : (s ^ (1.0f0 / 2.2f0))
    end
    return round(UInt8, 255.0f0 * clamp(v, 0.0f0, 1.0f0))
end

function _estimate_auto_stretch(
    raw_mat::Matrix{UInt16},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    vx::Int, vy::Int, vw::Int, vh::Int,
)
    # Sample ~4096 pixels evenly across the ROI for fast auto-stretch bounds
    step_x = max(1, fld(vw, 64))
    step_y = max(1, fld(vh, 64))
    samples = Float32[]
    sizehint!(samples, 4200)
    @inbounds for sy in vy:step_y:(vy + vh - 1)
        rp0 = sy & 1
        r1 = sy + 1
        for sx in vx:step_x:(vx + vw - 1)
            pidx = (rp0 << 1) + (sx & 1) + 1
            t = (Float32(raw_mat[r1, sx + 1]) - bl22[pidx]) * inv_span22[pidx]
            push!(samples, clamp(t, 0.0f0, 1.0f0))
        end
    end
    isempty(samples) && return (0.0f0, 1.0f0)
    sort!(samples)
    n = length(samples)
    lo = samples[max(1, round(Int, 0.005 * n))]
    hi = samples[min(n, max(1, round(Int, 0.995 * n)))]
    if hi - lo < 1.0f-3
        lo = 0.0f0
        hi = max(hi, 1.0f-2)
    end
    return (lo, 1.0f0 / max(hi - lo, 1.0f-4))
end

function _render_bayer_zoomed!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    pat::NTuple{4, UInt8},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    Threads.@threads for ox in 1:out_w_actual
        sx = clamp(vx + floor(Int, (ox - 1) * scale_x), 0, sensor_w - 1)
        cp0 = sx & 1
        c1 = sx + 1
        @inbounds for oy in 1:out_h
            sy = clamp(vy + floor(Int, (oy - 1) * scale_y), 0, sensor_h - 1)
            pidx = ((sy & 1) << 1) + cp0 + 1
            t = (Float32(raw_mat[sy + 1, c1]) - bl22[pidx]) * inv_span22[pidx]
            u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
            color = pat[pidx]
            if color == 0x00
                out[oy, ox, 1] = u; out[oy, ox, 2] = 0x00; out[oy, ox, 3] = 0x00
            elseif color == 0x01
                out[oy, ox, 1] = 0x00; out[oy, ox, 2] = u; out[oy, ox, 3] = 0x00
            else
                out[oy, ox, 1] = 0x00; out[oy, ox, 2] = 0x00; out[oy, ox, 3] = u
            end
        end
    end
    return out
end

function _render_bayer_overview!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    pat::NTuple{4, UInt8},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    r_rp, r_cp   = ch_to_phase[1]
    g1_rp, g1_cp = ch_to_phase[2]
    g2_rp, g2_cp = ch_to_phase[3]
    b_rp, b_cp   = ch_to_phase[4]
    r_pidx  = ((r_rp - 1) << 1) + (r_cp - 1) + 1
    g1_pidx = ((g1_rp - 1) << 1) + (g1_cp - 1) + 1
    g2_pidx = ((g2_rp - 1) << 1) + (g2_cp - 1) + 1
    b_pidx  = ((b_rp - 1) << 1) + (b_cp - 1) + 1
    max_sx0 = max(0, (sensor_w - 2) & ~1)
    max_sy0 = max(0, (sensor_h - 2) & ~1)

    Threads.@threads for ox in 1:out_w_actual
        sx0 = clamp((vx + floor(Int, (ox - 0.5) * scale_x)) & ~1, 0, max_sx0)
        @inbounds for oy in 1:out_h
            sy0 = clamp((vy + floor(Int, (oy - 0.5) * scale_y)) & ~1, 0, max_sy0)
            tr  = (Float32(raw_mat[sy0 + r_rp,  sx0 + r_cp])  - bl22[r_pidx])  * inv_span22[r_pidx]
            tg1 = (Float32(raw_mat[sy0 + g1_rp, sx0 + g1_cp]) - bl22[g1_pidx]) * inv_span22[g1_pidx]
            tg2 = (Float32(raw_mat[sy0 + g2_rp, sx0 + g2_cp]) - bl22[g2_pidx]) * inv_span22[g2_pidx]
            tb  = (Float32(raw_mat[sy0 + b_rp,  sx0 + b_cp])  - bl22[b_pidx])  * inv_span22[b_pidx]
            out[oy, ox, 1] = _apply_view_stretch(tr, stretch, auto_lo, auto_inv_span)
            out[oy, ox, 2] = _apply_view_stretch(0.5f0 * (tg1 + tg2), stretch, auto_lo, auto_inv_span)
            out[oy, ox, 3] = _apply_view_stretch(tb, stretch, auto_lo, auto_inv_span)
        end
    end
    return out
end

function _render_gray_zoomed!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    Threads.@threads for ox in 1:out_w_actual
        sx = clamp(vx + floor(Int, (ox - 1) * scale_x), 0, sensor_w - 1)
        cp0 = sx & 1
        c1 = sx + 1
        @inbounds for oy in 1:out_h
            sy = clamp(vy + floor(Int, (oy - 1) * scale_y), 0, sensor_h - 1)
            pidx = ((sy & 1) << 1) + cp0 + 1
            t = (Float32(raw_mat[sy + 1, c1]) - bl22[pidx]) * inv_span22[pidx]
            u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
            out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
        end
    end
    return out
end

function _render_gray_overview!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    max_sx0 = max(0, (sensor_w - 2) & ~1)
    max_sy0 = max(0, (sensor_h - 2) & ~1)
    Threads.@threads for ox in 1:out_w_actual
        sx0 = clamp((vx + floor(Int, (ox - 0.5) * scale_x)) & ~1, 0, max_sx0)
        @inbounds for oy in 1:out_h
            sy0 = clamp((vy + floor(Int, (oy - 0.5) * scale_y)) & ~1, 0, max_sy0)
            t00 = (Float32(raw_mat[sy0 + 1, sx0 + 1]) - bl22[1]) * inv_span22[1]
            t01 = (Float32(raw_mat[sy0 + 1, sx0 + 2]) - bl22[2]) * inv_span22[2]
            t10 = (Float32(raw_mat[sy0 + 2, sx0 + 1]) - bl22[3]) * inv_span22[3]
            t11 = (Float32(raw_mat[sy0 + 2, sx0 + 2]) - bl22[4]) * inv_span22[4]
            u = _apply_view_stretch(0.25f0 * (t00 + t01 + t10 + t11), stretch, auto_lo, auto_inv_span)
            out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
        end
    end
    return out
end

function _render_channel_view!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    pat::NTuple{4, UInt8},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    mode::Symbol,
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    ch_idx = mode === :channel_r ? 1 : (mode === :channel_g1 ? 2 : (mode === :channel_g2 ? 3 : 4))
    rp, cp = ch_to_phase[ch_idx]
    r_off = rp - 1
    c_off = cp - 1
    ch_pidx = (r_off << 1) + c_off + 1
    bl_ch = bl22[ch_pidx]
    inv_span_ch = inv_span22[ch_pidx]
    max_sx = sensor_w - 1 - ((sensor_w - 1 - c_off) & 1)
    max_sy = sensor_h - 1 - ((sensor_h - 1 - r_off) & 1)

    Threads.@threads for ox in 1:out_w_actual
        sx_raw = vx + floor(Int, (ox - 1) * scale_x)
        sx = clamp(((sx_raw - c_off) & ~1) + c_off, c_off, max_sx)
        c1 = sx + 1
        @inbounds for oy in 1:out_h
            sy_raw = vy + floor(Int, (oy - 1) * scale_y)
            sy = clamp(((sy_raw - r_off) & ~1) + r_off, r_off, max_sy)
            t = (Float32(raw_mat[sy + 1, c1]) - bl_ch) * inv_span_ch
            u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
            out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
        end
    end
    return out
end

function _render_mono_warped!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    warps::Vector{_WarpOpcode},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    max_fx = Float64(sensor_w)
    max_fy = Float64(sensor_h)

    @inline function _sample_mono(r1::Int, c1::Int)::Float32
        pidx = (((r1 - 1) & 1) << 1) + ((c1 - 1) & 1) + 1
        @inbounds return (Float32(raw_mat[r1, c1]) - bl22[pidx]) * inv_span22[pidx]
    end

    Threads.@threads for ox in 1:out_w_actual
        xd = Float64(vx) + (Float64(ox) - 0.5) * scale_x
        @inbounds for oy in 1:out_h
            yd = Float64(vy) + (Float64(oy) - 0.5) * scale_y
            xs, ys = _eval_warp_chain(warps, 1, xd, yd, sw_f, sh_f)
            if xs < 0.0 || xs > sw_f || ys < 0.0 || ys > sh_f
                out[oy, ox, 1] = 0x00; out[oy, ox, 2] = 0x00; out[oy, ox, 3] = 0x00
            else
                fx = clamp(xs + 0.5, 1.0, max_fx)
                fy = clamp(ys + 0.5, 1.0, max_fy)
                x0 = floor(Int, fx); y0 = floor(Int, fy)
                x1 = min(x0 + 1, sensor_w); y1 = min(y0 + 1, sensor_h)
                tx = Float32(fx - x0); ty = Float32(fy - y0)
                v00 = _sample_mono(y0, x0); v10 = _sample_mono(y0, x1)
                v01 = _sample_mono(y1, x0); v11 = _sample_mono(y1, x1)
                t = (v00 + tx * (v10 - v00)) * (1.0f0 - ty) + (v01 + tx * (v11 - v01)) * ty
                u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
                out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
            end
        end
    end
    return out
end

function _render_gray_warped!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    warps::Vector{_WarpOpcode},
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    nb_x = sensor_w ÷ 2
    nb_y = sensor_h ÷ 2
    max_bx = Float64(max(1, nb_x))
    max_by = Float64(max(1, nb_y))

    @inline function _block_gray(by::Int, bx::Int)::Float32
        r0 = (by - 1) << 1
        c0 = (bx - 1) << 1
        @inbounds begin
            t00 = (Float32(raw_mat[r0 + 1, c0 + 1]) - bl22[1]) * inv_span22[1]
            t01 = (Float32(raw_mat[r0 + 1, c0 + 2]) - bl22[2]) * inv_span22[2]
            t10 = (Float32(raw_mat[r0 + 2, c0 + 1]) - bl22[3]) * inv_span22[3]
            t11 = (Float32(raw_mat[r0 + 2, c0 + 2]) - bl22[4]) * inv_span22[4]
        end
        return 0.25f0 * (t00 + t01 + t10 + t11)
    end

    Threads.@threads for ox in 1:out_w_actual
        xd = Float64(vx) + (Float64(ox) - 0.5) * scale_x
        @inbounds for oy in 1:out_h
            yd = Float64(vy) + (Float64(oy) - 0.5) * scale_y
            xs, ys = _eval_warp_chain(warps, 2, xd, yd, sw_f, sh_f)
            if xs < 0.0 || xs > sw_f || ys < 0.0 || ys > sh_f || nb_x < 1 || nb_y < 1
                out[oy, ox, 1] = 0x00; out[oy, ox, 2] = 0x00; out[oy, ox, 3] = 0x00
            else
                fx = clamp(0.5 * xs + 0.5, 1.0, max_bx)
                fy = clamp(0.5 * ys + 0.5, 1.0, max_by)
                x0 = floor(Int, fx); y0 = floor(Int, fy)
                x1 = min(x0 + 1, nb_x); y1 = min(y0 + 1, nb_y)
                tx = Float32(fx - x0); ty = Float32(fy - y0)
                v00 = _block_gray(y0, x0); v10 = _block_gray(y0, x1)
                v01 = _block_gray(y1, x0); v11 = _block_gray(y1, x1)
                t = (v00 + tx * (v10 - v00)) * (1.0f0 - ty) + (v01 + tx * (v11 - v01)) * ty
                u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
                out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
            end
        end
    end
    return out
end

function _render_channel_warped!(
    out::Array{UInt8, 3},
    raw_mat::Matrix{UInt16},
    pat::NTuple{4, UInt8},
    bl22::NTuple{4, Float32},
    inv_span22::NTuple{4, Float32},
    warps::Vector{_WarpOpcode},
    mode::Symbol,
    vx::Int, vy::Int,
    scale_x::Float64, scale_y::Float64,
    stretch::Symbol, auto_lo::Float32, auto_inv_span::Float32,
)
    sensor_h, sensor_w = size(raw_mat)
    out_h, out_w_actual, _ = size(out)
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    ch_idx = mode === :channel_r ? 1 : (mode === :channel_g1 ? 2 : (mode === :channel_g2 ? 3 : 4))
    warp_plane = mode === :channel_r ? 1 : (mode === :channel_b ? 3 : 2)
    rp, cp = ch_to_phase[ch_idx]
    r_off = rp - 1
    c_off = cp - 1
    ch_pidx = (r_off << 1) + c_off + 1
    bl_ch = bl22[ch_pidx]
    inv_span_ch = inv_span22[ch_pidx]
    nx = (sensor_w - 1 - c_off) ÷ 2 + 1
    ny = (sensor_h - 1 - r_off) ÷ 2 + 1
    max_fx = Float64(max(1, nx))
    max_fy = Float64(max(1, ny))
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)

    Threads.@threads for ox in 1:out_w_actual
        xd = Float64(vx) + (Float64(ox) - 0.5) * scale_x
        @inbounds for oy in 1:out_h
            yd = Float64(vy) + (Float64(oy) - 0.5) * scale_y
            xs, ys = _eval_warp_chain(warps, warp_plane, xd, yd, sw_f, sh_f)
            if xs < 0.0 || xs > sw_f || ys < 0.0 || ys > sh_f || nx < 1 || ny < 1
                out[oy, ox, 1] = 0x00; out[oy, ox, 2] = 0x00; out[oy, ox, 3] = 0x00
            else
                # Channel photosite (k_1based) sits at sensor coordinate c_off + 2*(k-1) + 0.5
                fx = clamp(0.5 * (xs - Float64(c_off) - 0.5) + 1.0, 1.0, max_fx)
                fy = clamp(0.5 * (ys - Float64(r_off) - 0.5) + 1.0, 1.0, max_fy)
                x0 = floor(Int, fx); y0 = floor(Int, fy)
                x1 = min(x0 + 1, nx); y1 = min(y0 + 1, ny)
                tx = Float32(fx - x0); ty = Float32(fy - y0)
                c0 = c_off + 2 * (x0 - 1) + 1
                c1 = c_off + 2 * (x1 - 1) + 1
                r0 = r_off + 2 * (y0 - 1) + 1
                r1 = r_off + 2 * (y1 - 1) + 1
                v00 = (Float32(raw_mat[r0, c0]) - bl_ch) * inv_span_ch
                v10 = (Float32(raw_mat[r0, c1]) - bl_ch) * inv_span_ch
                v01 = (Float32(raw_mat[r1, c0]) - bl_ch) * inv_span_ch
                v11 = (Float32(raw_mat[r1, c1]) - bl_ch) * inv_span_ch
                t = (v00 + tx * (v10 - v00)) * (1.0f0 - ty) + (v01 + tx * (v11 - v01)) * ty
                u = _apply_view_stretch(t, stretch, auto_lo, auto_inv_span)
                out[oy, ox, 1] = u; out[oy, ox, 2] = u; out[oy, ox, 3] = u
            end
        end
    end
    return out
end

"""
    render_raw_view(raw::RawSensorData, calib::ColorCalibration;
                    mode::Symbol=:bayer_color, x::Int=0, y::Int=0, w::Int=0, h::Int=0,
                    out_w::Int=1024, stretch::Symbol=:auto, apply_warp::Bool=false) -> Array{UInt8, 3}

Fast multithreaded raw sensor viewport renderer supporting `:bayer_color`, `:raw_gray`,
`:channel_r`, `:channel_g1`, `:channel_g2`, `:channel_b` and `:auto`, `:linear`, `:gamma`
stretch modes. Uses exact nearest-neighbor pixel replication when zoomed in (`w <= out_w`)
so individual Bayer photosites remain razor sharp. When `apply_warp=true` and the DNG
contains a geometric warp opcode, applies the transform to all non-Bayer views (`:raw_gray`
and single-channel `:channel_*`); `:bayer_color` is never warped.
"""
function render_raw_view(
    raw::RawSensorData,
    calib::ColorCalibration;
    mode::Symbol=:bayer_color,
    x::Int=0,
    y::Int=0,
    w::Int=0,
    h::Int=0,
    out_w::Int=1024,
    stretch::Symbol=:auto,
    apply_warp::Bool=false,
)::Array{UInt8, 3}
    mode in (:bayer_color, :raw_gray, :mono, :channel_r, :channel_g1, :channel_g2, :channel_b) ||
        throw(ArgumentError("Unsupported render_raw_view mode: $(mode)"))
    stretch in (:auto, :linear, :gamma) ||
        throw(ArgumentError("Unsupported render_raw_view stretch: $(stretch)"))

    is_mono = raw.is_monochrome || calib.is_monochrome
    eff_mode = (is_mono || mode === :mono) ? :raw_gray : mode

    sensor_h, sensor_w = size(raw.raw)
    vx, vy, vw, vh = if w <= 0 || h <= 0
        (0, 0, sensor_w, sensor_h)
    else
        vx_ = clamp(x, 0, sensor_w - 1)
        vy_ = clamp(y, 0, sensor_h - 1)
        (vx_, vy_, clamp(w, 1, sensor_w - vx_), clamp(h, 1, sensor_h - vy_))
    end

    out_w_actual = max(1, out_w)
    out_h = out_w_actual == vw ? vh : max(1, round(Int, out_w_actual * (vh / vw)))

    wl = Float32(_effective_white_level(raw, calib))
    bl00 = Float32(_phase_black_level(calib.black_level, 1, 1))
    bl01 = Float32(_phase_black_level(calib.black_level, 1, 2))
    bl10 = Float32(_phase_black_level(calib.black_level, 2, 1))
    bl11 = Float32(_phase_black_level(calib.black_level, 2, 2))
    bl22 = (bl00, bl01, bl10, bl11)
    inv_span22 = (
        1.0f0 / max(wl - bl00, 1.0f0),
        1.0f0 / max(wl - bl01, 1.0f0),
        1.0f0 / max(wl - bl10, 1.0f0),
        1.0f0 / max(wl - bl11, 1.0f0),
    )

    auto_lo, auto_inv_span = stretch === :auto ?
        _estimate_auto_stretch(raw.raw, bl22, inv_span22, vx, vy, vw, vh) :
        (0.0f0, 1.0f0)

    out = Array{UInt8, 3}(undef, out_h, out_w_actual, 3)
    scale_x = Float64(vw) / Float64(out_w_actual)
    scale_y = Float64(vh) / Float64(out_h)
    zoomed_in = (vw <= out_w_actual)
    warps = (apply_warp && (is_mono || eff_mode !== :bayer_color)) ? _extract_warp_opcodes(calib.opcodes) : _WarpOpcode[]

    if eff_mode === :bayer_color
        if zoomed_in
            _render_bayer_zoomed!(out, raw.raw, raw.cfa_pattern, bl22, inv_span22, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        else
            _render_bayer_overview!(out, raw.raw, raw.cfa_pattern, bl22, inv_span22, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        end
    elseif eff_mode === :raw_gray
        if !isempty(warps)
            if is_mono
                _render_mono_warped!(out, raw.raw, bl22, inv_span22, warps, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
            else
                _render_gray_warped!(out, raw.raw, bl22, inv_span22, warps, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
            end
        elseif zoomed_in
            _render_gray_zoomed!(out, raw.raw, bl22, inv_span22, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        else
            _render_gray_overview!(out, raw.raw, bl22, inv_span22, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        end
    else
        if !isempty(warps)
            _render_channel_warped!(out, raw.raw, raw.cfa_pattern, bl22, inv_span22, warps, eff_mode, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        else
            _render_channel_view!(out, raw.raw, raw.cfa_pattern, bl22, inv_span22, eff_mode, vx, vy, scale_x, scale_y, stretch, auto_lo, auto_inv_span)
        end
    end

    return out
end
