module DngExplorer

using Base64
using ColorTypes
using Dates
using FixedPointNumbers
using HTTP
using ImageCore
using JSON
using JpegTurbo
using LibRaw_jll
using LinearAlgebra
using Mmap
using PNGFiles
using Printf
using Statistics
using TiffImages

# Shared core types
include("types.jl")

# Parser, tag dictionary, embedded previews, and DNG color calibration
include("tags.jl")
include("parser.jl")
include("previews.jl")
include("calibration.jl")

# LibRaw_jll raw decoder, sensor analysis, and pure-Julia conversion pipeline
include("raw_decoder.jl")
include("analysis.jl")
include("pipeline.jl")

# Local HTTP JSON + Binary API & Web UI server
include("server.jl")

# Public types
export ByteSpan, TagEntry, IfdNode, DngDocument,
       EmbeddedPreview, ColorCalibration,
       RawSensorData, ChannelStats, RawAnalysis, PixelProbe,
       PipelineParams, PipelineResult

# Public functions
export parse_dng, read_hex_slice, find_ifd, get_tag,
       extract_previews, extract_calibration,
       decode_raw, clear_raw_cache!, render_libraw_reference,
       analyze_raw, probe_pixel, render_raw_view,
       run_pipeline, convert_dng, export_image, encode_png_bytes,
       serve

end # module DngExplorer
