# Scientific Raw Sensor Noise Analysis
# Operates directly on untouched UInt16 Bayer CFA photosites (pre-demosaic, linear DN)
# Computes:
#  - Per-channel Poisson-Gaussian noise model (Read Noise sigma_read, System Gain g, Dynamic Range, FWC)
#  - Log-binned Photon Transfer Curve (PTC) & SNR vs. Exposure (EV) curves via 2D Haar local variance
#  - Row & Column fixed-pattern banding estimates
#  - G1 vs G2 green-channel imbalance / crosstalk diagnostic
#  - Isolated hot/dead pixel candidate detection
#  - Spatial noise/SNR heatmap & interactive raw patch inspector with amplified noise residual

"""
    _haar_tile_stats(raw_mat, bl, wl, r_off, c_off, tr, tc, tile_sub) -> (mean_sig, var_haar, var_raw, valid)

Computes mean signal above black and unbiased 2D Haar diagonal-difference noise variance
on a `tile_sub x tile_sub` sub-channel patch starting at sub-channel index `(tr, tc)`.
The 2D Haar stencil `0.5 * (p00 - p01 - p10 + p11)` cancels constant offsets and linear
horizontal/vertical illumination ramps while preserving uncorrelated white noise variance exactly.
"""
@inline function _haar_tile_stats(
    raw_mat::Matrix{UInt16},
    bl::Float64,
    wl::Float64,
    r_off::Int,
    c_off::Int,
    tr::Int,
    tc::Int,
    tile_sub::Int,
)
    # 1-based start in raw_mat for sub-channel tile (tr, tc) (0-based tile indices)
    r0 = tr * tile_sub * 2 + r_off + 1
    c0 = tc * tile_sub * 2 + c_off + 1
    h, w = size(raw_mat)
    r_last = r0 + (tile_sub - 1) * 2
    c_last = c0 + (tile_sub - 1) * 2
    if r_last > h || c_last > w
        return (0.0, 0.0, 0.0, false)
    end

    n = tile_sub * tile_sub
    sum_s = 0.0
    sum_s2 = 0.0
    clipped = 0
    clip_hi = wl - 1.0
    @inbounds for j in 0:(tile_sub - 1)
        cc = c0 + 2 * j
        for i in 0:(tile_sub - 1)
            rr = r0 + 2 * i
            dn = Float64(raw_mat[rr, cc])
            if dn >= clip_hi
                clipped += 1
            end
            s = dn - bl
            sum_s += s
            sum_s2 += s * s
        end
    end
    # Exclude heavily clipped tiles (>5% saturated) from PTC fit
    if clipped > max(2, n ÷ 20)
        return (sum_s / n, 0.0, 0.0, false)
    end

    mu = sum_s / n
    var_raw = max(0.0, sum_s2 / n - mu * mu)

    # 2D Haar diagonal detail variance: d = 0.5*(p00 - p01 - p10 + p11) => E[d^2] = sigma^2
    # Also compute horizontal/vertical gradient check to reject strong texture/edges
    m = (tile_sub - 1) * (tile_sub - 1)
    sum_d2 = 0.0
    sum_abs_d = 0.0
    @inbounds for j in 0:(tile_sub - 2)
        cc0 = c0 + 2 * j
        cc1 = cc0 + 2
        for i in 0:(tile_sub - 2)
            rr0 = r0 + 2 * i
            rr1 = rr0 + 2
            p00 = Float64(raw_mat[rr0, cc0])
            p01 = Float64(raw_mat[rr0, cc1])
            p10 = Float64(raw_mat[rr1, cc0])
            p11 = Float64(raw_mat[rr1, cc1])
            d = 0.5 * (p00 - p01 - p10 + p11)
            sum_d2 += d * d
            sum_abs_d += abs(d)
        end
    end
    var_haar = sum_d2 / m
    # MAD-like Gaussian consistency check: for Gaussian noise E[|d|] = sqrt(2/pi) * sigma ~= 0.7979 * sigma
    # Strong edges/outliers inflate var_haar relative to (mean_abs / 0.7979)^2
    sigma_mad = (sum_abs_d / m) / 0.7978845608
    var_robust = min(var_haar, 1.35 * sigma_mad * sigma_mad)

    return (mu, var_robust, var_raw, true)
end

function _fit_poisson_gaussian(bin_mu::Vector{Float64}, bin_var::Vector{Float64}, bin_w::Vector{Float64})
    # Fit variance = sigma_read^2 + g * mu using iteratively reweighted least squares (Huber-like)
    n = length(bin_mu)
    if n < 2
        v0 = n == 1 ? max(0.0, bin_var[1]) : 0.0
        return (sqrt(v0), 0.0, 0.0)
    end

    w = copy(bin_w)
    a = 0.0 # intercept = read_var
    b = 0.0 # slope = gain (DN / e-)

    for iter in 1:4
        sw = 0.0; sx = 0.0; sy = 0.0; sxx = 0.0; sxy = 0.0
        for i in 1:n
            wi = w[i]
            xi = bin_mu[i]
            yi = bin_var[i]
            sw  += wi
            sx  += wi * xi
            sy  += wi * yi
            sxx += wi * xi * xi
            sxy += wi * xi * yi
        end
        denom = sw * sxx - sx * sx
        if denom <= 1e-12
            a = max(0.0, sy / max(sw, 1e-12))
            b = 0.0
            break
        end
        b = (sw * sxy - sx * sy) / denom
        a = (sy - b * sx) / sw

        # Enforce physical non-negativity
        if b < 0.0
            b = 0.0
            a = max(0.0, sy / max(sw, 1e-12))
        end
        if a < 0.0
            a = 0.0
            b = sxx > 1e-12 ? max(0.0, sxy / sxx) : 0.0
        end

        # Downweight high-residual textured bins (asymmetric: penalize upward outliers more strongly)
        if iter < 4
            for i in 1:n
                pred = a + b * bin_mu[i]
                res = bin_var[i] - pred
                scale = max(1.0, 0.25 * max(pred, 1.0))
                if res > 0.0
                    w[i] = bin_w[i] / (1.0 + (res / scale)^2)
                else
                    w[i] = bin_w[i] / (1.0 + 0.25 * (res / scale)^2)
                end
            end
        end
    end

    # Compute R^2 on log-variance for fit quality indicator
    log_y = [log10(max(v, 1e-4)) for v in bin_var]
    mean_ly = mean(log_y)
    ss_tot = sum((ly - mean_ly)^2 for ly in log_y)
    ss_res = sum((log10(max(bin_var[i], 1e-4)) - log10(max(a + b * bin_mu[i], 1e-4)))^2 for i in 1:n)
    r2 = ss_tot > 1e-12 ? clamp(1.0 - ss_res / ss_tot, 0.0, 1.0) : 0.0

    return (sqrt(max(a, 0.0)), max(b, 0.0), r2)
end

