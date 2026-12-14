# DNG Specification Chapter 6 Photometric & Colorimetric Calibration Engine.
# Extracts BlackLevel/WhiteLevel/Linearization/ActiveArea/Crop/ColorMatrices/ForwardMatrices/
# Illuminants/AsShotNeutral/ToneCurve/Opcodes, solves CCT & Duv tint via Robertson's method,
# interpolates matrices by inverse temperature (1/T), and computes Bradford-adapted
# CameraRGB -> XYZ_D50, Linear sRGB, and Linear Display P3 3x3 matrices.

# ---------------------------------------------------------------------------
# Standard CIE / Bradford / sRGB / Display P3 Colorimetry Constants
# ---------------------------------------------------------------------------
const _XYZ_D50 = [0.96422, 1.0, 0.82521]
const _XYZ_D65 = [0.95047, 1.0, 1.08883]

const _BRADFORD_M = [
     0.8951  0.2664 -0.1614;
    -0.7502  1.7135  0.0367;
     0.0389 -0.0685  1.0296
]
const _BRADFORD_M_INV = inv(_BRADFORD_M)

const _XYZ_D65_TO_SRGB = [
     3.2404542 -1.5371385 -0.4985314;
    -0.9692660  1.8760108  0.0415560;
     0.0556434 -0.2040259  1.0572252
]

const _XYZ_D65_TO_P3 = [
     2.4934969 -0.9313836 -0.4027108;
    -0.8294890  1.7626641  0.0236247;
     0.0358458 -0.0761724  0.9568845
]

# Robertson (1968) CIE 1960 UCS isotemperature table (same 31-point table as Adobe DNG SDK):
# Each tuple is (mireds r = 1e6/T, u, v, slope t)
const _ROBERTSON_TABLE = (
    (  0.0, 0.18006, 0.26352, -0.24341),
    ( 10.0, 0.18066, 0.26589, -0.25479),
    ( 20.0, 0.18133, 0.26846, -0.26876),
    ( 30.0, 0.18208, 0.27119, -0.28539),
    ( 40.0, 0.18293, 0.27407, -0.30470),
    ( 50.0, 0.18388, 0.27709, -0.32675),
    ( 60.0, 0.18494, 0.28021, -0.35156),
    ( 70.0, 0.18611, 0.28342, -0.37915),
    ( 80.0, 0.18740, 0.28668, -0.40955),
    ( 90.0, 0.18880, 0.28997, -0.44278),
    (100.0, 0.19032, 0.29326, -0.47888),
    (125.0, 0.19462, 0.30141, -0.58204),
    (150.0, 0.19962, 0.30921, -0.70471),
    (175.0, 0.20525, 0.31647, -0.84901),
    (200.0, 0.21142, 0.32312, -1.01820),
    (225.0, 0.21807, 0.32909, -1.21680),
    (250.0, 0.22511, 0.33439, -1.45120),
    (275.0, 0.23247, 0.33904, -1.72980),
    (300.0, 0.24010, 0.34308, -2.06370),
    (325.0, 0.24792, 0.34655, -2.46810),
    (350.0, 0.25591, 0.34951, -2.96410),
    (375.0, 0.26400, 0.35200, -3.58140),
    (400.0, 0.27218, 0.35407, -4.36330),
    (425.0, 0.28039, 0.35577, -5.37620),
    (450.0, 0.28863, 0.35714, -6.72620),
    (475.0, 0.29685, 0.35823, -8.59550),
    (500.0, 0.30505, 0.35907, -11.3240),
    (525.0, 0.31320, 0.35968, -15.6280),
    (550.0, 0.32129, 0.36011, -23.3250),
    (575.0, 0.32931, 0.36038, -40.7700),
    (600.0, 0.33724, 0.36051, -116.450),
)

