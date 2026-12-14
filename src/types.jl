# Shared core data types for DngExplorer.jl
# Locked by coordinator so parser, calibration, raw decoder, analysis, pipeline, and server
# all share a single consistent contract.

"""
    ByteSpan

Represents a contiguous 0-based byte range inside a DNG file.
`category` is one of:
`:header`, `:ifd`, `:tag_data`, `:xmp`, `:makernote`, `:preview_data`, `:raw_data`, `:opcode`, `:c2pa`, `:padding`.
"""
struct ByteSpan
    offset::Int64
    length::Int64
    category::Symbol
    label::String
    ifd_path::String
end

"""
    TagEntry

A single parsed TIFF/EXIF/DNG/MakerNote IFD tag entry.
"""
struct TagEntry
    id::UInt16
    name::String
    type_id::UInt16
    type_name::String
    count::UInt32
    entry_offset::Int64
    value_offset::Int64
    byte_length::Int64
    raw_value::Any
    display_value::String
end

"""
    IfdNode

A node in the recursive TIFF/DNG IFD hierarchy.
`role` is one of: `:raw_cfa`, `:raw_mono`, `:preview_jpeg`, `:thumbnail_jpeg`, `:exif`, `:gps`, `:makernote`, `:other`.
"""
struct IfdNode
    path::String
    role::Symbol
    offset::Int64
    byte_length::Int64
    tags::Vector{TagEntry}
    children::Vector{IfdNode}
    next_ifd_offset::Int64
end

"""
    DngDocument

Full byte-level structural parse of a DNG file.
`spans` is sorted, non-overlapping, and covers `[0, file_size)` completely.
"""
struct DngDocument
    path::String
    file_size::Int64
    endian::Symbol
    magic::UInt16
    ifds::Vector{IfdNode}
    raw_ifd_path::Union{String, Nothing}
    spans::Vector{ByteSpan}
    xmp_xml::Union{String, Nothing}
    opcodes::Dict{String, Vector{Dict{String, Any}}}
end

"""
    EmbeddedPreview

An embedded preview or thumbnail extracted directly from a DNG IFD without re-encoding.
"""
struct EmbeddedPreview
    ifd_path::String
    role::Symbol
    width::Int
    height::Int
    offset::Int64
    byte_length::Int64
    compression::UInt16
    photometric::UInt16
    is_full_size::Bool
    is_jpeg::Bool
    bytes::Vector{UInt8}
end

"""
    ColorCalibration

Photometric and colorimetric calibration data extracted and computed per DNG Specification Ch. 6.
`black_level` is a 2x2 Matrix{Float64} indexed `[row_phase, col_phase]` (1-based) matching `cfa_pattern`.
`cfa_pattern` is `(TL, TR, BL, BR)` with `0=R, 1=G, 2=B`.
"""
struct ColorCalibration
    camera_model::String
    profile_name::Union{String, Nothing}
    dng_version::String
    is_monochrome::Bool
    photometric::Int
    samples_per_pixel::Int
    cfa_pattern::NTuple{4, UInt8}
    cfa_string::String
    bits_per_sample::Int
    black_level::Matrix{Float64}
    white_level::Float64
    linearization_table::Union{Vector{Float64}, Nothing}
    active_area::Union{NTuple{4, Int}, Nothing}
    default_crop_origin::NTuple{2, Float64}
    default_crop_size::Union{NTuple{2, Float64}, Nothing}
    orientation::Int
    illuminant1::Int
    illuminant1_name::String
    illuminant1_cct::Float64
    illuminant2::Int
    illuminant2_name::String
    illuminant2_cct::Float64
    color_matrix1::Union{Matrix{Float64}, Nothing}
    color_matrix2::Union{Matrix{Float64}, Nothing}
    camera_calibration1::Matrix{Float64}
    camera_calibration2::Matrix{Float64}
    forward_matrix1::Union{Matrix{Float64}, Nothing}
    forward_matrix2::Union{Matrix{Float64}, Nothing}
    as_shot_neutral::NTuple{3, Float64}
    analog_balance::NTuple{3, Float64}
    wb_gains::NTuple{3, Float64}
    estimated_cct::Float64
    estimated_tint::Float64
    baseline_exposure::Float64
    interp_weight::Float64
    camera_to_xyz_d50::Matrix{Float64}
    camera_to_srgb::Matrix{Float64}
    camera_to_p3::Matrix{Float64}
    profile_tone_curve::Vector{NTuple{2, Float64}}
    opcodes::Dict{String, Vector{Dict{String, Any}}}