@inline function _haar_tile_stats_mono(
    raw_mat::Matrix{UInt16},
    bl::Float64,
    wl::Float64,
    tr::Int,
    tc::Int,
    tile_px::Int,
)
    r0 = tr * tile_px + 1
    c0 = tc * tile_px + 1
    h, w = size(raw_mat)
    r_last = r0 + tile_px - 1
    c_last = c0 + tile_px - 1
    if r_last > h || c_last > w
        return (0.0, 0.0, 0.0, false)
    end

    n = tile_px * tile_px
    sum_s = 0.0
    sum_s2 = 0.0
    clipped = 0
    clip_hi = wl - 1.0
    @inbounds for j in 0:(tile_px - 1)
        cc = c0 + j
        for i in 0:(tile_px - 1)
            rr = r0 + i
            dn = Float64(raw_mat[rr, cc])
            if dn >= clip_hi
                clipped += 1
            end
            s = dn - bl
            sum_s += s
            sum_s2 += s * s
        end
    end
    if clipped > max(2, n ÷ 20)
        return (sum_s / n, 0.0, 0.0, false)
    end

    mu = sum_s / n
    var_raw = max(0.0, sum_s2 / n - mu * mu)

    m = (tile_px - 1) * (tile_px - 1)
    sum_d2 = 0.0
    sum_abs_d = 0.0
    @inbounds for j in 0:(tile_px - 2)
        cc0 = c0 + j
        cc1 = cc0 + 1
        for i in 0:(tile_px - 2)
            rr0 = r0 + i
            rr1 = rr0 + 1
            p00 = Float64(raw_mat[rr0, cc0])
            p01 = Float64(raw_mat[rr0, cc1])
            p10 = Float64(raw_mat[rr1, cc0])
            p11 = Float64(raw_mat[rr1, cc1])
            d = 0.5 * (p00 - p01 - p10 + p11)
            sum_d2 += d * d
            sum_abs_d += abs(d)
        end
    end
    var_haar = sum_d2 / m
    sigma_mad = (sum_abs_d / m) / 0.7978845608
    var_robust = min(var_haar, 1.35 * sigma_mad * sigma_mad)

    return (mu, var_robust, var_raw, true)
end

function _analyze_mono_tiles!(
    tile_mu::Matrix{Float32},
    tile_var::Matrix{Float32},
    tile_valid::Matrix{Bool},
    raw_mat::Matrix{UInt16},
    bl::Float64,
    wl::Float64,
    tile_px::Int,
)
    nt_r, nt_c = size(tile_mu)
    Threads.@threads for tc in 0:(nt_c - 1)
        @inbounds for tr in 0:(nt_r - 1)
            mu, v_haar, _, ok = _haar_tile_stats_mono(raw_mat, bl, wl, tr, tc, tile_px)
            tile_mu[tr + 1, tc + 1] = Float32(mu)
            tile_var[tr + 1, tc + 1] = Float32(v_haar)
            tile_valid[tr + 1, tc + 1] = ok
        end
    end
    return nothing
end

function _detect_outliers_and_banding_mono(
    raw_mat::Matrix{UInt16},
    calib::ColorCalibration,
    bl::Float64,
    wl::Float64,
)
    h, w = size(raw_mat)
    crop_x0, crop_y0, crop_w, crop_h, _ = _compute_stage1_crop(w, h, calib, true)

    hot_thresh = max(800.0, 0.25 * (wl - bl))
    nchunks = min(max(Threads.nthreads(), 1), max(crop_w ÷ 4, 1))
    hot_counts = zeros(Int, nchunks)
    dead_counts = zeros(Int, nchunks)
    top_hot = [Vector{Tuple{Float64, Int, Int, String, Int}}() for _ in 1:nchunks]

    c_min = max(2, crop_x0 + 2)
    c_max = min(w - 1, crop_x0 + crop_w - 1)
    r_min = max(2, crop_y0 + 2)
    r_max = min(h - 1, crop_y0 + crop_h - 1)

    if c_max >= c_min && r_max >= r_min
        span_c = c_max - c_min + 1
        Threads.@threads for chunk in 1:nchunks
            cs = c_min + div((chunk - 1) * span_c, nchunks)
            ce = c_min + div(chunk * span_c, nchunks) - 1
            hc = 0
            dc = 0
            th = top_hot[chunk]
            @inbounds for c in cs:ce
                for r in r_min:r_max
                    val = Float64(raw_mat[r, c])
                    n1 = Float64(raw_mat[r - 1, c])
                    n2 = Float64(raw_mat[r + 1, c])
                    n3 = Float64(raw_mat[r, c - 1])
                    n4 = Float64(raw_mat[r, c + 1])
                    nmax = max(max(n1, n2), max(n3, n4))
                    nmin = min(min(n1, n2), min(n3, n4))
                    diff_hot = val - nmax
                    if diff_hot > hot_thresh && (nmax - nmin) < 0.35 * diff_hot
                        hc += 1
                        if length(th) < 12 || diff_hot > th[end][1]
                            push!(th, (diff_hot, c - 1, r - 1, "Mono", Int(raw_mat[r, c])))
                            sort!(th; by = x -> -x[1])
                            if length(th) > 12
                                resize!(th, 12)
                            end
                        end
                    elseif val <= 1.0 && nmin > max(bl + 200.0, 400.0) && (nmax - nmin) < 0.35 * nmin
                        dc += 1
                    end
                end
            end
            hot_counts[chunk] = hc
            dead_counts[chunk] = dc
        end
    end

    total_hot = sum(hot_counts)
    total_dead = sum(dead_counts)
    all_top_hot = Tuple{Float64, Int, Int, String, Int}[]
    for th in top_hot
        append!(all_top_hot, th)
    end
    sort!(all_top_hot; by = x -> -x[1])
    if length(all_top_hot) > 12
        resize!(all_top_hot, 12)
    end

    # Full-resolution row and column fixed-pattern banding
    col_step = max(1, w ÷ 256)
    row_step = max(1, h ÷ 256)

    row_meds = Float64[]
    sizehint!(row_meds, h)
    buf_r = Float64[]
    @inbounds for r in 1:h
        empty!(buf_r)
        for c in 1:col_step:w
            push!(buf_r, Float64(raw_mat[r, c]))
        end
        isempty(buf_r) || push!(row_meds, median(buf_r))
    end

    col_meds = Float64[]
    sizehint!(col_meds, w)
    buf_c = Float64[]
    @inbounds for c in 1:w
        empty!(buf_c)
        for r in 1:row_step:h
            push!(buf_c, Float64(raw_mat[r, c]))
        end
        isempty(buf_c) || push!(col_meds, median(buf_c))
    end

    row_hp = length(row_meds) >= 5 ? [abs(row_meds[i] - 0.5 * (row_meds[i - 1] + row_meds[i + 1])) for i in 2:(length(row_meds) - 1)] : Float64[]
    col_hp = length(col_meds) >= 5 ? [abs(col_meds[i] - 0.5 * (col_meds[i - 1] + col_meds[i + 1])) for i in 2:(length(col_meds) - 1)] : Float64[]
    row_banding_dn = isempty(row_hp) ? 0.0 : (median(row_hp) / 0.67448975) * sqrt(2.0 / 3.0)
    col_banding_dn = isempty(col_hp) ? 0.0 : (median(col_hp) / 0.67448975) * sqrt(2.0 / 3.0)

    return (
        hot_pixel_count = total_hot,
        dead_pixel_count = total_dead,
        hot_threshold_dn = hot_thresh,
        top_hot_pixels = [
            Dict{String, Any}(
                "x" => x, "y" => y, "channel" => ch, "raw_dn" => dn, "excess_dn" => round(diff, digits=1)
            )
            for (diff, x, y, ch, dn) in all_top_hot
        ],
        row_banding_dn = row_banding_dn,
        col_banding_dn = col_banding_dn,
    )
end