function _bradford_adapt(src_xyz::AbstractVector{Float64}, dst_xyz::AbstractVector{Float64})::Matrix{Float64}
    src_cone = _BRADFORD_M * src_xyz
    dst_cone = _BRADFORD_M * dst_xyz
    # Guard against near-zero cone responses
    scale = [abs(src_cone[i]) > 1e-12 ? (dst_cone[i] / src_cone[i]) : 1.0 for i in 1:3]
    return _BRADFORD_M_INV * Diagonal(scale) * _BRADFORD_M
end

function _safe_inv(M::Matrix{Float64})::Matrix{Float64}
    d = det(M)
    if isfinite(d) && abs(d) > 1e-12
        return inv(M)
    else
        return pinv(M)
    end
end

function _xy_to_cct_duv(x::Float64, y::Float64)::Tuple{Float64, Float64}
    if !isfinite(x) || !isfinite(y) || y <= 1e-9
        return (5500.0, 0.0)
    end
    denom = -2.0 * x + 12.0 * y + 3.0
    abs(denom) < 1e-9 && return (5500.0, 0.0)
    u = 4.0 * x / denom
    v = 6.0 * y / denom

    last_dt = 0.0
    last_dv = 0.0
    last_du = 0.0
    n = length(_ROBERTSON_TABLE)

    for i in 1:n
        r_i, u_i, v_i, t_i = _ROBERTSON_TABLE[i]
        # Signed distance to isotemperature line in CIE 1960 UCS
        norm_t = sqrt(1.0 + t_i * t_i)
        dt = ((v - v_i) - t_i * (u - u_i)) / norm_t

        if i > 1 && ((dt <= 0.0 && last_dt >= 0.0) || (dt >= 0.0 && last_dt <= 0.0))
            r_prev, u_prev, v_prev, _ = _ROBERTSON_TABLE[i - 1]
            denom_dt = last_dt - dt
            f = abs(denom_dt) > 1e-12 ? (last_dt / denom_dt) : 0.5
            f = clamp(f, 0.0, 1.0)
            mired = r_prev + f * (r_i - r_prev)
            cct = mired > 1.0 ? clamp(1.0e6 / mired, 1500.0, 50000.0) : 50000.0

            # Interpolate Planckian point (u_p, v_p) for Duv tint calculation
            u_p = u_prev + f * (u_i - u_prev)
            v_p = v_prev + f * (v_i - v_prev)
            du = u - u_p
            dv = v - v_p
            dist = sqrt(du * du + dv * dv)
            # Sign of Duv: positive above Planckian locus (greenish), negative below (magenta)
            duv = (dv >= 0.0) ? dist : -dist
            return (cct, clamp(duv, -0.1, 0.1))
        end

        last_dt = dt
        last_du = u - u_i
        last_dv = v - v_i
    end

    # Clamp to table boundaries if outside [1667 K, infinity]
    if last_dt < 0.0
        # Cooler than 1667 K
        r_end, u_end, v_end, _ = _ROBERTSON_TABLE[end]
        duv = sign(v - v_end) * sqrt((u - u_end)^2 + (v - v_end)^2)
        return (1.0e6 / r_end, clamp(duv, -0.1, 0.1))
    else
        r_beg, u_beg, v_beg, _ = _ROBERTSON_TABLE[1]
        duv = sign(v - v_beg) * sqrt((u - u_beg)^2 + (v - v_beg)^2)
        return (50000.0, clamp(duv, -0.1, 0.1))
    end
end

function _interp_weight_from_cct(cct::Float64, t1::Float64, t2::Float64)::Float64
    if !isfinite(cct) || cct <= 0.0 || !isfinite(t1) || !isfinite(t2) || abs(t1 - t2) < 1e-6
        return 0.0
    end
    inv_t = 1.0 / cct
    inv_t1 = 1.0 / t1
    inv_t2 = 1.0 / t2
    # Weight w in [0, 1] such that M = (1 - w) * M1 + w * M2
    w = (inv_t - inv_t1) / (inv_t2 - inv_t1)
    return clamp(w, 0.0, 1.0)