end

"""
    RawSensorData

Untouched raw sensor values decoded via LibRaw_jll (Bayer CFA or monochrome LinearRaw).
`raw` has dimensions `(height, width)` with 1-based indexing `raw[y, x]`.
`cfa_pattern` is `(TL, TR, BL, BR)` with `0=R, 1=G, 2=B` (unused when `is_monochrome == true`,
where `cfa_string == "Mono"`).
"""
struct RawSensorData
    path::String
    raw::Matrix{UInt16}
    width::Int
    height::Int
    raw_width::Int
    raw_height::Int
    is_monochrome::Bool
    cfa_pattern::NTuple{4, UInt8}
    cfa_string::String
    color_maximum::Int
    cam_mul::NTuple{4, Float64}
    pre_mul::NTuple{4, Float64}
    decode_ms::Float64
end

"""
    ChannelStats

Descriptive statistics for one Bayer sub-channel (`R`, `G1`, `G2`, or `B`).
"""
struct ChannelStats
    name::String
    count::Int
    min_val::Int
    max_val::Int
    mean_val::Float64
    median_val::Float64
    std_val::Float64
    p1::Float64
    p50::Float64
    p99::Float64
    black_level::Float64
    white_level::Float64
    below_black_count::Int
    below_black_pct::Float64
    clipped_count::Int
    clipped_pct::Float64
end

"""
    RawAnalysis

Per-channel raw statistics and linear/log histograms for a decoded Bayer sensor array.
"""
struct RawAnalysis
    width::Int
    height::Int
    total_pixels::Int
    is_monochrome::Bool
    cfa_string::String
    black_level::Matrix{Float64}
    white_level::Float64
    channels::Vector{ChannelStats}
    hist_bins::Int
    hist_edges::Vector{Float64}
    hist_linear::Dict{String, Vector{Int}}
    hist_log::Dict{String, Vector{Float64}}
end

"""
    PixelProbe

Exact raw sensor readout at 0-based pixel `(x, y)` plus its 5x5 neighborhood.
"""
struct PixelProbe
    x::Int
    y::Int
    cfa_label::String
    raw_dn::Int
    black_level::Float64
    black_subtracted::Float64
    normalized::Float64
    neighborhood_5x5::Matrix{Int}
    neighborhood_cfa::Matrix{String}
end

"""
    PipelineParams

Parameters controlling the step-by-step pure-Julia raw conversion pipeline.
"""
Base.@kwdef struct PipelineParams
    stage::Symbol = :final
    demosaic::Symbol = :malvar
    wb_mode::Symbol = :as_shot
    wb_gains::NTuple{3, Float32} = (1.0f0, 1.0f0, 1.0f0)
    exposure_ev::Float32 = 0.0f0
    apply_baseline_exposure::Bool = true
    color_space::Symbol = :srgb
    tone_curve::Symbol = :srgb
    apply_crop::Bool = true
    apply_warp::Bool = false
    preview_max_dim::Int = 0
    crop_rect::Union{NTuple{4, Int}, Nothing} = nothing
end

"""
    PipelineResult

Output of `run_pipeline`.
`image` is an `Array{Float32, 3}` of size `(height, width, 3)` in `[0, 1]` (1=R, 2=G, 3=B).
"""
struct PipelineResult
    image::Array{Float32, 3}
    width::Int
    height::Int
    stage::Symbol
    demosaic::Symbol
    timings_ms::Vector{Pair{String, Float64}}
    total_ms::Float64
    hist_r::Vector{Int}
    hist_g::Vector{Int}
    hist_b::Vector{Int}
end
