# DNG Chapter 7 Geometric Warp Opcodes (WarpRectilinear & WarpFisheye)
# Supports full-frame RGB warping, exact ROI warping, LibRaw reference warping,
# and non-Bayer raw channel viewport warping.

struct _WarpPlaneCoeffs
    kr0::Float64
    kr1::Float64
    kr2::Float64
    kr3::Float64
    kt0::Float64
    kt1::Float64
end

struct _WarpOpcode
    kind::Symbol # :rectilinear or :fisheye
    cx_norm::Float64
    cy_norm::Float64
    planes::NTuple{3, _WarpPlaneCoeffs}
end

function _parse_warp_plane(pdict::AbstractDict, is_fisheye::Bool)::_WarpPlaneCoeffs
    kr_raw = get(pdict, "kr", nothing)
    kr0 = (kr_raw isa AbstractVector && length(kr_raw) >= 1) ? Float64(kr_raw[1]) : 1.0
    kr1 = (kr_raw isa AbstractVector && length(kr_raw) >= 2) ? Float64(kr_raw[2]) : 0.0
    kr2 = (kr_raw isa AbstractVector && length(kr_raw) >= 3) ? Float64(kr_raw[3]) : 0.0
    kr3 = (kr_raw isa AbstractVector && length(kr_raw) >= 4) ? Float64(kr_raw[4]) : 0.0
    if is_fisheye
        return _WarpPlaneCoeffs(kr0, kr1, kr2, kr3, 0.0, 0.0)
    end
    kt_raw = get(pdict, "kt", nothing)
    kt0 = (kt_raw isa AbstractVector && length(kt_raw) >= 1) ? Float64(kt_raw[1]) : 0.0
    kt1 = (kt_raw isa AbstractVector && length(kt_raw) >= 2) ? Float64(kt_raw[2]) : 0.0
    return _WarpPlaneCoeffs(kr0, kr1, kr2, kr3, kt0, kt1)
end

function _extract_warp_opcodes(opcodes::AbstractDict)::Vector{_WarpOpcode}
    warps = _WarpOpcode[]
    for list_key in ("OpcodeList1", "OpcodeList2", "OpcodeList3")
        ops = get(opcodes, list_key, nothing)
        ops isa AbstractVector || continue
        for op in ops
            op isa AbstractDict || continue
            id = try
                Int(get(op, "id", 0))
            catch
                0
            end
            (id == 1 || id == 2) || continue
            params = get(op, "params", nothing)
            params isa AbstractDict || continue
            planes_raw = get(params, "planes", nothing)
            center_raw = get(params, "center", nothing)
            (planes_raw isa AbstractVector && !isempty(planes_raw)) || continue
            (center_raw isa AbstractVector && length(center_raw) >= 2) || continue

            cx_norm = Float64(center_raw[1])
            cy_norm = Float64(center_raw[2])
            (isfinite(cx_norm) && isfinite(cy_norm)) || continue

            is_fisheye = (id == 2)
            p1 = _parse_warp_plane(planes_raw[1], is_fisheye)
            p2 = length(planes_raw) >= 2 ? _parse_warp_plane(planes_raw[2], is_fisheye) : p1
            p3 = length(planes_raw) >= 3 ? _parse_warp_plane(planes_raw[3], is_fisheye) : p1
            push!(warps, _WarpOpcode(is_fisheye ? :fisheye : :rectilinear, cx_norm, cy_norm, (p1, p2, p3)))
        end
    end
    return warps
end

"""
    has_warp_opcode(calib::ColorCalibration) -> Bool
    has_warp_opcode(doc::DngDocument) -> Bool

Return `true` when the DNG contains at least one supported geometric warp opcode
(`WarpRectilinear` or `WarpFisheye`) in its OpcodeLists.
"""
has_warp_opcode(calib::ColorCalibration)::Bool = !isempty(_extract_warp_opcodes(calib.opcodes))
has_warp_opcode(doc::DngDocument)::Bool = !isempty(_extract_warp_opcodes(doc.opcodes))