function _analyze_noise_mono(
    raw::RawSensorData,
    calib::ColorCalibration,
    tile_sub::Int,
    t0::UInt64,
)::Dict{String, Any}
    raw_mat = raw.raw
    h, w = size(raw_mat)
    wl = _effective_white_level(raw, calib)
    bl = isempty(calib.black_level) ? 0.0 : (sum(calib.black_level) / length(calib.black_level))
    max_sig = max(wl - bl, 1.0)

    tile_px = max(8, tile_sub * 2)
    nt_r = max(1, h ÷ tile_px)
    nt_c = max(1, w ÷ tile_px)

    t_mu = Matrix{Float32}(undef, nt_r, nt_c)
    t_var = Matrix{Float32}(undef, nt_r, nt_c)
    t_ok = Matrix{Bool}(undef, nt_r, nt_c)
    _analyze_mono_tiles!(t_mu, t_var, t_ok, raw_mat, bl, wl, tile_px)

    nbins = 24
    log_min = 0.0
    log_max = log10(max_sig)
    bins_mu = [Float64[] for _ in 1:nbins]
    bins_var = [Float64[] for _ in 1:nbins]
    total_valid_tiles = 0

    @inbounds for j in 1:nt_c, i in 1:nt_r
        t_ok[i, j] || continue
        mu = Float64(t_mu[i, j])
        vr = Float64(t_var[i, j])
        (mu >= 1.0 && vr >= 0.0 && isfinite(mu) && isfinite(vr)) || continue
        total_valid_tiles += 1
        b = clamp(floor(Int, ((log10(mu) - log_min) / max(log_max - log_min, 1e-6)) * nbins) + 1, 1, nbins)
        push!(bins_mu[b], mu)
        push!(bins_var[b], vr)
    end

    ptc_points = Vector{Dict{String, Any}}()
    fit_mu = Float64[]
    fit_var = Float64[]
    fit_w = Float64[]

    for b in 1:nbins
        cnt = length(bins_var[b])
        cnt >= 4 || continue
        perm = sortperm(bins_var[b])
        q_end = max(3, round(Int, 0.25 * cnt))
        q_idx = perm[1:min(q_end, cnt)]
        q_mu = median([bins_mu[b][idx] for idx in q_idx])
        q_var = median([bins_var[b][idx] for idx in q_idx])
        q_std = sqrt(max(q_var, 0.0))
        snr_lin = q_std > 1e-6 ? q_mu / q_std : 0.0
        snr_db = snr_lin > 1e-6 ? 20.0 * log10(snr_lin) : -20.0
        ev_below_clip = log2(max(q_mu, 0.5) / max_sig)

        push!(ptc_points, Dict{String, Any}(
            "signal_dn" => round(q_mu, digits=2),
            "noise_std_dn" => round(q_std, digits=3),
            "noise_var" => round(q_var, digits=3),
            "snr_db" => round(snr_db, digits=2),
            "snr_linear" => round(snr_lin, digits=2),
            "ev_below_clip" => round(ev_below_clip, digits=2),
            "tile_count" => cnt,
        ))
        push!(fit_mu, q_mu)
        push!(fit_var, q_var)
        push!(fit_w, sqrt(Float64(cnt)) / max(q_mu, 10.0))
    end

    read_noise_dn, gain_dn_per_e, fit_r2 = _fit_poisson_gaussian(fit_mu, fit_var, fit_w)
    lowest_bin_std = isempty(ptc_points) ? 0.0 : Float64(ptc_points[1]["noise_std_dn"])
    eff_read_noise = read_noise_dn > 0.05 ? read_noise_dn : lowest_bin_std
    dr_ev = eff_read_noise > 1e-4 ? log2(max_sig / eff_read_noise) : 0.0
    fwc_e = gain_dn_per_e > 1e-6 ? max_sig / gain_dn_per_e : 0.0
    e_per_dn = gain_dn_per_e > 1e-6 ? 1.0 / gain_dn_per_e : 0.0
    read_noise_e = gain_dn_per_e > 1e-6 ? eff_read_noise / gain_dn_per_e : 0.0

    snr_shadow = _eval_model_snr_db(0.02 * max_sig, eff_read_noise, gain_dn_per_e)
    snr_midtone = _eval_model_snr_db(0.18 * max_sig, eff_read_noise, gain_dn_per_e)
    snr_highlight = _eval_model_snr_db(0.65 * max_sig, eff_read_noise, gain_dn_per_e)

    mono_ch = Dict{String, Any}(
        "name" => "Mono",
        "black_level" => bl,
        "white_level" => wl,
        "valid_tiles" => total_valid_tiles,
        "read_noise_dn" => round(eff_read_noise, digits=3),
        "read_noise_e" => round(read_noise_e, digits=2),
        "gain_dn_per_e" => round(gain_dn_per_e, digits=5),
        "e_per_dn" => round(e_per_dn, digits=3),
        "full_well_e" => round(fwc_e, digits=0),
        "dynamic_range_ev" => round(dr_ev, digits=2),
        "fit_r2" => round(fit_r2, digits=4),
        "snr_shadow_db" => round(snr_shadow, digits=2),
        "snr_midtone_db" => round(snr_midtone, digits=2),
        "snr_highlight_db" => round(snr_highlight, digits=2),
        "ptc_points" => ptc_points,
    )

    presets = _find_quiet_presets(t_mu, t_var, t_ok, max_sig, tile_px, w, h)
    diag = _detect_outliers_and_banding_mono(raw_mat, calib, bl, wl)
    elapsed_ms = (time_ns() - t0) / 1.0e6

    return Dict{String, Any}(
        "width" => w,
        "height" => h,
        "is_monochrome" => true,
        "cfa_string" => "Mono",
        "bits_per_sample" => calib.bits_per_sample,
        "white_level" => wl,
        "tile_sensor_px" => tile_px,
        "grid_rows" => nt_r,
        "grid_cols" => nt_c,
        "analysis_ms" => round(elapsed_ms, digits=1),
        "channels" => [mono_ch],
        "banding" => Dict{String, Any}(
            "row_banding_dn" => round(diag.row_banding_dn, digits=3),
            "col_banding_dn" => round(diag.col_banding_dn, digits=3),
            "ratio_row_to_col" => diag.col_banding_dn > 1e-4 ? round(diag.row_banding_dn / diag.col_banding_dn, digits=2) : 1.0,
        ),
        "green_balance" => nothing,
        "outliers" => Dict{String, Any}(
            "hot_pixel_count" => diag.hot_pixel_count,
            "dead_pixel_count" => diag.dead_pixel_count,
            "hot_threshold_dn" => round(diag.hot_threshold_dn, digits=1),
            "top_hot_pixels" => diag.top_hot_pixels,
        ),
        "presets" => presets,
    )
end

function _analyze_channel_tiles!(
    tile_mu::Matrix{Float32},
    tile_var::Matrix{Float32},
    tile_valid::Matrix{Bool},
    raw_mat::Matrix{UInt16},
    bl::Float64,
    wl::Float64,
    r_off::Int,
    c_off::Int,
    tile_sub::Int,
)
    nt_r, nt_c = size(tile_mu)
    Threads.@threads for tc in 0:(nt_c - 1)
        @inbounds for tr in 0:(nt_r - 1)
            mu, v_haar, _, ok = _haar_tile_stats(raw_mat, bl, wl, r_off, c_off, tr, tc, tile_sub)
            tile_mu[tr + 1, tc + 1] = Float32(mu)
            tile_var[tr + 1, tc + 1] = Float32(v_haar)
            tile_valid[tr + 1, tc + 1] = ok
        end
    end
    return nothing