end

function _row_normalize(M::Matrix{Float64})::Matrix{Float64}
    out = copy(M)
    for r in 1:3
        s = out[r, 1] + out[r, 2] + out[r, 3]
        if isfinite(s) && abs(s) > 1e-9
            out[r, 1] /= s
            out[r, 2] /= s
            out[r, 3] /= s
        end
    end
    return out
end

# ---------------------------------------------------------------------------
# Tag Extraction Helpers (checks raw IFD first, then IFD0)
# ---------------------------------------------------------------------------
function _find_tag_any(nodes::Vector{IfdNode}, id::UInt16)::Union{TagEntry, Nothing}
    for n in nodes
        t = get_tag(n, id)
        t !== nothing && return t
    end
    return nothing
end

function _as_float_vec(t::Union{TagEntry, Nothing})::Union{Vector{Float64}, Nothing}
    t === nothing && return nothing
    v = t.raw_value
    if v isa Real
        return [Float64(v)]
    elseif v isa AbstractVector{<:Real}
        return Float64.(v)
    end
    return nothing
end

function _as_matrix_3x3(t::Union{TagEntry, Nothing})::Union{Matrix{Float64}, Nothing}
    vals = _as_float_vec(t)
    (vals === nothing || length(vals) < 9) && return nothing
    # TIFF/DNG stores 3x3 matrices in row-major order: [r1c1, r1c2, r1c3, r2c1, ...]
    return [
        vals[1] vals[2] vals[3];
        vals[4] vals[5] vals[6];
        vals[7] vals[8] vals[9]
    ]
end

function _as_string_tag(t::Union{TagEntry, Nothing}, default::Union{String, Nothing}=nothing)
    t === nothing && return default
    if t.raw_value isa AbstractString
        s = strip(replace(String(t.raw_value), '\0' => ""))
        return isempty(s) ? default : String(s)
    end
    return default
end

# ---------------------------------------------------------------------------
# Public Helper: Color Matrix Interpolation at Arbitrary CCT
# ---------------------------------------------------------------------------
"""
    interpolate_color_matrix(calib::ColorCalibration; cct::Union{Real, Nothing}=nothing) -> Matrix{Float64}

Interpolate `ColorMatrix1` and `ColorMatrix2` by inverse temperature (`1/T`) at `cct`
(defaults to `calib.estimated_cct`). If only `ColorMatrix1` is present, returns it directly.
"""
function interpolate_color_matrix(
    calib::ColorCalibration;
    cct::Union{Real, Nothing}=nothing,
)::Matrix{Float64}
    cm1 = calib.color_matrix1
    cm2 = calib.color_matrix2
    if cm1 === nothing && cm2 === nothing
        return Matrix{Float64}(I, 3, 3)
    elseif cm1 !== nothing && cm2 === nothing
        return copy(cm1)
    elseif cm1 === nothing && cm2 !== nothing
        return copy(cm2)
    end
    T = cct === nothing ? calib.estimated_cct : Float64(cct)
    w = _interp_weight_from_cct(T, calib.illuminant1_cct, calib.illuminant2_cct)
    return (1.0 - w) .* cm1 .+ w .* cm2
end