@inline function _eval_single_warp(
    op::_WarpOpcode,
    ch::Int,
    xd::Float64,
    yd::Float64,
    sensor_w::Float64,
    sensor_h::Float64,
)::Tuple{Float64, Float64}
    cx = op.cx_norm * sensor_w
    cy = op.cy_norm * sensor_h
    mx = max(cx, sensor_w - cx)
    my = max(cy, sensor_h - cy)
    m = hypot(mx, my)
    m <= 0.0 && return (xd, yd)

    dx = (xd - cx) / m
    dy = (yd - cy) / m
    c = op.planes[clamp(ch, 1, 3)]

    if op.kind === :rectilinear
        r2 = dx * dx + dy * dy
        f = c.kr0 + r2 * (c.kr1 + r2 * (c.kr2 + r2 * c.kr3))
        dx_r = f * dx
        dy_r = f * dy
        two_dx_dy = 2.0 * dx * dy
        dx_t = c.kt0 * two_dx_dy + c.kt1 * (r2 + 2.0 * dx * dx)
        dy_t = c.kt1 * two_dx_dy + c.kt0 * (r2 + 2.0 * dy * dy)
        return (cx + m * (dx_r + dx_t), cy + m * (dy_r + dy_t))
    else # :fisheye
        r = hypot(dx, dy)
        r <= 1.0e-12 && return (cx, cy)
        t = atan(r)
        t2 = t * t
        r_src = t * (c.kr0 + t2 * (c.kr1 + t2 * (c.kr2 + t2 * c.kr3)))
        s = r_src / r
        return (cx + m * s * dx, cy + m * s * dy)
    end
end

@inline function _eval_warp_chain(
    warps::Vector{_WarpOpcode},
    ch::Int,
    xd::Float64,
    yd::Float64,
    sensor_w::Float64,
    sensor_h::Float64,
)::Tuple{Float64, Float64}
    xs = xd
    ys = yd
    @inbounds for i in length(warps):-1:1
        xs, ys = _eval_single_warp(warps[i], ch, xs, ys, sensor_w, sensor_h)
    end
    return (xs, ys)
end

@inline function _fwd_orient_point_f64(x::Float64, y::Float64, w::Float64, h::Float64, orientation::Int)::Tuple{Float64, Float64}
    if orientation == 2
        return (w - x, y)
    elseif orientation == 3
        return (w - x, h - y)
    elseif orientation == 4
        return (x, h - y)
    elseif orientation == 5
        return (y, x)
    elseif orientation == 6
        return (h - y, x)
    elseif orientation == 7
        return (h - y, w - x)
    elseif orientation == 8
        return (y, w - x)
    end
    return (x, y)
end

@inline function _inv_orient_point_f64(ux::Float64, uy::Float64, w::Float64, h::Float64, orientation::Int)::Tuple{Float64, Float64}
    if orientation == 2
        return (w - ux, uy)
    elseif orientation == 3
        return (w - ux, h - uy)
    elseif orientation == 4
        return (ux, h - uy)
    elseif orientation == 5
        return (uy, ux)
    elseif orientation == 6
        return (uy, h - ux)
    elseif orientation == 7
        return (w - uy, h - ux)
    elseif orientation == 8
        return (w - uy, ux)
    end
    return (ux, uy)
end

function _warp_rgb_image(
    src::Array{Float32, 3},
    warps::Vector{_WarpOpcode},
    src_rx0::Float64,
    src_ry0::Float64,
    src_rw::Float64,
    src_rh::Float64,
    dst_rx0::Float64,
    dst_ry0::Float64,
    dst_rw::Float64,
    dst_rh::Float64,
    out_h::Int,
    out_w::Int,
    sensor_w::Int,
    sensor_h::Int,
)::Array{Float32, 3}
    sh, sw, _ = size(src)
    out = Array{Float32, 3}(undef, out_h, out_w, 3)
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    dst_step_x = dst_rw / Float64(out_w)
    dst_step_y = dst_rh / Float64(out_h)
    src_inv_step_x = Float64(sw) / src_rw
    src_inv_step_y = Float64(sh) / src_rh
    max_fx = Float64(sw)
    max_fy = Float64(sh)

    Threads.@threads for ox in 1:out_w
        xd = dst_rx0 + (Float64(ox) - 0.5) * dst_step_x
        @inbounds for oy in 1:out_h
            yd = dst_ry0 + (Float64(oy) - 0.5) * dst_step_y
            for ch in 1:3
                xs, ys = _eval_warp_chain(warps, ch, xd, yd, sw_f, sh_f)
                fx_s = (xs - src_rx0) * src_inv_step_x + 0.5
                fy_s = (ys - src_ry0) * src_inv_step_y + 0.5
                if fx_s < 0.5 || fx_s > max_fx + 0.5 || fy_s < 0.5 || fy_s > max_fy + 0.5
                    out[oy, ox, ch] = 0.0f0
                else
                    cx_s = clamp(fx_s, 1.0, max_fx)
                    cy_s = clamp(fy_s, 1.0, max_fy)
                    x0 = floor(Int, cx_s)
                    y0 = floor(Int, cy_s)
                    x1 = min(x0 + 1, sw)
                    y1 = min(y0 + 1, sh)
                    tx = Float32(cx_s - x0)
                    ty = Float32(cy_s - y0)
                    v00 = src[y0, x0, ch]
                    v10 = src[y0, x1, ch]
                    v01 = src[y1, x0, ch]
                    v11 = src[y1, x1, ch]
                    top = v00 + tx * (v10 - v00)
                    bot = v01 + tx * (v11 - v01)
                    out[oy, ox, ch] = top + ty * (bot - top)
                end
            end
        end
    end
    return out