end

function _detect_outliers_and_banding(
    raw_mat::Matrix{UInt16},
    calib::ColorCalibration,
    pat::NTuple{4, UInt8},
    bl22::NTuple{4, Float64},
    wl::Float64,
)
    h, w = size(raw_mat)
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    ch_names = ("R", "G1", "G2", "B")

    # Restrict scan to valid DefaultCrop bounds (excludes optical-black / junk edge columns like Q3)
    crop_x0, crop_y0, crop_w, crop_h, _ = _compute_stage1_crop(w, h, calib, true)

    # 1. Isolated hot / dead pixel scan (requires neighbor smoothness so sharp highlights/edges don't false-trigger)
    hot_thresh = max(800.0, 0.25 * (wl - minimum(bl22)))
    nchunks = min(max(Threads.nthreads(), 1), max(crop_w ÷ 4, 1))
    hot_counts = zeros(Int, nchunks)
    dead_counts = zeros(Int, nchunks)
    top_hot = [Vector{Tuple{Float64, Int, Int, String, Int}}() for _ in 1:nchunks]

    # Map phase (rp, cp) -> channel name
    phase_names = Matrix{String}(undef, 2, 2)
    for k in 1:4
        rp, cp = ch_to_phase[k]
        phase_names[rp, cp] = ch_names[k]
    end

    c_min = max(3, crop_x0 + 3)
    c_max = min(w - 2, crop_x0 + crop_w - 2)
    r_min = max(3, crop_y0 + 3)
    r_max = min(h - 2, crop_y0 + crop_h - 2)

    if c_max >= c_min && r_max >= r_min
        span_c = c_max - c_min + 1
        Threads.@threads for chunk in 1:nchunks
            cs = c_min + div((chunk - 1) * span_c, nchunks)
            ce = c_min + div(chunk * span_c, nchunks) - 1
            hc = 0
            dc = 0
            th = top_hot[chunk]
            @inbounds for c in cs:ce
                cp = ((c - 1) & 1) + 1
                for r in r_min:r_max
                    val = Float64(raw_mat[r, c])
                    n1 = Float64(raw_mat[r - 2, c])
                    n2 = Float64(raw_mat[r + 2, c])
                    n3 = Float64(raw_mat[r, c - 2])
                    n4 = Float64(raw_mat[r, c + 2])
                    nmax = max(max(n1, n2), max(n3, n4))
                    nmin = min(min(n1, n2), min(n3, n4))
                    diff_hot = val - nmax
                    if diff_hot > hot_thresh && (nmax - nmin) < 0.35 * diff_hot
                        hc += 1
                        if length(th) < 12 || diff_hot > th[end][1]
                            rp = ((r - 1) & 1) + 1
                            push!(th, (diff_hot, c - 1, r - 1, phase_names[rp, cp], Int(raw_mat[r, c])))
                            sort!(th; by = x -> -x[1])
                            if length(th) > 12
                                resize!(th, 12)
                            end
                        end
                    elseif val <= 1.0 && nmin > max(bl22[1] + 200.0, 400.0) && (nmax - nmin) < 0.35 * nmin
                        dc += 1
                    end
                end
            end
            hot_counts[chunk] = hc
            dead_counts[chunk] = dc
        end
    end

    total_hot = sum(hot_counts)
    total_dead = sum(dead_counts)
    all_top_hot = Tuple{Float64, Int, Int, String, Int}[]
    for th in top_hot
        append!(all_top_hot, th)
    end
    sort!(all_top_hot; by = x -> -x[1])
    if length(all_top_hot) > 12
        resize!(all_top_hot, 12)
    end

    # 2. Row vs Column fixed-pattern banding on G1 channel (2nd-order difference of row/col medians)
    g1_rp, g1_cp = ch_to_phase[2]
    g2_rp, g2_cp = ch_to_phase[3]
    r_rows = g1_rp:2:h
    c_cols = g1_cp:2:w
    # Sample up to 256 columns/rows for fast robust row/column medians
    col_step = max(2, 2 * max(1, length(c_cols) ÷ 256))
    row_step = max(2, 2 * max(1, length(r_rows) ÷ 256))

    row_meds = Float64[]
    sizehint!(row_meds, length(r_rows))
    buf_r = Float64[]
    @inbounds for r in r_rows
        empty!(buf_r)
        for c in g1_cp:col_step:w
            push!(buf_r, Float64(raw_mat[r, c]))
        end
        isempty(buf_r) || push!(row_meds, median(buf_r))
    end

    col_meds = Float64[]
    sizehint!(col_meds, length(c_cols))
    buf_c = Float64[]
    @inbounds for c in c_cols
        empty!(buf_c)
        for r in g1_rp:row_step:h
            push!(buf_c, Float64(raw_mat[r, c]))
        end
        isempty(buf_c) || push!(col_meds, median(buf_c))
    end

    # High-pass 2nd-order residual: r[i] - 0.5*(r[i-1] + r[i+1]), scaled by sqrt(2/3) for unbiased std
    row_hp = length(row_meds) >= 5 ? [abs(row_meds[i] - 0.5 * (row_meds[i - 1] + row_meds[i + 1])) for i in 2:(length(row_meds) - 1)] : Float64[]
    col_hp = length(col_meds) >= 5 ? [abs(col_meds[i] - 0.5 * (col_meds[i - 1] + col_meds[i + 1])) for i in 2:(length(col_meds) - 1)] : Float64[]
    # Robust MAD-based std: median(|hp|) / 0.6745 * sqrt(2/3)
    row_banding_dn = isempty(row_hp) ? 0.0 : (median(row_hp) / 0.67448975) * sqrt(2.0 / 3.0)
    col_banding_dn = isempty(col_hp) ? 0.0 : (median(col_hp) / 0.67448975) * sqrt(2.0 / 3.0)

    # 3. G1 vs G2 green-channel imbalance / crosstalk across sampled Bayer 2x2 blocks
    g1_bl = bl22[((g1_rp - 1) << 1) + (g1_cp - 1) + 1]
    g2_bl = bl22[((g2_rp - 1) << 1) + (g2_cp - 1) + 1]
    g_diffs = Float64[]
    g_means = Float64[]
    step_b = max(2, 2 * max(1, (h ÷ 2) ÷ 160))
    @inbounds for r0 in 1:step_b:(h - 1)
        for c0 in 1:step_b:(w - 1)
            v1 = Float64(raw_mat[r0 + g1_rp - 1, c0 + g1_cp - 1]) - g1_bl
            v2 = Float64(raw_mat[r0 + g2_rp - 1, c0 + g2_cp - 1]) - g2_bl
            if v1 > 20.0 && v2 > 20.0 && v1 < (wl - g1_bl - 20.0) && v2 < (wl - g2_bl - 20.0)
                push!(g_diffs, v1 - v2)
                push!(g_means, 0.5 * (v1 + v2))
            end
        end
    end
    g12_mean_diff = isempty(g_diffs) ? 0.0 : mean(g_diffs)
    g12_rms_diff = isempty(g_diffs) ? 0.0 : sqrt(mean(d -> d * d, g_diffs))
    g12_pct_diff = (isempty(g_means) || mean(g_means) <= 1.0) ? 0.0 : (100.0 * g12_mean_diff / mean(g_means))

    return (
        hot_pixel_count = total_hot,
        dead_pixel_count = total_dead,
        hot_threshold_dn = hot_thresh,
        top_hot_pixels = [
            Dict{String, Any}(
                "x" => x, "y" => y, "channel" => ch, "raw_dn" => dn, "excess_dn" => round(diff, digits=1)
            )
            for (diff, x, y, ch, dn) in all_top_hot
        ],
        row_banding_dn = row_banding_dn,
        col_banding_dn = col_banding_dn,
        g1_g2_mean_diff_dn = g12_mean_diff,
        g1_g2_rms_diff_dn = g12_rms_diff,
        g1_g2_diff_pct = g12_pct_diff,
    )