# ---------------------------------------------------------------------------
# Public API: extract_calibration(doc::DngDocument) -> ColorCalibration
# ---------------------------------------------------------------------------
"""
    extract_calibration(doc::DngDocument) -> ColorCalibration

Extract and compute all photometric and colorimetric calibration parameters from `doc`
following DNG Specification Chapter 6:
- 2×2 CFA-aligned `BlackLevel`, `WhiteLevel`, `LinearizationTable`
- `ActiveArea`, `DefaultCropOrigin`, `DefaultCropSize`, `Orientation`
- `ColorMatrix1/2`, `CameraCalibration1/2`, `ForwardMatrix1/2`, `CalibrationIlluminant1/2`
- `AsShotNeutral`, `AnalogBalance`, `wb_gains`, `BaselineExposure`, `ProfileName`, `ProfileToneCurve`
- Iterative white-point `(x, y)` / CCT / Duv tint solver and inverse-temperature matrix interpolation
- Bradford-adapted `camera_to_xyz_d50`, row-normalized `camera_to_srgb`, and `camera_to_p3`
"""
function extract_calibration(doc::DngDocument)::ColorCalibration
    ifd0 = isempty(doc.ifds) ? nothing : doc.ifds[1]
    raw_ifd = doc.raw_ifd_path !== nothing ? find_ifd(doc, doc.raw_ifd_path) : ifd0

    # Prefer raw IFD for sensor-level tags, IFD0 for camera/profile-level tags
    sensor_nodes = IfdNode[]
    raw_ifd !== nothing && push!(sensor_nodes, raw_ifd)
    (ifd0 !== nothing && ifd0 !== raw_ifd) && push!(sensor_nodes, ifd0)

    root_nodes = IfdNode[]
    ifd0 !== nothing && push!(root_nodes, ifd0)
    (raw_ifd !== nothing && raw_ifd !== ifd0) && push!(root_nodes, raw_ifd)

    # Camera & Profile identity
    camera_model = _as_string_tag(_find_tag_any(root_nodes, 0xc614), nothing)
    if camera_model === nothing
        camera_model = _as_string_tag(_find_tag_any(root_nodes, 0x0110), "Unknown Camera")
    end
    profile_name = _as_string_tag(_find_tag_any(root_nodes, 0xc6f8), nothing)
    if profile_name === nothing
        profile_name = _as_string_tag(_find_tag_any(root_nodes, 0xc6f6), nothing)
    end

    dng_ver_tag = _find_tag_any(root_nodes, 0xc612)
    dng_version = if dng_ver_tag !== nothing && dng_ver_tag.raw_value isa AbstractVector{<:Integer} && length(dng_ver_tag.raw_value) == 4
        join(Int.(dng_ver_tag.raw_value), ".")
    else
        "1.0.0.0"
    end

    # PhotometricInterpretation (32803 = CFA, 34892 = LinearRaw, 1 = BlackIsZero) & SamplesPerPixel
    photo_tag = _find_tag_any(sensor_nodes, 0x0106)
    photometric = (photo_tag !== nothing && photo_tag.raw_value isa Integer) ? Int(photo_tag.raw_value) : 32803
    spp_tag = _find_tag_any(sensor_nodes, 0x0115)
    samples_per_pixel = (spp_tag !== nothing && spp_tag.raw_value isa Integer) ? Int(spp_tag.raw_value) : 1

    # CFA pattern (TL, TR, BL, BR) & Monochrome detection
    cfa_tag = _find_tag_any(sensor_nodes, 0x828e)
    has_cfa_tag = (cfa_tag !== nothing && cfa_tag.raw_value isa AbstractVector{<:Integer} && length(cfa_tag.raw_value) >= 4)
    is_monochrome = (photometric == 34892 || photometric == 1) && samples_per_pixel == 1 && !has_cfa_tag

    cfa_pattern = if is_monochrome
        (0x00, 0x00, 0x00, 0x00)
    elseif has_cfa_tag
        (
            UInt8(cfa_tag.raw_value[1]),
            UInt8(cfa_tag.raw_value[2]),
            UInt8(cfa_tag.raw_value[3]),
            UInt8(cfa_tag.raw_value[4]),
        )
    else
        (0x00, 0x01, 0x01, 0x02) # default RGGB
    end
    cfa_string = is_monochrome ? "Mono" : cfa_pattern_string(cfa_pattern)

    # Bits per sample
    bps_tag = _find_tag_any(sensor_nodes, 0x0102)
    bits_per_sample = if bps_tag !== nothing && bps_tag.raw_value isa Integer
        Int(bps_tag.raw_value)
    elseif bps_tag !== nothing && bps_tag.raw_value isa AbstractVector{<:Integer} && !isempty(bps_tag.raw_value)
        Int(bps_tag.raw_value[1])
    else
        16
    end

    # BlackLevel normalized to 2x2 Matrix{Float64} indexed [row_phase, col_phase]
    bl_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc61a))
    bl_dim_tag = _find_tag_any(sensor_nodes, 0xc619)
    bl_rows, bl_cols = if bl_dim_tag !== nothing && bl_dim_tag.raw_value isa AbstractVector{<:Integer} && length(bl_dim_tag.raw_value) >= 2
        (max(1, Int(bl_dim_tag.raw_value[1])), max(1, Int(bl_dim_tag.raw_value[2])))
    else
        (1, 1)
    end

    black_level = zeros(Float64, 2, 2)
    if bl_vals !== nothing && !isempty(bl_vals)
        if length(bl_vals) == 1
            fill!(black_level, bl_vals[1])
        elseif length(bl_vals) == 4 && (bl_rows == 2 && bl_cols == 2 || bl_rows * bl_cols == 1)
            black_level[1, 1] = bl_vals[1]
            black_level[1, 2] = bl_vals[2]
            black_level[2, 1] = bl_vals[3]
            black_level[2, 2] = bl_vals[4]
        elseif length(bl_vals) >= bl_rows * bl_cols
            for r in 1:2, c in 1:2
                rr = mod1(r, bl_rows)
                cc = mod1(c, bl_cols)
                black_level[r, c] = bl_vals[(rr - 1) * bl_cols + cc]
            end
        else
            fill!(black_level, bl_vals[1])
        end
    end

    # WhiteLevel
    wl_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc61d))
    white_level = if wl_vals !== nothing && !isempty(wl_vals)
        wl_vals[1]
    else
        Float64((1 << clamp(bits_per_sample, 8, 16)) - 1)
    end

    # LinearizationTable
    lin_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc618))
    linearization_table = (lin_vals !== nothing && !isempty(lin_vals)) ? lin_vals : nothing

    # ActiveArea [top, left, bottom, right]
    aa_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc68d))
    active_area = if aa_vals !== nothing && length(aa_vals) >= 4
        (round(Int, aa_vals[1]), round(Int, aa_vals[2]), round(Int, aa_vals[3]), round(Int, aa_vals[4]))
    else
        nothing
    end

    # DefaultCropOrigin (x, y) & DefaultCropSize (w, h)
    dco_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc61f))
    default_crop_origin = if dco_vals !== nothing && length(dco_vals) >= 2
        (dco_vals[1], dco_vals[2])
    else
        (0.0, 0.0)
    end

    dcs_vals = _as_float_vec(_find_tag_any(sensor_nodes, 0xc620))
    default_crop_size = if dcs_vals !== nothing && length(dcs_vals) >= 2
        (dcs_vals[1], dcs_vals[2])
    else
        nothing
    end

    # Orientation
    ori_tag = _find_tag_any(root_nodes, 0x0112)
    orientation = (ori_tag !== nothing && ori_tag.raw_value isa Integer) ? Int(ori_tag.raw_value) : 1

    # Illuminants
    ill1_tag = _find_tag_any(root_nodes, 0xc65a)
    illuminant1 = (ill1_tag !== nothing && ill1_tag.raw_value isa Integer) ? Int(ill1_tag.raw_value) : 21
    illuminant1_name = illuminant_name(illuminant1)
    illuminant1_cct = illuminant_cct(illuminant1)

    ill2_tag = _find_tag_any(root_nodes, 0xc65b)
    illuminant2 = (ill2_tag !== nothing && ill2_tag.raw_value isa Integer) ? Int(ill2_tag.raw_value) : 0
    illuminant2_name = illuminant2 == 0 ? "None" : illuminant_name(illuminant2)
    illuminant2_cct = illuminant2 == 0 ? illuminant1_cct : illuminant_cct(illuminant2)

    # Color / CameraCalibration / Forward Matrices
    color_matrix1 = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc621))
    color_matrix2 = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc622))
    cc1_raw = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc623))
    cc2_raw = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc624))
    camera_calibration1 = cc1_raw === nothing ? Matrix{Float64}(I, 3, 3) : cc1_raw
    camera_calibration2 = cc2_raw === nothing ? copy(camera_calibration1) : cc2_raw
    forward_matrix1 = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc714))
    forward_matrix2 = _as_matrix_3x3(_find_tag_any(root_nodes, 0xc715))

    # AnalogBalance
    ab_vals = _as_float_vec(_find_tag_any(root_nodes, 0xc627))
    analog_balance = if ab_vals !== nothing && length(ab_vals) >= 3
        (max(ab_vals[1], 1e-6), max(ab_vals[2], 1e-6), max(ab_vals[3], 1e-6))
    else
        (1.0, 1.0, 1.0)
    end
    AB = Diagonal([analog_balance[1], analog_balance[2], analog_balance[3]])

    # BaselineExposure
    be_vals = _as_float_vec(_find_tag_any(root_nodes, 0xc62a))
    baseline_exposure = (be_vals !== nothing && !isempty(be_vals)) ? be_vals[1] : 0.0

    # ProfileToneCurve
    ptc_vals = _as_float_vec(_find_tag_any(root_nodes, 0xc6fc))
    profile_tone_curve = NTuple{2, Float64}[]
    if ptc_vals !== nothing && length(ptc_vals) >= 4
        npairs = length(ptc_vals) ÷ 2
        sizehint!(profile_tone_curve, npairs)
        for i in 1:npairs
            push!(profile_tone_curve, (ptc_vals[2 * i - 1], ptc_vals[2 * i]))
        end
    end

    # AsShotNeutral (or fallback to AsShotWhiteXY)
    asn_vals = _as_float_vec(_find_tag_any(root_nodes, 0xc628))
    as_shot_xy_vals = _as_float_vec(_find_tag_any(root_nodes, 0xc629))

    has_dual_cm = (color_matrix1 !== nothing && color_matrix2 !== nothing && illuminant2 != 0 && abs(illuminant1_cct - illuminant2_cct) > 1.0)

    # Solve AsShotNeutral, estimated_cct, estimated_tint, interp_weight
    estimated_cct = is_monochrome ? 0.0 : 5500.0
    estimated_tint = 0.0
    interp_weight = 0.0
    as_shot_neutral = (1.0, 1.0, 1.0)
    scene_white_xyz = copy(_XYZ_D50)

    if !is_monochrome && asn_vals !== nothing && length(asn_vals) >= 3
        as_shot_neutral = (max(asn_vals[1], 1e-6), max(asn_vals[2], 1e-6), max(asn_vals[3], 1e-6))
        asn_vec = [as_shot_neutral[1], as_shot_neutral[2], as_shot_neutral[3]]

        if color_matrix1 !== nothing
            if has_dual_cm
                # DNG Spec Ch. 6 fixed-point iteration from D50 -> (CCT, tint)
                cur_cct = 5003.0
                for _ in 1:30
                    w = _interp_weight_from_cct(cur_cct, illuminant1_cct, illuminant2_cct)
                    cm = (1.0 - w) .* color_matrix1 .+ w .* color_matrix2
                    cc = (1.0 - w) .* camera_calibration1 .+ w .* camera_calibration2
                    xyz_to_cam = AB * cc * cm
                    xyz = _safe_inv(xyz_to_cam) * asn_vec
                    s = xyz[1] + xyz[2] + xyz[3]
                    if isfinite(s) && abs(s) > 1e-12
                        x = xyz[1] / s
                        y = xyz[2] / s
                        new_cct, new_tint = _xy_to_cct_duv(x, y)
                        interp_weight = w
                        estimated_tint = new_tint
                        if abs(xyz[2]) > 1e-12
                            scene_white_xyz = xyz ./ xyz[2]
                        end
                        if abs(new_cct - cur_cct) < 0.05
                            cur_cct = new_cct
                            break
                        end
                        cur_cct = new_cct
                    else
                        break
                    end
                end
                estimated_cct = cur_cct
                interp_weight = _interp_weight_from_cct(estimated_cct, illuminant1_cct, illuminant2_cct)
            else
                # Single illuminant ColorMatrix1
                interp_weight = 0.0
                xyz_to_cam = AB * camera_calibration1 * color_matrix1
                xyz = _safe_inv(xyz_to_cam) * asn_vec
                s = xyz[1] + xyz[2] + xyz[3]
                if isfinite(s) && abs(s) > 1e-12
                    x = xyz[1] / s
                    y = xyz[2] / s
                    estimated_cct, estimated_tint = _xy_to_cct_duv(x, y)
                    if abs(xyz[2]) > 1e-12
                        scene_white_xyz = xyz ./ xyz[2]
                    end
                end
            end
        end
    elseif !is_monochrome && as_shot_xy_vals !== nothing && length(as_shot_xy_vals) >= 2
        x, y = as_shot_xy_vals[1], as_shot_xy_vals[2]
        estimated_cct, estimated_tint = _xy_to_cct_duv(x, y)
        interp_weight = has_dual_cm ? _interp_weight_from_cct(estimated_cct, illuminant1_cct, illuminant2_cct) : 0.0
        if y > 1e-9
            scene_white_xyz = [x / y, 1.0, (1.0 - x - y) / y]
        end
        if color_matrix1 !== nothing
            cm = has_dual_cm ? ((1.0 - interp_weight) .* color_matrix1 .+ interp_weight .* color_matrix2) : color_matrix1
            cc = has_dual_cm ? ((1.0 - interp_weight) .* camera_calibration1 .+ interp_weight .* camera_calibration2) : camera_calibration1
            cam_n = AB * cc * cm * scene_white_xyz
            if all(isfinite, cam_n) && cam_n[2] > 1e-9
                cam_n = cam_n ./ cam_n[2]
                as_shot_neutral = (max(cam_n[1], 1e-6), max(cam_n[2], 1e-6), max(cam_n[3], 1e-6))
            end
        end
    end

    # White balance gains normalized to green = 1.0
    wb_gains = (
        as_shot_neutral[2] / as_shot_neutral[1],
        1.0,
        as_shot_neutral[2] / as_shot_neutral[3],
    )

    # Interpolate matrices at final interp_weight
    w = interp_weight
    cc_interp = (1.0 - w) .* camera_calibration1 .+ w .* camera_calibration2
    asn_vec = [as_shot_neutral[1], as_shot_neutral[2], as_shot_neutral[3]]

    # Compute white-balanced CameraRGB -> XYZ_D50 per DNG Spec Ch. 6
    # White-balanced camera RGB satisfies rgb_raw = Diagonal(as_shot_neutral) * rgb_wb (up to scalar),
    # so neutral white in rgb_wb is [1, 1, 1] and maps to _XYZ_D50.
    camera_to_xyz_d50 = if is_monochrome
        _bradford_adapt(_XYZ_D65, _XYZ_D50) * _safe_inv(_XYZ_D65_TO_SRGB)
    elseif forward_matrix1 !== nothing
        fm = (forward_matrix2 !== nothing && illuminant2 != 0) ?
             ((1.0 - w) .* forward_matrix1 .+ w .* forward_matrix2) :
             forward_matrix1
        # DNG Spec Ch. 6:
        # ReferenceNeutral = inv(AB * CC) * CameraNeutral
        # D = Diagonal(1 ./ ReferenceNeutral)
        # RawCamToXYZ_D50 = FM * D * inv(AB * CC)
        # For white-balanced camera RGB (where rgb_raw = Diagonal(CameraNeutral) * rgb_wb):
        # WB_CamToXYZ_D50 = FM * D * inv(AB * CC) * Diagonal(CameraNeutral)
        inv_ab_cc = _safe_inv(Matrix{Float64}(AB * cc_interp))
        ref_neutral = inv_ab_cc * asn_vec
        D_ref = Diagonal([abs(ref_neutral[i]) > 1e-9 ? (1.0 / ref_neutral[i]) : 1.0 for i in 1:3])
        M = fm * D_ref * inv_ab_cc * Diagonal(asn_vec)
        # Ensure white-balanced [1, 1, 1] maps to Y = 1.0
        wp_out = M * [1.0, 1.0, 1.0]
        (isfinite(wp_out[2]) && abs(wp_out[2]) > 1e-9) ? (M ./ wp_out[2]) : M
    elseif color_matrix1 !== nothing
        cm = has_dual_cm ? ((1.0 - w) .* color_matrix1 .+ w .* color_matrix2) : color_matrix1
        xyz_to_cam = Matrix{Float64}(AB * cc_interp * cm)
        cam_to_xyz_scene = _safe_inv(xyz_to_cam)
        # For white-balanced camera RGB: rgb_raw = Diagonal(asn_vec) * rgb_wb
        M_scene = cam_to_xyz_scene * Diagonal(asn_vec)
        wp_scene = M_scene * [1.0, 1.0, 1.0]
        if all(isfinite, wp_scene) && abs(wp_scene[2]) > 1e-9
            wp_scene_norm = wp_scene ./ wp_scene[2]
            M_adapt = _bradford_adapt(wp_scene_norm, _XYZ_D50)
            M = M_adapt * (M_scene ./ wp_scene[2])
            M
        else
            M_scene
        end
    else
        # Fallback: standard sRGB -> XYZ_D50
        _bradford_adapt(_XYZ_D65, _XYZ_D50) * _safe_inv(_XYZ_D65_TO_SRGB)
    end

    # Bradford D50 -> D65 -> Linear sRGB & Linear Display P3 (row-normalized for exact neutral white)
    M_d50_to_d65 = _bradford_adapt(_XYZ_D50, _XYZ_D65)
    cam_to_xyz_d65 = M_d50_to_d65 * camera_to_xyz_d50

    camera_to_srgb = is_monochrome ? Matrix{Float64}(I, 3, 3) : _row_normalize(_XYZ_D65_TO_SRGB * cam_to_xyz_d65)
    camera_to_p3 = is_monochrome ? Matrix{Float64}(I, 3, 3) : _row_normalize(_XYZ_D65_TO_P3 * cam_to_xyz_d65)

    return ColorCalibration(
        camera_model,
        profile_name,
        dng_version,
        is_monochrome,
        photometric,
        samples_per_pixel,
        cfa_pattern,
        cfa_string,
        bits_per_sample,
        black_level,
        white_level,
        linearization_table,
        active_area,
        default_crop_origin,
        default_crop_size,
        orientation,
        illuminant1,
        illuminant1_name,
        illuminant1_cct,
        illuminant2,
        illuminant2_name,
        illuminant2_cct,
        color_matrix1,
        color_matrix2,
        camera_calibration1,
        camera_calibration2,
        forward_matrix1,
        forward_matrix2,
        as_shot_neutral,
        analog_balance,
        wb_gains,
        estimated_cct,
        estimated_tint,
        baseline_exposure,
        interp_weight,
        camera_to_xyz_d50,
        camera_to_srgb,
        camera_to_p3,
        profile_tone_curve,
        deepcopy(doc.opcodes),
    )
end