end

function _warp_mono_image(
    src::Matrix{Float32},
    warps::Vector{_WarpOpcode},
    src_rx0::Float64,
    src_ry0::Float64,
    src_rw::Float64,
    src_rh::Float64,
    dst_rx0::Float64,
    dst_ry0::Float64,
    dst_rw::Float64,
    dst_rh::Float64,
    out_h::Int,
    out_w::Int,
    sensor_w::Int,
    sensor_h::Int,
)::Matrix{Float32}
    sh, sw = size(src)
    out = Matrix{Float32}(undef, out_h, out_w)
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    dst_step_x = dst_rw / Float64(out_w)
    dst_step_y = dst_rh / Float64(out_h)
    src_inv_step_x = Float64(sw) / src_rw
    src_inv_step_y = Float64(sh) / src_rh
    max_fx = Float64(sw)
    max_fy = Float64(sh)

    Threads.@threads for ox in 1:out_w
        xd = dst_rx0 + (Float64(ox) - 0.5) * dst_step_x
        @inbounds for oy in 1:out_h
            yd = dst_ry0 + (Float64(oy) - 0.5) * dst_step_y
            xs, ys = _eval_warp_chain(warps, 1, xd, yd, sw_f, sh_f)
            fx_s = (xs - src_rx0) * src_inv_step_x + 0.5
            fy_s = (ys - src_ry0) * src_inv_step_y + 0.5
            if fx_s < 0.5 || fx_s > max_fx + 0.5 || fy_s < 0.5 || fy_s > max_fy + 0.5
                out[oy, ox] = 0.0f0
            else
                cx_s = clamp(fx_s, 1.0, max_fx)
                cy_s = clamp(fy_s, 1.0, max_fy)
                x0 = floor(Int, cx_s)
                y0 = floor(Int, cy_s)
                x1 = min(x0 + 1, sw)
                y1 = min(y0 + 1, sh)
                tx = Float32(cx_s - x0)
                ty = Float32(cy_s - y0)
                v00 = src[y0, x0]
                v10 = src[y0, x1]
                v01 = src[y1, x0]
                v11 = src[y1, x1]
                top = v00 + tx * (v10 - v00)
                bot = v01 + tx * (v11 - v01)
                out[oy, ox] = top + ty * (bot - top)
            end
        end
    end
    return out
end

function _warp_source_bbox(
    warps::Vector{_WarpOpcode},
    sx0::Int,
    sy0::Int,
    sw::Int,
    sh::Int,
    sensor_w::Int,
    sensor_h::Int;
    pad::Int=8,
)::NTuple{4, Int}
    sw_f = Float64(sensor_w)
    sh_f = Float64(sensor_h)
    min_x = Inf
    min_y = Inf
    max_x = -Inf
    max_y = -Inf
    n_samples = 32

    for ch in 1:3
        for k in 0:n_samples
            t = Float64(k) / Float64(n_samples)
            # Top & bottom edges
            xd_h = Float64(sx0) + t * Float64(sw)
            for yd_h in (Float64(sy0), Float64(sy0 + sh))
                xs, ys = _eval_warp_chain(warps, ch, xd_h, yd_h, sw_f, sh_f)
                xs < min_x && (min_x = xs)
                xs > max_x && (max_x = xs)
                ys < min_y && (min_y = ys)
                ys > max_y && (max_y = ys)
            end
            # Left & right edges
            yd_v = Float64(sy0) + t * Float64(sh)
            for xd_v in (Float64(sx0), Float64(sx0 + sw))
                xs, ys = _eval_warp_chain(warps, ch, xd_v, yd_v, sw_f, sh_f)
                xs < min_x && (min_x = xs)
                xs > max_x && (max_x = xs)
                ys < min_y && (min_y = ys)
                ys > max_y && (max_y = ys)
            end
        end
    end

    px0 = clamp((floor(Int, min_x) - pad) & ~1, 0, max(0, sensor_w - 2))
    py0 = clamp((floor(Int, min_y) - pad) & ~1, 0, max(0, sensor_h - 2))
    px1 = clamp((ceil(Int, max_x) + pad + 1) & ~1, px0 + 2, sensor_w)
    py1 = clamp((ceil(Int, max_y) + pad + 1) & ~1, py0 + 2, sensor_h)
    pw = max(2, (px1 - px0) & ~1)
    ph = max(2, (py1 - py0) & ~1)
    return (px0, py0, pw, ph)
end