end

"""
    analyze_noise(raw::RawSensorData, calib::ColorCalibration; tile_sub::Int=16) -> Dict{String, Any}

Performs comprehensive scientific raw noise analysis directly on untouched Bayer sensor data:
- Per-channel (`R`, `G1`, `G2`, `B`) Photon Transfer Curve (PTC) & SNR-vs-EV curves
- Poisson-Gaussian noise model fit (Read Noise DN, System Gain DN/e-, Full-Well Capacity e-, Dynamic Range EV)
- Horizontal/vertical fixed-pattern banding estimates
- G1 vs G2 green-channel imbalance / crosstalk diagnostic
- Isolated hot/dead pixel candidate scan
- Auto-selected quietest Shadow, Midtone, and Highlight preset patches
"""
function analyze_noise(
    raw::RawSensorData,
    calib::ColorCalibration;
    tile_sub::Int=16,
)::Dict{String, Any}
    t0 = time_ns()
    if raw.is_monochrome || calib.is_monochrome
        return _analyze_noise_mono(raw, calib, tile_sub, t0)
    end
    raw_mat = raw.raw
    h, w = size(raw_mat)
    pat = raw.cfa_pattern
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    ch_names = ("R", "G1", "G2", "B")

    wl = _effective_white_level(raw, calib)
    bl22 = (
        _phase_black_level(calib.black_level, 1, 1),
        _phase_black_level(calib.black_level, 1, 2),
        _phase_black_level(calib.black_level, 2, 1),
        _phase_black_level(calib.black_level, 2, 2),
    )

    # Number of tile_sub x tile_sub sub-channel tiles across the sensor
    nt_r = max(1, (h ÷ 2) ÷ tile_sub)
    nt_c = max(1, (w ÷ 2) ÷ tile_sub)
    tile_sensor_px = tile_sub * 2

    # Per-channel analysis
    channel_results = Vector{Dict{String, Any}}(undef, 4)
    g1_tile_mu = Matrix{Float32}(undef, nt_r, nt_c)
    g1_tile_var = Matrix{Float32}(undef, nt_r, nt_c)
    g1_tile_valid = Matrix{Bool}(undef, nt_r, nt_c)

    for k in 1:4
        rp, cp = ch_to_phase[k]
        pidx = ((rp - 1) << 1) + (cp - 1) + 1
        bl = bl22[pidx]
        max_sig = max(wl - bl, 1.0)

        t_mu = Matrix{Float32}(undef, nt_r, nt_c)
        t_var = Matrix{Float32}(undef, nt_r, nt_c)
        t_ok = Matrix{Bool}(undef, nt_r, nt_c)
        _analyze_channel_tiles!(t_mu, t_var, t_ok, raw_mat, bl, wl, rp - 1, cp - 1, tile_sub)

        if k == 2 # G1
            g1_tile_mu = t_mu
            g1_tile_var = t_var
            g1_tile_valid = t_ok
        end

        # Group valid tiles into 24 logarithmic signal bins spanning [1, max_sig]
        nbins = 24
        log_min = 0.0 # log10(1)
        log_max = log10(max_sig)
        bins_mu = [Float64[] for _ in 1:nbins]
        bins_var = [Float64[] for _ in 1:nbins]
        total_valid_tiles = 0

        @inbounds for j in 1:nt_c, i in 1:nt_r
            t_ok[i, j] || continue
            mu = Float64(t_mu[i, j])
            vr = Float64(t_var[i, j])
            (mu >= 1.0 && vr >= 0.0 && isfinite(mu) && isfinite(vr)) || continue
            total_valid_tiles += 1
            b = clamp(floor(Int, ((log10(mu) - log_min) / max(log_max - log_min, 1e-6)) * nbins) + 1, 1, nbins)
            push!(bins_mu[b], mu)
            push!(bins_var[b], vr)
        end

        # Lower-envelope (20th percentile of variance in each signal bin) isolates flat patches from texture
        ptc_points = Vector{Dict{String, Any}}()
        fit_mu = Float64[]
        fit_var = Float64[]
        fit_w = Float64[]

        for b in 1:nbins
            cnt = length(bins_var[b])
            cnt >= 4 || continue
            perm = sortperm(bins_var[b])
            # Take quietest 25% of tiles in this brightness bin (at least 3 tiles)
            q_end = max(3, round(Int, 0.25 * cnt))
            q_idx = perm[1:min(q_end, cnt)]
            # Median of the quietest quartile gives stable unbiased noise variance
            q_mu = median([bins_mu[b][idx] for idx in q_idx])
            q_var = median([bins_var[b][idx] for idx in q_idx])
            q_std = sqrt(max(q_var, 0.0))
            snr_lin = q_std > 1e-6 ? q_mu / q_std : 0.0
            snr_db = snr_lin > 1e-6 ? 20.0 * log10(snr_lin) : -20.0
            ev_below_clip = log2(max(q_mu, 0.5) / max_sig)

            push!(ptc_points, Dict{String, Any}(
                "signal_dn" => round(q_mu, digits=2),
                "noise_std_dn" => round(q_std, digits=3),
                "noise_var" => round(q_var, digits=3),
                "snr_db" => round(snr_db, digits=2),
                "snr_linear" => round(snr_lin, digits=2),
                "ev_below_clip" => round(ev_below_clip, digits=2),
                "tile_count" => cnt,
            ))
            push!(fit_mu, q_mu)
            push!(fit_var, q_var)
            push!(fit_w, sqrt(Float64(cnt)) / max(q_mu, 10.0))
        end

        read_noise_dn, gain_dn_per_e, fit_r2 = _fit_poisson_gaussian(fit_mu, fit_var, fit_w)
        # Fallback if read_noise_dn == 0 (e.g. very bright scene with no dark shadows)
        lowest_bin_std = isempty(ptc_points) ? 0.0 : Float64(ptc_points[1]["noise_std_dn"])
        eff_read_noise = read_noise_dn > 0.05 ? read_noise_dn : lowest_bin_std
        dr_ev = eff_read_noise > 1e-4 ? log2(max_sig / eff_read_noise) : 0.0
        fwc_e = gain_dn_per_e > 1e-6 ? max_sig / gain_dn_per_e : 0.0
        e_per_dn = gain_dn_per_e > 1e-6 ? 1.0 / gain_dn_per_e : 0.0
        read_noise_e = gain_dn_per_e > 1e-6 ? eff_read_noise / gain_dn_per_e : 0.0

        # Shadow / Midtone / Highlight SNR readouts (nearest PTC bins)
        mid_sig = 0.18 * max_sig
        shad_sig = 0.02 * max_sig
        high_sig = 0.65 * max_sig
        snr_shadow = _eval_model_snr_db(shad_sig, eff_read_noise, gain_dn_per_e)
        snr_midtone = _eval_model_snr_db(mid_sig, eff_read_noise, gain_dn_per_e)
        snr_highlight = _eval_model_snr_db(high_sig, eff_read_noise, gain_dn_per_e)

        channel_results[k] = Dict{String, Any}(
            "name" => ch_names[k],
            "black_level" => bl,
            "white_level" => wl,
            "valid_tiles" => total_valid_tiles,
            "read_noise_dn" => round(eff_read_noise, digits=3),
            "read_noise_e" => round(read_noise_e, digits=2),
            "gain_dn_per_e" => round(gain_dn_per_e, digits=5),
            "e_per_dn" => round(e_per_dn, digits=3),
            "full_well_e" => round(fwc_e, digits=0),
            "dynamic_range_ev" => round(dr_ev, digits=2),
            "fit_r2" => round(fit_r2, digits=4),
            "snr_shadow_db" => round(snr_shadow, digits=2),
            "snr_midtone_db" => round(snr_midtone, digits=2),
            "snr_highlight_db" => round(snr_highlight, digits=2),
            "ptc_points" => ptc_points,
        )
    end

    # Auto-pick 3 quietest preset patches (Shadow, Midtone, Highlight) from G1 tile grid
    g1_rp, g1_cp = ch_to_phase[2]
    g1_bl = bl22[((g1_rp - 1) << 1) + (g1_cp - 1) + 1]
    g1_span = max(wl - g1_bl, 1.0)
    presets = _find_quiet_presets(g1_tile_mu, g1_tile_var, g1_tile_valid, g1_span, tile_sensor_px, w, h)

    diag = _detect_outliers_and_banding(raw_mat, calib, pat, bl22, wl)
    elapsed_ms = (time_ns() - t0) / 1.0e6

    return Dict{String, Any}(
        "width" => w,
        "height" => h,
        "is_monochrome" => false,
        "cfa_string" => raw.cfa_string,
        "bits_per_sample" => calib.bits_per_sample,
        "white_level" => wl,
        "tile_sensor_px" => tile_sensor_px,
        "grid_rows" => nt_r,
        "grid_cols" => nt_c,
        "analysis_ms" => round(elapsed_ms, digits=1),
        "channels" => channel_results,
        "banding" => Dict{String, Any}(
            "row_banding_dn" => round(diag.row_banding_dn, digits=3),
            "col_banding_dn" => round(diag.col_banding_dn, digits=3),
            "ratio_row_to_col" => diag.col_banding_dn > 1e-4 ? round(diag.row_banding_dn / diag.col_banding_dn, digits=2) : 1.0,
        ),
        "green_balance" => Dict{String, Any}(
            "g1_g2_mean_diff_dn" => round(diag.g1_g2_mean_diff_dn, digits=3),
            "g1_g2_rms_diff_dn" => round(diag.g1_g2_rms_diff_dn, digits=3),
            "g1_g2_diff_pct" => round(diag.g1_g2_diff_pct, digits=4),
        ),
        "outliers" => Dict{String, Any}(
            "hot_pixel_count" => diag.hot_pixel_count,
            "dead_pixel_count" => diag.dead_pixel_count,
            "hot_threshold_dn" => round(diag.hot_threshold_dn, digits=1),
            "top_hot_pixels" => diag.top_hot_pixels,
        ),
        "presets" => presets,
    )
