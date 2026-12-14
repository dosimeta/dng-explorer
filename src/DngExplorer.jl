module DngExplorer

using Base64
using ColorTypes
using FixedPointNumbers
using HTTP
using ImageCore
using JSON
using JpegTurbo
using LibRaw_jll
using LinearAlgebra
using Mmap
using OpenSSL_jll
using PNGFiles
using Printf
using SHA
using Sockets
using Statistics
using TiffImages

# Shared core types
include("types.jl")

# Parser, tag dictionary, embedded previews, and DNG color calibration
include("tags.jl")
include("parser.jl")
include("previews.jl")
include("calibration.jl")
include("warp.jl")
include("c2pa.jl")

# LibRaw_jll raw decoder, sensor analysis, noise analysis, and pure-Julia conversion pipeline
include("raw_decoder.jl")
include("analysis.jl")
include("pipeline.jl")
include("noise.jl")

# Local HTTP JSON + Binary API & Web UI server
include("server.jl")

# Public types
export ByteSpan, TagEntry, IfdNode, DngDocument,
       EmbeddedPreview, ColorCalibration,
       RawSensorData, ChannelStats, RawAnalysis, PixelProbe,
       PipelineParams, PipelineResult

# Public functions
export parse_dng, read_hex_slice, find_ifd, get_tag,
       extract_previews, extract_calibration, has_warp_opcode,
       has_c2pa, extract_c2pa, extract_c2pa_thumbnail,
       decode_raw, clear_raw_cache!, render_libraw_reference,
       analyze_raw, probe_pixel, render_raw_view,
       analyze_noise, analyze_noise_patch, render_noise_map,
       run_pipeline, convert_dng, export_image, encode_png_bytes,
       serve

end # module DngExplorer