end

@inline function _eval_model_snr_db(sig::Float64, read_dn::Float64, gain::Float64)::Float64
    sigma = sqrt(max(read_dn * read_dn + gain * max(sig, 0.0), 1e-8))
    return 20.0 * log10(max(sig, 1e-4) / sigma)
end

function _find_quiet_presets(
    tile_mu::Matrix{Float32},
    tile_var::Matrix{Float32},
    tile_valid::Matrix{Bool},
    span::Float64,
    tile_px::Int,
    sensor_w::Int,
    sensor_h::Int,
)
    nt_r, nt_c = size(tile_mu)
    zones = [
        ("shadow", "Quietest Shadow", 0.003 * span, 0.08 * span),
        ("midtone", "Quietest Midtone", 0.08 * span, 0.35 * span),
        ("highlight", "Quietest Highlight", 0.35 * span, 0.90 * span),
    ]
    out = Vector{Dict{String, Any}}()
    for (id, label, lo, hi) in zones
        best_score = Inf
        best_r = -1
        best_c = -1
        best_mu = 0.0
        best_std = 0.0
        # Avoid outer 2% border
        r_lo = max(1, round(Int, 0.03 * nt_r))
        r_hi = min(nt_r, round(Int, 0.97 * nt_r))
        c_lo = max(1, round(Int, 0.03 * nt_c))
        c_hi = min(nt_c, round(Int, 0.97 * nt_c))
        @inbounds for j in c_lo:c_hi, i in r_lo:r_hi
            tile_valid[i, j] || continue
            mu = Float64(tile_mu[i, j])
            vr = Float64(tile_var[i, j])
            (lo <= mu <= hi && vr > 0.0) || continue
            # Quietest = lowest noise variance in this brightness zone
            if vr < best_score
                best_score = vr
                best_r = i
                best_c = j
                best_mu = mu
                best_std = sqrt(vr)
            end
        end
        if best_r > 0
            cx = clamp((best_c - 1) * tile_px + tile_px ÷ 2, 32, max(32, sensor_w - 32))
            cy = clamp((best_r - 1) * tile_px + tile_px ÷ 2, 32, max(32, sensor_h - 32))
            push!(out, Dict{String, Any}(
                "id" => id,
                "label" => label,
                "x" => cx,
                "y" => cy,
                "signal_dn" => round(best_mu, digits=1),
                "noise_std_dn" => round(best_std, digits=2),
            ))
        end
    end
    return out
end

# Viridis/Inferno-inspired scientific colormap (returns UInt8 R, G, B for t in [0, 1])
@inline function _inferno_rgb(t::Float32)::NTuple{3, UInt8}
    x = clamp(t, 0.0f0, 1.0f0)
    # 5-stop piecewise linear inferno palette: dark indigo -> magenta -> crimson -> amber -> pale yellow
    if x < 0.25f0
        u = x * 4.0f0
        r = 12.0f0 + u * (87.0f0 - 12.0f0)
        g = 8.0f0  + u * (16.0f0 - 8.0f0)
        b = 34.0f0 + u * (110.0f0 - 34.0f0)
    elseif x < 0.5f0
        u = (x - 0.25f0) * 4.0f0
        r = 87.0f0  + u * (187.0f0 - 87.0f0)
        g = 16.0f0  + u * (55.0f0 - 16.0f0)
        b = 110.0f0 + u * (84.0f0 - 110.0f0)
    elseif x < 0.75f0
        u = (x - 0.5f0) * 4.0f0
        r = 187.0f0 + u * (249.0f0 - 187.0f0)
        g = 55.0f0  + u * (142.0f0 - 55.0f0)
        b = 84.0f0  + u * (9.0f0 - 84.0f0)
    else
        u = (x - 0.75f0) * 4.0f0
        r = 249.0f0 + u * (252.0f0 - 249.0f0)
        g = 142.0f0 + u * (255.0f0 - 142.0f0)
        b = 9.0f0   + u * (164.0f0 - 9.0f0)
    end
    return (round(UInt8, clamp(r, 0.0f0, 255.0f0)),
            round(UInt8, clamp(g, 0.0f0, 255.0f0)),
            round(UInt8, clamp(b, 0.0f0, 255.0f0)))
end

"""
    render_noise_map(raw::RawSensorData, calib::ColorCalibration; metric::Symbol=:sigma, tile_sub::Int=16, out_w::Int=640) -> Array{UInt8, 3}

Renders a spatial noise heatmap (`:sigma` = local log noise std, `:snr` = local SNR in dB,
or `:signal` = raw signal level) directly from the G1 sub-channel tiles across the sensor.
"""
function render_noise_map(
    raw::RawSensorData,
    calib::ColorCalibration;
    metric::Symbol=:sigma,
    tile_sub::Int=16,
    out_w::Int=640,
)::Array{UInt8, 3}
    metric in (:sigma, :snr, :signal) || throw(ArgumentError("Unsupported noise map metric: $(metric)"))
    raw_mat = raw.raw
    h, w = size(raw_mat)
    wl = _effective_white_level(raw, calib)

    if raw.is_monochrome || calib.is_monochrome
        bl = isempty(calib.black_level) ? 0.0 : (sum(calib.black_level) / length(calib.black_level))
        tile_px = max(8, tile_sub * 2)
        nt_r = max(1, h ÷ tile_px)
        nt_c = max(1, w ÷ tile_px)
        t_mu = Matrix{Float32}(undef, nt_r, nt_c)
        t_var = Matrix{Float32}(undef, nt_r, nt_c)
        t_ok = Matrix{Bool}(undef, nt_r, nt_c)
        _analyze_mono_tiles!(t_mu, t_var, t_ok, raw_mat, bl, wl, tile_px)
    else
        _, ch_to_phase, _ = _cfa_phase_maps(raw.cfa_pattern)
        g1_rp, g1_cp = ch_to_phase[2]
        bl = _phase_black_level(calib.black_level, g1_rp, g1_cp)

        nt_r = max(1, (h ÷ 2) ÷ tile_sub)
        nt_c = max(1, (w ÷ 2) ÷ tile_sub)
        t_mu = Matrix{Float32}(undef, nt_r, nt_c)
        t_var = Matrix{Float32}(undef, nt_r, nt_c)
        t_ok = Matrix{Bool}(undef, nt_r, nt_c)
        _analyze_channel_tiles!(t_mu, t_var, t_ok, raw_mat, bl, wl, g1_rp - 1, g1_cp - 1, tile_sub)
    end

    # Compute scalar metric per tile
    vals = Matrix{Float32}(undef, nt_r, nt_c)
    valid_vals = Float32[]
    sizehint!(valid_vals, nt_r * nt_c)
    @inbounds for j in 1:nt_c, i in 1:nt_r
        mu = max(t_mu[i, j], 0.5f0)
        sd = sqrt(max(t_var[i, j], 1.0f-4))
        v = if metric === :sigma
            log10(sd)
        elseif metric === :snr
            20.0f0 * log10(mu / sd)
        else
            log10(mu)
        end
        vals[i, j] = v
        if t_ok[i, j] && isfinite(v)
            push!(valid_vals, v)
        end
    end

    lo = 0.0f0; hi = 1.0f0
    if !isempty(valid_vals)
        sort!(valid_vals)
        nv = length(valid_vals)
        lo = valid_vals[max(1, round(Int, 0.02 * nv))]
        hi = valid_vals[min(nv, max(1, round(Int, 0.98 * nv)))]
        if hi - lo < 1.0f-3
            hi = lo + 1.0f0
        end
    end
    inv_span = 1.0f0 / (hi - lo)

    out_w_actual = clamp(out_w, 64, 1400)
    out_h = max(1, round(Int, out_w_actual * (h / w)))
    out = Array{UInt8, 3}(undef, out_h, out_w_actual, 3)

    Threads.@threads for ox in 1:out_w_actual
        tc = clamp(floor(Int, ((ox - 0.5) / out_w_actual) * nt_c) + 1, 1, nt_c)
        @inbounds for oy in 1:out_h
            tr = clamp(floor(Int, ((oy - 0.5) / out_h) * nt_r) + 1, 1, nt_r)
            norm_v = (vals[tr, tc] - lo) * inv_span
            r8, g8, b8 = _inferno_rgb(norm_v)
            out[oy, ox, 1] = r8
            out[oy, ox, 2] = g8
            out[oy, ox, 3] = b8
        end
    end
    return out
end

"""
    analyze_noise_patch(raw::RawSensorData, calib::ColorCalibration, cx::Int, cy::Int; size_px::Int=64) -> Dict{String, Any}

Inspects a `size_px x size_px` raw sensor patch centered at 0-based `(cx, cy)`, returning:
- Per-channel (`R`, `G1`, `G2`, `B`) mean above black, raw std, detrended Haar noise std, SNR (dB & linear), min/max
- An amplified high-pass raw noise residual PNG (Base64 data URL) visualizing the exact spatial noise grain
"""
function analyze_noise_patch(
    raw::RawSensorData,
    calib::ColorCalibration,
    cx::Int,
    cy::Int;
    size_px::Int=64,
)::Dict{String, Any}
    raw_mat = raw.raw
    h, w = size(raw_mat)
    sz = clamp((size_px & ~1), 16, 256)
    x0 = clamp((cx - sz ÷ 2) & ~1, 0, max(0, w - sz))
    y0 = clamp((cy - sz ÷ 2) & ~1, 0, max(0, h - sz))
    pw = min(sz, w - x0) & ~1
    ph = min(sz, h - y0) & ~1
    pw = max(4, pw)
    ph = max(4, ph)

    if raw.is_monochrome || calib.is_monochrome
        bl = isempty(calib.black_level) ? 0.0 : (sum(calib.black_level) / length(calib.black_level))
        sub = Matrix{Float64}(undef, ph, pw)
        mn = Inf; mx = -Inf
        sum_s = 0.0; sum_s2 = 0.0
        @inbounds for j in 1:pw
            sc = x0 + j
            for i in 1:ph
                sr = y0 + i
                dn = Float64(raw_mat[sr, sc])
                mn = min(mn, dn); mx = max(mx, dn)
                s = dn - bl
                sub[i, j] = s
                sum_s += s
                sum_s2 += s * s
            end
        end
        n = ph * pw
        mu = sum_s / n
        std_raw = sqrt(max(0.0, sum_s2 / n - mu * mu))

        sum_d2 = 0.0
        m = max(1, (ph - 1) * (pw - 1))
        @inbounds for j in 1:(pw - 1), i in 1:(ph - 1)
            d = 0.5 * (sub[i, j] - sub[i, j + 1] - sub[i + 1, j] + sub[i + 1, j + 1])
            sum_d2 += d * d
        end
        std_haar = sqrt(max(0.0, sum_d2 / m))
        snr_lin = std_haar > 1e-6 ? max(mu, 0.0) / std_haar : 0.0
        snr_db = snr_lin > 1e-6 ? 20.0 * log10(snr_lin) : -20.0

        res_vals = Matrix{Float32}(undef, ph, pw)
        abs_res_list = Vector{Float32}(undef, ph * pw)
        idx_res = 0
        @inbounds for j in 1:pw, i in 1:ph
            im1 = max(1, i - 1); ip1 = min(ph, i + 1)
            jm1 = max(1, j - 1); jp1 = min(pw, j + 1)
            nbr_mean = 0.25 * (sub[im1, j] + sub[ip1, j] + sub[i, jm1] + sub[i, jp1])
            diff = Float32(sub[i, j] - nbr_mean)
            res_vals[i, j] = diff
            idx_res += 1
            abs_res_list[idx_res] = abs(diff)
        end

        sort!(abs_res_list)
        p95 = isempty(abs_res_list) ? 1.0f0 : max(abs_res_list[max(1, round(Int, 0.95 * length(abs_res_list)))], 1.0f0)
        scale = 115.0f0 / p95

        res_rgb = Array{UInt8, 3}(undef, ph, pw, 3)
        @inbounds for c in 1:pw, r in 1:ph
            g = round(UInt8, clamp(128.0f0 + res_vals[r, c] * scale, 0.0f0, 255.0f0))
            res_rgb[r, c, 1] = g
            res_rgb[r, c, 2] = g
            res_rgb[r, c, 3] = g
        end

        mono_ch = Dict{String, Any}(
            "name" => "Mono",
            "mean_signal_dn" => round(mu, digits=2),
            "raw_std_dn" => round(std_raw, digits=3),
            "noise_std_dn" => round(std_haar, digits=3),
            "snr_db" => round(snr_db, digits=2),
            "snr_linear" => round(snr_lin, digits=2),
            "min_dn" => round(Int, mn),
            "max_dn" => round(Int, mx),
            "black_level" => bl,
        )
        res_data_url = "data:image/png;base64," * base64encode(encode_png_bytes(res_rgb))
        return Dict{String, Any}(
            "x" => x0,
            "y" => y0,
            "center_x" => x0 + pw ÷ 2,
            "center_y" => y0 + ph ÷ 2,
            "width" => pw,
            "height" => ph,
            "is_monochrome" => true,
            "residual_scale_dn" => round(Float64(p95), digits=2),
            "residual_data_url" => res_data_url,
            "channels" => [mono_ch],
        )
    end

    pat = raw.cfa_pattern
    _, ch_to_phase, _ = _cfa_phase_maps(pat)
    ch_names = ("R", "G1", "G2", "B")
    wl = _effective_white_level(raw, calib)

    channels = Vector{Dict{String, Any}}(undef, 4)
    # Build amplified high-pass noise residual visualization (neutral gray 128 + scaled local residual)
    # Using same-channel local 3x3 mean subtraction for each photosite
    res_vals = Matrix{Float32}(undef, ph, pw)
    abs_res_list = Float32[]
    sizehint!(abs_res_list, ph * pw)

    for k in 1:4
        rp, cp = ch_to_phase[k]
        bl = _phase_black_level(calib.black_level, rp, cp)
        sub_h = ph ÷ 2
        sub_w = pw ÷ 2
        sub = Matrix{Float64}(undef, sub_h, sub_w)
        mn = Inf; mx = -Inf
        sum_s = 0.0; sum_s2 = 0.0
        @inbounds for j in 1:sub_w
            sc = x0 + (j - 1) * 2 + cp
            for i in 1:sub_h
                sr = y0 + (i - 1) * 2 + rp
                dn = Float64(raw_mat[sr, sc])
                mn = min(mn, dn); mx = max(mx, dn)
                s = dn - bl
                sub[i, j] = s
                sum_s += s
                sum_s2 += s * s
            end
        end
        n = sub_h * sub_w
        mu = sum_s / n
        std_raw = sqrt(max(0.0, sum_s2 / n - mu * mu))

        # 2D Haar noise estimate on this patch
        sum_d2 = 0.0
        m = max(1, (sub_h - 1) * (sub_w - 1))
        @inbounds for j in 1:(sub_w - 1), i in 1:(sub_h - 1)
            d = 0.5 * (sub[i, j] - sub[i, j + 1] - sub[i + 1, j] + sub[i + 1, j + 1])
            sum_d2 += d * d
        end
        std_haar = sqrt(max(0.0, sum_d2 / m))
        snr_lin = std_haar > 1e-6 ? max(mu, 0.0) / std_haar : 0.0
        snr_db = snr_lin > 1e-6 ? 20.0 * log10(snr_lin) : -20.0

        # Populate residual image with same-channel 4-neighbor Laplacian residual
        @inbounds for j in 1:sub_w, i in 1:sub_h
            im1 = max(1, i - 1); ip1 = min(sub_h, i + 1)
            jm1 = max(1, j - 1); jp1 = min(sub_w, j + 1)
            nbr_mean = 0.25 * (sub[im1, j] + sub[ip1, j] + sub[i, jm1] + sub[i, jp1])
            diff = Float32(sub[i, j] - nbr_mean)
            res_vals[(i - 1) * 2 + rp, (j - 1) * 2 + cp] = diff
            push!(abs_res_list, abs(diff))
        end

        channels[k] = Dict{String, Any}(
            "name" => ch_names[k],
            "mean_signal_dn" => round(mu, digits=2),
            "raw_std_dn" => round(std_raw, digits=3),
            "noise_std_dn" => round(std_haar, digits=3),
            "snr_db" => round(snr_db, digits=2),
            "snr_linear" => round(snr_lin, digits=2),
            "min_dn" => round(Int, mn),
            "max_dn" => round(Int, mx),
            "black_level" => bl,
        )
    end

    # Auto-scale residual so +/- 3*sigma maps cleanly to [0, 255] centered at 128
    sort!(abs_res_list)
    p95 = isempty(abs_res_list) ? 1.0f0 : max(abs_res_list[max(1, round(Int, 0.95 * length(abs_res_list)))], 1.0f0)
    scale = 115.0f0 / p95

    res_rgb = Array{UInt8, 3}(undef, ph, pw, 3)
    @inbounds for c in 1:pw, r in 1:ph
        v = res_vals[r, c]
        g = round(UInt8, clamp(128.0f0 + v * scale, 0.0f0, 255.0f0))
        # Subtle CFA tint on positive/negative noise spikes so chroma vs luma noise is visible
        pidx = (((r - 1) & 1) << 1) + ((c - 1) & 1) + 1
        col = pat[pidx]
        if col == 0x00
            res_rgb[r, c, 1] = g
            res_rgb[r, c, 2] = round(UInt8, clamp(128.0f0 + v * scale * 0.65f0, 0.0f0, 255.0f0))
            res_rgb[r, c, 3] = round(UInt8, clamp(128.0f0 + v * scale * 0.65f0, 0.0f0, 255.0f0))
        elseif col == 0x02
            res_rgb[r, c, 1] = round(UInt8, clamp(128.0f0 + v * scale * 0.65f0, 0.0f0, 255.0f0))
            res_rgb[r, c, 2] = round(UInt8, clamp(128.0f0 + v * scale * 0.65f0, 0.0f0, 255.0f0))
            res_rgb[r, c, 3] = g
        else
            res_rgb[r, c, 1] = round(UInt8, clamp(128.0f0 + v * scale * 0.72f0, 0.0f0, 255.0f0))
            res_rgb[r, c, 2] = g
            res_rgb[r, c, 3] = round(UInt8, clamp(128.0f0 + v * scale * 0.72f0, 0.0f0, 255.0f0))
        end
    end

    res_data_url = "data:image/png;base64," * base64encode(encode_png_bytes(res_rgb))
    return Dict{String, Any}(
        "x" => x0,
        "y" => y0,
        "center_x" => x0 + pw ÷ 2,
        "center_y" => y0 + ph ÷ 2,
        "width" => pw,
        "height" => ph,
        "is_monochrome" => false,
        "residual_scale_dn" => round(Float64(p95), digits=2),
        "residual_data_url" => res_data_url,
        "channels" => channels,
    )
end
