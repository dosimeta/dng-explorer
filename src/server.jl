# Local HTTP JSON + Binary API & Static Web UI Server for DngExplorer.jl

struct ServerError <: Exception
    status::Int
    message::String
end

mutable struct ServerState
    root_dir::String
    web_dir::String
    allow_remote::Bool
    lock::ReentrantLock
    opened_files::Vector{String}
    doc_cache::Dict{Tuple{String, Float64}, DngDocument}
    calib_cache::Dict{Tuple{String, Float64}, ColorCalibration}
    preview_cache::Dict{Tuple{String, Float64}, Vector{EmbeddedPreview}}
    analysis_cache::Dict{Tuple{String, Float64}, RawAnalysis}
end

const _MAX_META_CACHE = 16

function ServerState(root_dir::AbstractString; allow_remote::Bool=false)
    abs_root = _strip_trailing_sep(abspath(String(root_dir)))
    pkg_root = pkgdir(DngExplorer)
    raw_web_dir = if pkg_root !== nothing && isdir(joinpath(pkg_root, "web"))
        abspath(joinpath(pkg_root, "web"))
    else
        abspath(normpath(joinpath(@__DIR__, "..", "web")))
    end
    web_dir = _strip_trailing_sep(raw_web_dir)
    return ServerState(
        abs_root,
        web_dir,
        allow_remote,
        ReentrantLock(),
        String[],
        Dict{Tuple{String, Float64}, DngDocument}(),
        Dict{Tuple{String, Float64}, ColorCalibration}(),
        Dict{Tuple{String, Float64}, Vector{EmbeddedPreview}}(),
        Dict{Tuple{String, Float64}, RawAnalysis}(),
    )
end

# ---------------------------------------------------------------------------
# Security Helpers (loopback binding/Host gate & path containment)
# ---------------------------------------------------------------------------

"""
    _is_loopback_host(host::AbstractString) -> Bool

Return `true` only for hosts that are unambiguously loopback: the literal
`localhost`, any IPv4 address in `127.0.0.0/8`, or IPv6 `::1`. Unparseable
hostnames and every other address (including `0.0.0.0` and private/LAN ranges)
are treated as non-loopback, so binding to them requires an explicit opt-in.
"""
function _is_loopback_host(host::AbstractString)::Bool
    h = lowercase(strip(String(host)))
    h == "localhost" && return true
    ip = try
        parse(IPAddr, h)
    catch
        nothing
    end
    ip === nothing && return false
    return ip isa IPv4 ? (ip.host >> 24) == 0x7F : ip == ip"::1"
end

"""
    _is_loopback_host_header(host_header::AbstractString) -> Bool

Validate an HTTP `Host` header value (`host` or `host:port`, including
bracketed IPv6 `[::1]` / `[::1]:port`) against `_is_loopback_host`. Used on
loopback-bound servers to block DNS-rebinding attacks from untrusted origins.
"""
function _is_loopback_host_header(host_header::AbstractString)::Bool
    h = strip(String(host_header))
    isempty(h) && return false
    host_part = if startswith(h, '[')
        close_idx = findfirst(']', h)
        close_idx === nothing && return false
        rest = h[nextind(h, close_idx):end]
        if !isempty(rest)
            startswith(rest, ':') || return false
            port_str = rest[2:end]
            (!isempty(port_str) && all(c -> '0' <= c <= '9', port_str)) || return false
        end
        inner = h[2:prevind(h, close_idx)]
        occursin(':', inner) || return false
        inner
    else
        colon_idx = findlast(':', h)
        if colon_idx !== nothing && findfirst(':', h) == colon_idx
            port_str = h[nextind(h, colon_idx):end]
            (!isempty(port_str) && all(c -> '0' <= c <= '9', port_str)) || return false
            h[1:prevind(h, colon_idx)]
        else
            h
        end
    end
    return _is_loopback_host(host_part)
end

function _strip_trailing_sep(p::String)::String
    sep = Base.Filesystem.pathsep()
    while length(p) > length(sep) && endswith(p, sep)
        np = chop(p; tail=length(sep))
        isempty(np) && break
        if Sys.iswindows() && length(np) == 2 && np[2] == ':'
            break
        end
        p = np
    end
    return p
end

function _canonicalize_path(path::AbstractString; _depth::Int=0)::String
    _depth >= 32 && throw(ArgumentError("Too many levels of symbolic links while resolving path: $path"))
    abs_p = _strip_trailing_sep(abspath(String(path)))
    cur = abs_p
    tail = String[]
    while !ispath(cur)
        if islink(cur)
            link_target = readlink(cur)
            parent_dir = dirname(cur)
            resolved_target = isabspath(link_target) ? link_target : joinpath(parent_dir, link_target)
            rejoined = isempty(tail) ? resolved_target : joinpath(resolved_target, reverse(tail)...)
            return _canonicalize_path(rejoined; _depth=_depth + 1)
        end
        parent = _strip_trailing_sep(dirname(cur))
        parent == cur && break
        push!(tail, basename(cur))
        cur = parent
    end
    base = ispath(cur) ? _strip_trailing_sep(realpath(cur)) : cur
    return isempty(tail) ? base : _strip_trailing_sep(joinpath(base, reverse(tail)...))
end

"""
    _path_within(child::AbstractString, parent::AbstractString; strict::Bool=false) -> Bool

Return `true` when `child`, after `abspath` normalization and symlink resolution
of existing path ancestors (including dangling symlinks), lies inside `parent`
(or equals `parent` when `strict=false`). Handles trailing path separators and
filesystem roots cleanly, and prevents sibling-directory prefix spoofing (e.g.
`/root_dir_evil` is **not** considered inside `/root_dir`).
"""
function _path_within(child::AbstractString, parent::AbstractString; strict::Bool=false)::Bool
    c = _canonicalize_path(child)
    p = _canonicalize_path(parent)
    if c == p
        return !strict
    end
    sep = Base.Filesystem.pathsep()
    prefix = endswith(p, sep) ? p : (p * sep)
    return startswith(c, prefix)
end

# ---------------------------------------------------------------------------
# JSON Sanitization & Response Helpers
# ---------------------------------------------------------------------------

_safe_num(x::AbstractFloat) = isfinite(x) ? Float64(x) : nothing
_safe_num(x::Integer) = Int64(x)
_safe_num(x) = x

function _sanitize_json(x)
    if x === nothing || x isa Bool || x isa String
        return x
    elseif x isa Symbol
        return String(x)
    elseif x isa AbstractFloat
        return isfinite(x) ? Float64(x) : nothing
    elseif x isa Integer
        return x
    elseif x isa AbstractDict
        out = Dict{String, Any}()
        for (k, v) in x
            out[string(k)] = _sanitize_json(v)
        end
        return out
    elseif x isa AbstractMatrix
        rows, cols = size(x)
        return [[_sanitize_json(x[r, c]) for c in 1:cols] for r in 1:rows]
    elseif x isa AbstractVector || x isa Tuple
        return Any[_sanitize_json(v) for v in x]
    else
        return string(x)
    end
end

function _mat_to_rows(m::Nothing)
    return nothing
end

function _mat_to_rows(m::AbstractMatrix)
    rows, cols = size(m)
    return [[_sanitize_json(m[r, c]) for c in 1:cols] for r in 1:rows]
end

function _json_response(data; status::Int=200)
    body = JSON.json(_sanitize_json(data))
    return HTTP.Response(
        status,
        [
            "Content-Type" => "application/json; charset=utf-8",
            "Cache-Control" => "no-store",
        ],
        body,
    )
end

function _error_response(status::Int, msg::AbstractString)
    return _json_response(Dict("error" => String(msg)); status=status)
end

function _parse_json_body(req::HTTP.Request)
    # CSRF mitigation: require an explicit application/json media type. Browsers
    # cannot send that from a plain <form> or a string-body fetch() without a CORS
    # preflight, which this server never answers with Access-Control-Allow-* headers,
    # so cross-site requests from any website the user visits get rejected here.
    ct = lowercase(strip(String(HTTP.header(req, "Content-Type"))))
    media_type = strip(first(split(ct, ';'; limit=2)))
    media_type == "application/json" || throw(ServerError(
        415,
        "POST endpoints require Content-Type: application/json (got $(isempty(ct) ? "missing" : "'$(ct)'"))",
    ))
    raw = String(copy(req.body))
    isempty(strip(raw)) && return Dict{String, Any}()
    try
        parsed = JSON.parse(raw)
        if parsed isa AbstractDict
            return Dict{String, Any}(string(k) => v for (k, v) in parsed)
        else
            throw(ServerError(400, "JSON request body must be an object"))
        end
    catch e
        e isa ServerError && rethrow(e)
        throw(ServerError(400, "Invalid JSON request body: $(sprint(showerror, e))"))
    end
end

function _parse_int_param(params::AbstractDict, key::String, default::Int)
    val = get(params, key, nothing)
    (val === nothing || isempty(strip(string(val)))) && return default
    parsed = tryparse(Int, strip(string(val)))
    parsed === nothing && throw(ServerError(400, "Invalid integer parameter '$key': $val"))
    return parsed
end

function _parse_int64_param(params::AbstractDict, key::String, default::Int64)
    val = get(params, key, nothing)
    (val === nothing || isempty(strip(string(val)))) && return default
    parsed = tryparse(Int64, strip(string(val)))
    parsed === nothing && throw(ServerError(400, "Invalid integer parameter '$key': $val"))
    return parsed
end

# ---------------------------------------------------------------------------
# Caching Helpers (keyed by (abspath, mtime))
# ---------------------------------------------------------------------------

function _evict_if_full!(d::Dict)
    if length(d) >= _MAX_META_CACHE
        empty!(d)
    end
end

function _cache_key(path::String)
    return (path, Float64(mtime(path)))
end

function _get_doc(state::ServerState, path::String)::DngDocument
    key = _cache_key(path)
    lock(state.lock) do
        if haskey(state.doc_cache, key)
            return state.doc_cache[key]
        end
    end
    doc = parse_dng(path)
    lock(state.lock) do
        _evict_if_full!(state.doc_cache)
        state.doc_cache[key] = doc
    end
    return doc
end

function _get_calib(state::ServerState, path::String, doc::DngDocument)::ColorCalibration
    key = _cache_key(path)
    lock(state.lock) do
        if haskey(state.calib_cache, key)
            return state.calib_cache[key]
        end
    end
    calib = extract_calibration(doc)
    lock(state.lock) do
        _evict_if_full!(state.calib_cache)
        state.calib_cache[key] = calib
    end
    return calib
end

function _get_previews(state::ServerState, path::String, doc::DngDocument)::Vector{EmbeddedPreview}
    key = _cache_key(path)
    lock(state.lock) do
        if haskey(state.preview_cache, key)
            return state.preview_cache[key]
        end
    end
    previews = extract_previews(doc)
    lock(state.lock) do
        _evict_if_full!(state.preview_cache)
        state.preview_cache[key] = previews
    end
    return previews
end

function _get_analysis(state::ServerState, path::String, raw::RawSensorData, calib::ColorCalibration)::RawAnalysis
    key = _cache_key(path)
    lock(state.lock) do
        if haskey(state.analysis_cache, key)
            return state.analysis_cache[key]
        end
    end
    analysis = analyze_raw(raw, calib)
    lock(state.lock) do
        _evict_if_full!(state.analysis_cache)
        state.analysis_cache[key] = analysis
    end
    return analysis
end

# ---------------------------------------------------------------------------
# File Discovery & Resolution
# ---------------------------------------------------------------------------

_is_dng_path(p::AbstractString) = lowercase(splitext(p)[2]) == ".dng"

function _discover_dng_files(state::ServerState)
    entries = Vector{Dict{String, Any}}()
    seen = Set{String}()

    if isdir(state.root_dir)
        try
            for (root, dirs, files) in walkdir(state.root_dir; follow_symlinks=false, onerror=(e -> nothing))
                filter!(d -> !startswith(d, ".") && d != "node_modules", dirs)
                sort!(dirs)
                for f in files
                    _is_dng_path(f) || continue
                    full = abspath(joinpath(root, f))
                    isfile(full) || continue
                    full in seen && continue
                    push!(seen, full)
                    rel = replace(relpath(full, state.root_dir), '\\' => '/')
                    push!(entries, Dict{String, Any}(
                        "id" => rel,
                        "name" => basename(full),
                        "rel_path" => rel,
                        "path" => full,
                        "size" => Int64(filesize(full)),
                    ))
                end
            end
        catch
            # Keep whatever was discovered
        end
    end

    sort!(entries; by = e -> lowercase(e["rel_path"]))

    opened_copy = lock(state.lock) do
        copy(state.opened_files)
    end
    for full in opened_copy
        (full in seen || !isfile(full)) && continue
        push!(seen, full)
        push!(entries, Dict{String, Any}(
            "id" => full,
            "name" => basename(full),
            "rel_path" => basename(full),
            "path" => full,
            "size" => Int64(filesize(full)),
        ))
    end

    return entries
end

function _resolve_dng_path(state::ServerState, file_param::AbstractString)::String
    cleaned = strip(String(file_param))
    isempty(cleaned) && throw(ServerError(400, "Missing required 'file' parameter"))
    expanded = expanduser(cleaned)

    cand = if isabspath(expanded)
        normpath(abspath(expanded))
    else
        rel_cand = normpath(abspath(joinpath(state.root_dir, expanded)))
        isfile(rel_cand) ? rel_cand : normpath(abspath(expanded))
    end

    if !isfile(cand)
        throw(ServerError(404, "DNG file not found: $cleaned"))
    end
    if !_is_dng_path(cand)
        throw(ServerError(400, "File is not a .DNG/.dng file: $cleaned"))
    end
    return cand
end

# ---------------------------------------------------------------------------
# Serialization Helpers
# ---------------------------------------------------------------------------

function _serialize_tag(t::TagEntry)
    return Dict{String, Any}(
        "id" => Int(t.id),
        "id_hex" => @sprintf("0x%04X", t.id),
        "name" => t.name,
        "type_id" => Int(t.type_id),
        "type_name" => t.type_name,
        "count" => Int(t.count),
        "entry_offset" => t.entry_offset,
        "value_offset" => t.value_offset,
        "byte_length" => t.byte_length,
        "display_value" => t.display_value,
    )
end

function _serialize_ifd(node::IfdNode)
    return Dict{String, Any}(
        "path" => node.path,
        "role" => String(node.role),
        "offset" => node.offset,
        "byte_length" => node.byte_length,
        "next_ifd_offset" => node.next_ifd_offset,
        "tags" => [_serialize_tag(t) for t in node.tags],
        "children" => [_serialize_ifd(c) for c in node.children],
    )
end

function _has_makernote_node(nodes::Vector{IfdNode})::Bool
    for n in nodes
        n.role == :makernote && return true
        for t in n.tags
            t.id == 0x927c && return true
        end
        _has_makernote_node(n.children) && return true
    end
    return false
end

function _normalize_opcodes(opcodes::Dict{String, Vector{Dict{String, Any}}})
    out = Dict{String, Any}(
        "OpcodeList1" => Any[],
        "OpcodeList2" => Any[],
        "OpcodeList3" => Any[],
    )
    for (k, v) in opcodes
        out[k] = _sanitize_json(v)
    end
    return out
end

function _tag_int_val(node::Union{IfdNode, Nothing}, id::UInt16, default::Int=0)::Int
    node === nothing && return default
    t = get_tag(node, id)
    t === nothing && return default
    rv = t.raw_value
    if rv isa Integer
        return Int(rv)
    elseif rv isa AbstractVector && !isempty(rv) && first(rv) isa Integer
        return Int(first(rv))
    elseif rv isa Real && isfinite(rv)
        return round(Int, rv)
    end
    return default
end

# ---------------------------------------------------------------------------
# Static File Serving
# ---------------------------------------------------------------------------

const _MIME_TYPES = Dict{String, String}(
    ".html" => "text/html; charset=utf-8",
    ".htm"  => "text/html; charset=utf-8",
    ".css"  => "text/css; charset=utf-8",
    ".js"   => "application/javascript; charset=utf-8",
    ".mjs"  => "application/javascript; charset=utf-8",
    ".json" => "application/json; charset=utf-8",
    ".svg"  => "image/svg+xml",
    ".png"  => "image/png",
    ".jpg"  => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".ico"  => "image/x-icon",
    ".woff2" => "font/woff2",
)

function _serve_static(state::ServerState, raw_path::AbstractString)
    decoded = try
        HTTP.URIs.unescapeuri(String(raw_path))
    catch
        return _error_response(400, "Malformed URL path")
    end

    if occursin('\0', decoded) || occursin('\\', decoded) || occursin("..", decoded)
        return _error_response(403, "Forbidden path")
    end

    rel = (decoded == "/" || isempty(decoded)) ? "index.html" : lstrip(decoded, '/')
    full = normpath(abspath(joinpath(state.web_dir, rel)))

    if !_path_within(full, state.web_dir)
        return _error_response(403, "Forbidden path")
    end

    if !isfile(full)
        return _error_response(404, "Asset not found: $decoded")
    end

    ext = lowercase(splitext(full)[2])
    mime = get(_MIME_TYPES, ext, "application/octet-stream")
    bytes = read(full)
    return HTTP.Response(
        200,
        [
            "Content-Type" => mime,
            "Cache-Control" => "no-cache",
        ],
        bytes,
    )
end

# ---------------------------------------------------------------------------
# API Endpoint Handlers
# ---------------------------------------------------------------------------

function _handle_files(state::ServerState)
    return _json_response(Dict{String, Any}(
        "root_dir" => state.root_dir,
        "files" => _discover_dng_files(state),
    ))
end

function _handle_open(state::ServerState, req::HTTP.Request)
    body = _parse_json_body(req)
    raw_path = strip(string(get(body, "path", "")))
    isempty(raw_path) && throw(ServerError(400, "Missing required 'path' field"))
    abs_path = _resolve_dng_path(state, raw_path)

    lock(state.lock) do
        if !(abs_path in state.opened_files)
            push!(state.opened_files, abs_path)
        end
    end

    rel = if _path_within(abs_path, state.root_dir; strict=true)
        replace(relpath(_canonicalize_path(abs_path), _canonicalize_path(state.root_dir)), '\\' => '/')
    else
        basename(abs_path)
    end

    return _json_response(Dict{String, Any}(
        "id" => abs_path,
        "name" => basename(abs_path),
        "rel_path" => rel,
        "path" => abs_path,
        "size" => Int64(filesize(abs_path)),
    ))
end

function _handle_structure(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    previews = _get_previews(state, path, doc)

    raw_node = doc.raw_ifd_path !== nothing ? find_ifd(doc, doc.raw_ifd_path) : nothing
    raw_w = _tag_int_val(raw_node, 0x0100, 0)
    raw_h = _tag_int_val(raw_node, 0x0101, 0)
    if (raw_w == 0 || raw_h == 0) && calib.active_area !== nothing
        top, left, bottom, right = calib.active_area
        raw_w = max(raw_w, right - left)
        raw_h = max(raw_h, bottom - top)
    end

    comp_tag = raw_node !== nothing ? get_tag(raw_node, 0x0103) : nothing
    compression_str = comp_tag !== nothing ? comp_tag.display_value : "Unknown"

    breakdown = Dict{String, Int64}(
        "header" => 0,
        "ifd" => 0,
        "tag_data" => 0,
        "xmp" => 0,
        "makernote" => 0,
        "preview_data" => 0,
        "raw_data" => 0,
        "opcode" => 0,
        "c2pa" => 0,
        "padding" => 0,
    )
    for sp in doc.spans
        cat = String(sp.category)
        breakdown[cat] = get(breakdown, cat, Int64(0)) + sp.length
    end

    bl = calib.black_level
    bl_flat = Float64[bl[1, 1], bl[1, 2], bl[2, 1], bl[2, 2]]
    opcode_count = sum(length(v) for v in values(doc.opcodes); init=0)

    summary = Dict{String, Any}(
        "camera_model" => calib.camera_model,
        "dng_version" => calib.dng_version,
        "raw_width" => raw_w,
        "raw_height" => raw_h,
        "bits_per_sample" => calib.bits_per_sample,
        "is_monochrome" => calib.is_monochrome,
        "photometric" => calib.photometric,
        "samples_per_pixel" => calib.samples_per_pixel,
        "cfa_pattern" => calib.cfa_string,
        "compression" => compression_str,
        "black_level" => bl_flat,
        "white_level" => _safe_num(calib.white_level),
        "preview_count" => length(previews),
        "opcode_count" => opcode_count,
        "has_xmp" => (doc.xmp_xml !== nothing && !isempty(doc.xmp_xml)),
        "has_makernote" => _has_makernote_node(doc.ifds),
        "has_c2pa" => has_c2pa(doc),
        "byte_breakdown" => breakdown,
    )

    spans_json = [
        Dict{String, Any}(
            "offset" => sp.offset,
            "length" => sp.length,
            "category" => String(sp.category),
            "label" => sp.label,
            "ifd_path" => sp.ifd_path,
        ) for sp in doc.spans
    ]

    return _json_response(Dict{String, Any}(
        "path" => doc.path,
        "name" => basename(doc.path),
        "file_size" => doc.file_size,
        "endian" => String(doc.endian),
        "magic" => Int(doc.magic),
        "raw_ifd_path" => doc.raw_ifd_path,
        "summary" => summary,
        "spans" => spans_json,
        "ifds" => [_serialize_ifd(n) for n in doc.ifds],
        "xmp_xml" => doc.xmp_xml,
        "opcodes" => _normalize_opcodes(doc.opcodes),
    ))
end

function _handle_hex(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    offset = _parse_int64_param(q, "offset", Int64(0))
    len = _parse_int64_param(q, "length", Int64(512))
    len = clamp(len, Int64(1), Int64(65536))
    res = read_hex_slice(path, offset, len)
    return _json_response(Dict{String, Any}(
        "offset" => res.offset,
        "length" => res.length,
        "file_size" => res.file_size,
        "lines" => res.hex_lines,
    ))
end

function _handle_previews(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    previews = _get_previews(state, path, doc)

    enc_file = HTTP.URIs.escapeuri(String(file_param))
    items = [
        Dict{String, Any}(
            "ifd_path" => p.ifd_path,
            "role" => String(p.role),
            "width" => p.width,
            "height" => p.height,
            "offset" => p.offset,
            "byte_length" => p.byte_length,
            "is_full_size" => p.is_full_size,
            "is_jpeg" => p.is_jpeg,
            "image_url" => "/api/dng/preview-image?file=$(enc_file)&ifd=$(HTTP.URIs.escapeuri(p.ifd_path))",
        ) for p in previews
    ]
    return _json_response(Dict{String, Any}("previews" => items))
end

function _handle_preview_image(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    ifd_param = strip(String(get(q, "ifd", "")))
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    previews = _get_previews(state, path, doc)

    isempty(previews) && throw(ServerError(404, "No embedded previews found in file"))

    chosen = nothing
    if isempty(ifd_param)
        chosen = previews[1]
    else
        for p in previews
            if p.ifd_path == ifd_param
                chosen = p
                break
            end
        end
    end
    chosen === nothing && throw(ServerError(404, "Preview not found for IFD: $ifd_param"))

    safe_name = replace(basename(path) * "_" * chosen.ifd_path, r"[^A-Za-z0-9._-]" => "_")
    if chosen.is_jpeg || (length(chosen.bytes) >= 2 && chosen.bytes[1] == 0xFF && chosen.bytes[2] == 0xD8)
        return HTTP.Response(
            200,
            [
                "Content-Type" => "image/jpeg",
                "Content-Disposition" => "inline; filename=\"$(safe_name).jpg\"",
                "Cache-Control" => "private, max-age=300",
            ],
            chosen.bytes,
        )
    end

    # Uncompressed RGB/Gray preview fallback -> encode as PNG
    w, h = chosen.width, chosen.height
    if w > 0 && h > 0 && length(chosen.bytes) == w * h * 3
        img = Array{UInt8, 3}(undef, h, w, 3)
        idx = 1
        @inbounds for y in 1:h, x in 1:w
            img[y, x, 1] = chosen.bytes[idx]
            img[y, x, 2] = chosen.bytes[idx + 1]
            img[y, x, 3] = chosen.bytes[idx + 2]
            idx += 3
        end
        png = encode_png_bytes(img)
        return HTTP.Response(
            200,
            [
                "Content-Type" => "image/png",
                "Content-Disposition" => "inline; filename=\"$(safe_name).png\"",
                "Cache-Control" => "private, max-age=300",
            ],
            png,
        )
    elseif w > 0 && h > 0 && length(chosen.bytes) == w * h
        img = Array{UInt8, 3}(undef, h, w, 3)
        idx = 1
        @inbounds for y in 1:h, x in 1:w
            v = chosen.bytes[idx]
            img[y, x, 1] = v
            img[y, x, 2] = v
            img[y, x, 3] = v
            idx += 1
        end
        png = encode_png_bytes(img)
        return HTTP.Response(
            200,
            [
                "Content-Type" => "image/png",
                "Content-Disposition" => "inline; filename=\"$(safe_name).png\"",
                "Cache-Control" => "private, max-age=300",
            ],
            png,
        )
    end

    return HTTP.Response(
        200,
        ["Content-Type" => "application/octet-stream"],
        chosen.bytes,
    )
end

function _handle_c2pa(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    verify = _parse_bool_param(q, "verify", true)
    res = extract_c2pa(doc; verify=verify)
    if get(res, "present", false) == true && get(res, "thumbnail", nothing) !== nothing
        enc_file = HTTP.URIs.escapeuri(String(file_param))
        res["thumbnail_url"] = "/api/dng/c2pa/thumbnail?file=$(enc_file)"
    else
        res["thumbnail_url"] = nothing
    end
    return _json_response(res)
end

function _handle_c2pa_thumbnail(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    thumb = extract_c2pa_thumbnail(doc)
    thumb === nothing && throw(ServerError(404, "No C2PA signed thumbnail found in file"))
    bytes, mime = thumb
    ext = occursin("png", lowercase(mime)) ? "png" : "jpg"
    safe_name = replace(first(splitext(basename(path))) * "_c2pa_thumb", r"[^A-Za-z0-9._-]" => "_")
    return HTTP.Response(
        200,
        [
            "Content-Type" => mime,
            "Content-Disposition" => "inline; filename=\"$(safe_name).$(ext)\"",
            "Cache-Control" => "private, max-age=300",
        ],
        bytes,
    )
end

function _handle_calibration(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    c = _get_calib(state, path, doc)

    return _json_response(Dict{String, Any}(
        "camera_model" => c.camera_model,
        "profile_name" => c.profile_name,
        "dng_version" => c.dng_version,
        "is_monochrome" => c.is_monochrome,
        "photometric" => c.photometric,
        "samples_per_pixel" => c.samples_per_pixel,
        "cfa_string" => c.cfa_string,
        "bits_per_sample" => c.bits_per_sample,
        "black_level" => _mat_to_rows(c.black_level),
        "white_level" => _safe_num(c.white_level),
        "has_linearization_table" => (c.linearization_table !== nothing && !isempty(c.linearization_table)),
        "active_area" => c.active_area === nothing ? nothing : collect(c.active_area),
        "default_crop_origin" => [_safe_num(c.default_crop_origin[1]), _safe_num(c.default_crop_origin[2])],
        "default_crop_size" => c.default_crop_size === nothing ? nothing : [_safe_num(c.default_crop_size[1]), _safe_num(c.default_crop_size[2])],
        "orientation" => c.orientation,
        "illuminant1" => Dict{String, Any}(
            "id" => c.illuminant1,
            "name" => c.illuminant1_name,
            "cct" => _safe_num(c.illuminant1_cct),
        ),
        "illuminant2" => Dict{String, Any}(
            "id" => c.illuminant2,
            "name" => c.illuminant2_name,
            "cct" => _safe_num(c.illuminant2_cct),
        ),
        "color_matrix1" => _mat_to_rows(c.color_matrix1),
        "color_matrix2" => _mat_to_rows(c.color_matrix2),
        "camera_calibration1" => _mat_to_rows(c.camera_calibration1),
        "camera_calibration2" => _mat_to_rows(c.camera_calibration2),
        "forward_matrix1" => _mat_to_rows(c.forward_matrix1),
        "forward_matrix2" => _mat_to_rows(c.forward_matrix2),
        "as_shot_neutral" => [_safe_num(v) for v in c.as_shot_neutral],
        "analog_balance" => [_safe_num(v) for v in c.analog_balance],
        "wb_gains" => [_safe_num(v) for v in c.wb_gains],
        "estimated_cct" => c.is_monochrome ? nothing : _safe_num(c.estimated_cct),
        "estimated_tint" => c.is_monochrome ? nothing : _safe_num(c.estimated_tint),
        "baseline_exposure" => _safe_num(c.baseline_exposure),
        "interp_weight" => _safe_num(c.interp_weight),
        "camera_to_xyz_d50" => _mat_to_rows(c.camera_to_xyz_d50),
        "camera_to_srgb" => _mat_to_rows(c.camera_to_srgb),
        "camera_to_p3" => _mat_to_rows(c.camera_to_p3),
        "profile_tone_curve" => [[_safe_num(pt[1]), _safe_num(pt[2])] for pt in c.profile_tone_curve],
        "opcodes" => _normalize_opcodes(c.opcodes),
        "has_warp_opcode" => has_warp_opcode(c),
    ))
end

function _handle_raw_stats(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)
    analysis = _get_analysis(state, path, raw, calib)

    channels_json = [
        Dict{String, Any}(
            "name" => ch.name,
            "count" => ch.count,
            "min" => ch.min_val,
            "max" => ch.max_val,
            "mean" => _safe_num(ch.mean_val),
            "median" => _safe_num(ch.median_val),
            "std" => _safe_num(ch.std_val),
            "p1" => _safe_num(ch.p1),
            "p50" => _safe_num(ch.p50),
            "p99" => _safe_num(ch.p99),
            "black_level" => _safe_num(ch.black_level),
            "white_level" => _safe_num(ch.white_level),
            "below_black_count" => ch.below_black_count,
            "below_black_pct" => _safe_num(ch.below_black_pct),
            "clipped_count" => ch.clipped_count,
            "clipped_pct" => _safe_num(ch.clipped_pct),
        ) for ch in analysis.channels
    ]

    return _json_response(Dict{String, Any}(
        "width" => raw.width,
        "height" => raw.height,
        "raw_width" => raw.raw_width,
        "raw_height" => raw.raw_height,
        "total_pixels" => analysis.total_pixels,
        "is_monochrome" => analysis.is_monochrome,
        "cfa_string" => raw.cfa_string,
        "cfa_pattern" => [Int(c) for c in raw.cfa_pattern],
        "black_level" => _mat_to_rows(analysis.black_level),
        "white_level" => _safe_num(analysis.white_level),
        "decode_ms" => _safe_num(raw.decode_ms),
        "channels" => channels_json,
        "hist_bins" => analysis.hist_bins,
        "hist_edges" => [_safe_num(e) for e in analysis.hist_edges],
        "hist_linear" => analysis.hist_linear,
        "hist_log" => analysis.hist_log,
        "has_warp_opcode" => has_warp_opcode(calib),
    ))
end

function _parse_bool_param(params::AbstractDict, key::String, default::Bool=false)::Bool
    val = get(params, key, nothing)
    val === nothing && return default
    val isa Bool && return val
    s = lowercase(strip(string(val)))
    isempty(s) && return default
    return s in ("1", "true", "yes", "on")
end

const _VALID_RAW_MODES = (:bayer_color, :raw_gray, :mono, :channel_r, :channel_g1, :channel_g2, :channel_b)
const _VALID_STRETCHES = (:auto, :linear, :gamma)

function _handle_raw_view(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    mode = Symbol(lowercase(strip(string(get(q, "mode", "bayer_color")))))
    mode in _VALID_RAW_MODES || throw(ServerError(400, "Invalid raw view mode: $mode"))

    stretch = Symbol(lowercase(strip(string(get(q, "stretch", "auto")))))
    stretch in _VALID_STRETCHES || throw(ServerError(400, "Invalid stretch mode: $stretch"))

    x = _parse_int_param(q, "x", 0)
    y = _parse_int_param(q, "y", 0)
    w = _parse_int_param(q, "w", 0)
    h = _parse_int_param(q, "h", 0)
    out_w = clamp(_parse_int_param(q, "out_w", 1024), 2, 4096)
    apply_warp = _parse_bool_param(q, "apply_warp", false)

    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)

    img = render_raw_view(raw, calib; mode=mode, x=x, y=y, w=w, h=h, out_w=out_w, stretch=stretch, apply_warp=apply_warp)
    png_bytes = encode_png_bytes(img)
    return HTTP.Response(
        200,
        [
            "Content-Type" => "image/png",
            "X-Image-Width" => string(size(img, 2)),
            "X-Image-Height" => string(size(img, 1)),
            "X-Sensor-Width" => string(raw.width),
            "X-Sensor-Height" => string(raw.height),
            "Cache-Control" => "no-store",
        ],
        png_bytes,
    )
end

function _handle_raw_probe(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    x = _parse_int_param(q, "x", 0)
    y = _parse_int_param(q, "y", 0)
    mode = Symbol(lowercase(strip(string(get(q, "mode", "bayer_color")))))
    mode in _VALID_RAW_MODES || (mode = :bayer_color)
    apply_warp = _parse_bool_param(q, "apply_warp", false)

    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)

    cx = clamp(x, 0, max(0, raw.width - 1))
    cy = clamp(y, 0, max(0, raw.height - 1))
    p = probe_pixel(raw, calib, cx, cy; mode=mode, apply_warp=apply_warp)

    return _json_response(Dict{String, Any}(
        "x" => p.x,
        "y" => p.y,
        "cfa_label" => p.cfa_label,
        "raw_dn" => p.raw_dn,
        "black_level" => _safe_num(p.black_level),
        "black_subtracted" => _safe_num(p.black_subtracted),
        "normalized" => _safe_num(p.normalized),
        "neighborhood_5x5" => _mat_to_rows(p.neighborhood_5x5),
        "neighborhood_cfa" => _mat_to_rows(p.neighborhood_cfa),
    ))
end

const _VALID_NOISE_METRICS = (:sigma, :snr, :signal)

function _handle_raw_noise(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)
    result = analyze_noise(raw, calib)
    return _json_response(result)
end

function _handle_raw_noise_map(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    metric = Symbol(lowercase(strip(string(get(q, "metric", "sigma")))))
    metric in _VALID_NOISE_METRICS || throw(ServerError(400, "Invalid noise map metric: $metric"))
    out_w = clamp(_parse_int_param(q, "out_w", 640), 64, 1400)

    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)
    img = render_noise_map(raw, calib; metric=metric, out_w=out_w)
    png_bytes = encode_png_bytes(img)
    return HTTP.Response(
        200,
        [
            "Content-Type" => "image/png",
            "X-Image-Width" => string(size(img, 2)),
            "X-Image-Height" => string(size(img, 1)),
            "X-Sensor-Width" => string(raw.width),
            "X-Sensor-Height" => string(raw.height),
            "Cache-Control" => "no-store",
        ],
        png_bytes,
    )
end

function _handle_raw_noise_patch(state::ServerState, q::AbstractDict)
    file_param = get(q, "file", "")
    path = _resolve_dng_path(state, file_param)
    x = _parse_int_param(q, "x", 0)
    y = _parse_int_param(q, "y", 0)
    sz = clamp(_parse_int_param(q, "size", 64), 16, 256)

    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)
    result = analyze_noise_patch(raw, calib, x, y; size_px=sz)
    return _json_response(result)
end

const _VALID_ENGINES = (:julia, :libraw)
const _VALID_STAGES = (:raw_norm, :white_balance, :demosaic, :color_matrix, :final)
const _VALID_DEMOSAICS = (:none, :half, :bilinear, :malvar, :hamilton_adams, :rcd)
const _VALID_WB_MODES = (:as_shot, :none, :custom)
const _VALID_COLOR_SPACES = (:srgb, :display_p3, :camera_raw)
const _VALID_TONE_CURVES = (:srgb, :linear, :filmic, :profile)

function _parse_pipeline_params(body::AbstractDict; default_preview_max_dim::Int=1400, force_full_res::Bool=false)::PipelineParams
    stage = Symbol(lowercase(strip(string(get(body, "stage", "final")))))
    stage in _VALID_STAGES || throw(ServerError(400, "Invalid stage: $stage"))

    demosaic = Symbol(lowercase(strip(string(get(body, "demosaic", "malvar")))))
    demosaic in _VALID_DEMOSAICS || throw(ServerError(400, "Invalid demosaic: $demosaic"))

    wb_mode = Symbol(lowercase(strip(string(get(body, "wb_mode", "as_shot")))))
    wb_mode in _VALID_WB_MODES || throw(ServerError(400, "Invalid wb_mode: $wb_mode"))

    wb_raw = get(body, "wb_gains", [1.0, 1.0, 1.0])
    wb_gains = if wb_raw isa AbstractVector && length(wb_raw) == 3
        (Float32(wb_raw[1]), Float32(wb_raw[2]), Float32(wb_raw[3]))
    else
        (1.0f0, 1.0f0, 1.0f0)
    end

    exposure_ev = Float32(get(body, "exposure_ev", 0.0))
    apply_baseline = Bool(get(body, "apply_baseline_exposure", true))

    color_space = Symbol(lowercase(strip(string(get(body, "color_space", "srgb")))))
    color_space in _VALID_COLOR_SPACES || throw(ServerError(400, "Invalid color_space: $color_space"))

    tone_curve = Symbol(lowercase(strip(string(get(body, "tone_curve", "srgb")))))
    tone_curve in _VALID_TONE_CURVES || throw(ServerError(400, "Invalid tone_curve: $tone_curve"))

    apply_crop = Bool(get(body, "apply_crop", true))
    apply_warp = Bool(get(body, "apply_warp", false))
    preview_max_dim = force_full_res ? 0 : max(0, Int(get(body, "preview_max_dim", default_preview_max_dim)))

    crop_rect = nothing
    raw_cr = get(body, "crop_rect", nothing)
    if raw_cr isa AbstractVector && length(raw_cr) == 4
        crop_rect = (Int(raw_cr[1]), Int(raw_cr[2]), Int(raw_cr[3]), Int(raw_cr[4]))
    end

    return PipelineParams(
        stage = force_full_res ? :final : stage,
        demosaic = demosaic,
        wb_mode = wb_mode,
        wb_gains = wb_gains,
        exposure_ev = exposure_ev,
        apply_baseline_exposure = apply_baseline,
        color_space = color_space,
        tone_curve = tone_curve,
        apply_crop = apply_crop,
        apply_warp = apply_warp,
        preview_max_dim = preview_max_dim,
        crop_rect = crop_rect,
    )
end

function _parse_upright_roi(body::AbstractDict)::Union{NTuple{4, Int}, Nothing}
    raw_roi = get(body, "roi", nothing)
    if raw_roi isa AbstractDict
        rx = round(Int, Float64(get(raw_roi, "x", 0)))
        ry = round(Int, Float64(get(raw_roi, "y", 0)))
        rw = round(Int, Float64(get(raw_roi, "w", 0)))
        rh = round(Int, Float64(get(raw_roi, "h", 0)))
        (rw >= 2 && rh >= 2) && return (rx, ry, rw, rh)
    elseif raw_roi isa AbstractVector && length(raw_roi) == 4
        rx = round(Int, Float64(raw_roi[1]))
        ry = round(Int, Float64(raw_roi[2]))
        rw = round(Int, Float64(raw_roi[3]))
        rh = round(Int, Float64(raw_roi[4]))
        (rw >= 2 && rh >= 2) && return (rx, ry, rw, rh)
    end
    return nothing
end

function _handle_pipeline_render(state::ServerState, req::HTTP.Request)
    body = _parse_json_body(req)
    file_param = string(get(body, "file", ""))
    path = _resolve_dng_path(state, file_param)

    engine = Symbol(lowercase(strip(string(get(body, "engine", "julia")))))
    engine in _VALID_ENGINES || throw(ServerError(400, "Invalid engine: $engine"))

    params = _parse_pipeline_params(body; default_preview_max_dim=1400, force_full_res=false)
    roi = _parse_upright_roi(body)

    doc = _get_doc(state, path)
    calib = _get_calib(state, path, doc)
    raw = decode_raw(path)
    frame = _full_upright_frame(raw.width, raw.height, calib, params.apply_crop)

    # Clamp ROI cleanly in upright full-image coordinates when requested
    clamped_roi = if roi !== nothing
        ux = clamp(roi[1], 0, max(0, frame.full_w - 2))
        uy = clamp(roi[2], 0, max(0, frame.full_h - 2))
        uw = clamp(roi[3], 2, min(2048, frame.full_w - ux))
        uh = clamp(roi[4], 2, min(2048, frame.full_h - uy))
        (ux, uy, uw, uh)
    else
        nothing
    end

    res = if engine == :julia
        if clamped_roi !== nothing
            render_pipeline_roi(raw, calib, params, clamped_roi)
        else
            run_pipeline(raw, calib, params)
        end
    else
        use_cam_wb = (params.wb_mode !== :none)
        out_color = params.color_space === :camera_raw ? 0 : 1
        t_lr = time_ns()
        ref = render_libraw_reference(path; output_bps=8, use_camera_wb=use_cam_wb, output_color=out_color, use_cache=true)
        libraw_ms = (time_ns() - t_lr) / 1.0e6
        _slice_libraw_to_result(ref, raw, calib, params, clamped_roi, libraw_ms)
    end

    img_out = if clamped_roi === nothing && params.preview_max_dim > 0 && max(size(res.image, 1), size(res.image, 2)) > params.preview_max_dim
        _downsample_rgb_f32(res.image, params.preview_max_dim)
    else
        res.image
    end

    png_bytes = encode_png_bytes(img_out)
    data_url = "data:image/png;base64," * base64encode(png_bytes)

    timings_json = [
        Dict{String, Any}("stage" => String(first(p)), "ms" => _safe_num(last(p)))
        for p in res.timings_ms
    ]

    return _json_response(Dict{String, Any}(
        "width" => size(img_out, 2),
        "height" => size(img_out, 1),
        "full_width" => frame.full_w,
        "full_height" => frame.full_h,
        "roi" => clamped_roi === nothing ? nothing : Dict{String, Any}(
            "x" => clamped_roi[1],
            "y" => clamped_roi[2],
            "w" => clamped_roi[3],
            "h" => clamped_roi[4],
        ),
        "engine" => String(engine),
        "is_monochrome" => (raw.is_monochrome || calib.is_monochrome),
        "stage" => String(res.stage),
        "demosaic" => String(res.demosaic),
        "total_ms" => _safe_num(res.total_ms),
        "timings" => timings_json,
        "histogram" => Dict{String, Any}(
            "r" => res.hist_r,
            "g" => res.hist_g,
            "b" => res.hist_b,
        ),
        "image_data_url" => data_url,
    ))
end

function _normalize_export_format(fmt_str::AbstractString)::Symbol
    s = lowercase(strip(String(fmt_str)))
    if s in ("tif", "tiff")
        return :tiff
    elseif s == "png"
        return :png
    elseif s in ("jpg", "jpeg")
        return :jpeg
    elseif s == "auto"
        return :auto
    end
    throw(ServerError(400, "Unsupported export format: $fmt_str (use tiff, png, or jpeg)"))
end

function _handle_export(state::ServerState, req::HTTP.Request)
    body = _parse_json_body(req)
    file_param = string(get(body, "file", ""))
    path = _resolve_dng_path(state, file_param)

    engine = Symbol(lowercase(strip(string(get(body, "engine", "julia")))))
    engine in _VALID_ENGINES || throw(ServerError(400, "Invalid engine: $engine"))

    fmt = _normalize_export_format(string(get(body, "format", "tiff")))
    bit_depth = Int(get(body, "bit_depth", fmt == :tiff ? 16 : 8))
    bit_depth in (8, 16) || throw(ServerError(400, "Invalid bit_depth: $bit_depth (must be 8 or 16)"))
    jpeg_quality = clamp(Int(get(body, "jpeg_quality", 92)), 1, 100)

    params = _parse_pipeline_params(body; default_preview_max_dim=0, force_full_res=true)

    raw_out = strip(string(get(body, "out_path", "")))
    occursin('\0', raw_out) && throw(ServerError(400, "Invalid out_path: contains null byte"))
    out_path = if isempty(raw_out)
        ext = fmt == :jpeg ? "jpg" : (fmt == :auto ? "tiff" : String(fmt))
        base = first(splitext(basename(path)))
        doc_exp = _get_doc(state, path)
        calib_exp = _get_calib(state, path, doc_exp)
        dm_tag = (engine == :julia && calib_exp.is_monochrome) ? "mono" : string(params.demosaic)
        joinpath(state.root_dir, "exports", "$(base)_$(engine)_$(dm_tag).$(ext)")
    else
        expanded = expanduser(raw_out)
        full = isabspath(expanded) ? expanded : joinpath(state.root_dir, expanded)
        abspath(full)
    end

    # Sandbox writes: exported images must land strictly inside the served root
    # directory (default target is <root>/exports/) and never target a directory.
    # Symlinks along the path are resolved so symlink escapes are blocked.
    label = isempty(raw_out) ? out_path : raw_out
    _path_within(out_path, state.root_dir; strict=true) || throw(ServerError(
        400,
        "out_path must be strictly inside the server root directory ($(state.root_dir)): $label",
    ))
    isdir(out_path) && throw(ServerError(
        400,
        "out_path must be a file path, not an existing directory: $label",
    ))

    t0 = time_ns()
    res = convert_dng(path; params=params, engine=engine, output_bps=(bit_depth >= 16 ? 16 : 8))
    saved_path = export_image(res.image, out_path; format=fmt, bit_depth=bit_depth, jpeg_quality=jpeg_quality)
    total_ms = (time_ns() - t0) / 1.0e6

    resolved_fmt = if fmt == :auto
        ext = lowercase(splitext(saved_path)[2])
        ext in (".jpg", ".jpeg") ? "jpeg" : (ext == ".png" ? "png" : "tiff")
    else
        String(fmt)
    end

    return _json_response(Dict{String, Any}(
        "out_path" => saved_path,
        "file_size" => Int64(filesize(saved_path)),
        "width" => res.width,
        "height" => res.height,
        "format" => resolved_fmt,
        "bit_depth" => bit_depth,
        "total_ms" => round(total_ms; digits=2),
    ))
end

# ---------------------------------------------------------------------------
# Main HTTP Router & Entry Point
# ---------------------------------------------------------------------------

function _route_request(state::ServerState, req::HTTP.Request)
    try
        # DNS-rebinding mitigation: when bound to loopback only, reject requests
        # whose Host header is not a loopback host (e.g. evil.com rebinding to 127.0.0.1).
        if !state.allow_remote
            host_hdr = String(HTTP.header(req, "Host"))
            if !isempty(strip(host_hdr)) && !_is_loopback_host_header(host_hdr)
                return _error_response(403, "Forbidden Host header for loopback server: $(host_hdr)")
            end
        end

        uri = HTTP.URI(req.target)
        path = uri.path
        method = uppercase(String(req.method))
        q = HTTP.queryparams(uri)

        if method == "GET" && path == "/api/files"
            return _handle_files(state)
        elseif method == "POST" && path == "/api/open"
            return _handle_open(state, req)
        elseif method == "GET" && path == "/api/dng/structure"
            return _handle_structure(state, q)
        elseif method == "GET" && path == "/api/dng/hex"
            return _handle_hex(state, q)
        elseif method == "GET" && path == "/api/dng/previews"
            return _handle_previews(state, q)
        elseif method == "GET" && path == "/api/dng/preview-image"
            return _handle_preview_image(state, q)
        elseif method == "GET" && path == "/api/dng/calibration"
            return _handle_calibration(state, q)
        elseif method == "GET" && path == "/api/dng/c2pa"
            return _handle_c2pa(state, q)
        elseif method == "GET" && path == "/api/dng/c2pa/thumbnail"
            return _handle_c2pa_thumbnail(state, q)
        elseif method == "GET" && path == "/api/dng/raw/stats"
            return _handle_raw_stats(state, q)
        elseif method == "GET" && path == "/api/dng/raw/view"
            return _handle_raw_view(state, q)
        elseif method == "GET" && path == "/api/dng/raw/probe"
            return _handle_raw_probe(state, q)
        elseif method == "GET" && path == "/api/dng/raw/noise"
            return _handle_raw_noise(state, q)
        elseif method == "GET" && path == "/api/dng/raw/noise-map"
            return _handle_raw_noise_map(state, q)
        elseif method == "GET" && path == "/api/dng/raw/noise-patch"
            return _handle_raw_noise_patch(state, q)
        elseif method == "POST" && path == "/api/dng/pipeline/render"
            return _handle_pipeline_render(state, req)
        elseif method == "POST" && path == "/api/dng/export"
            return _handle_export(state, req)
        elseif startswith(path, "/api/")
            return _error_response(404, "Unknown API endpoint: $method $path")
        elseif method == "GET" || method == "HEAD"
            resp = _serve_static(state, path)
            if method == "HEAD"
                return HTTP.Response(resp.status, resp.headers, UInt8[])
            end
            return resp
        else
            return _error_response(405, "Method not allowed: $method")
        end
    catch e
        if e isa ServerError
            return _error_response(e.status, e.message)
        elseif e isa ArgumentError
            return _error_response(400, sprint(showerror, e))
        else
            @error "Unhandled server error" exception=(e, catch_backtrace())
            return _error_response(500, "Internal server error: $(sprint(showerror, e))")
        end
    end
end

const _SIGINT_NUM = Cint(2)
const _SIGINT_COUNT = Threads.Atomic{Int}(0)

function _uv_sigint_cb(::Ptr{Cvoid}, ::Cint)::Cvoid
    Threads.atomic_add!(_SIGINT_COUNT, 1)
    return nothing
end

function _uv_signal_close_cb(handle::Ptr{Cvoid})::Cvoid
    Libc.free(handle)
    return nothing
end

struct _SigintWatcher
    handle::Ptr{Cvoid}
    old_sigaction::Union{Vector{UInt8}, Nothing}
end

function _start_sigint_watcher()::_SigintWatcher
    Threads.atomic_xchg!(_SIGINT_COUNT, 0)
    old_sa = nothing
    @static if Sys.isunix()
        buf = zeros(UInt8, 256)
        if ccall(:sigaction, Cint, (Cint, Ptr{Cvoid}, Ptr{Cvoid}), _SIGINT_NUM, C_NULL, buf) == 0
            old_sa = buf
        end
    end

    sz = ccall(:uv_handle_size, Csize_t, (Cint,), Base.UV_SIGNAL)
    sz == 0 && return _SigintWatcher(C_NULL, old_sa)
    handle = Libc.malloc(sz)
    handle == C_NULL && return _SigintWatcher(C_NULL, old_sa)

    cb = @cfunction(_uv_sigint_cb, Cvoid, (Ptr{Cvoid}, Cint))
    Base.iolock_begin()
    try
        rc1 = ccall(:uv_signal_init, Cint, (Ptr{Cvoid}, Ptr{Cvoid}), Base.eventloop(), handle)
        if rc1 != 0
            Libc.free(handle)
            return _SigintWatcher(C_NULL, old_sa)
        end
        rc2 = ccall(:uv_signal_start, Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Cint), handle, cb, _SIGINT_NUM)
        if rc2 != 0
            close_cb = @cfunction(_uv_signal_close_cb, Cvoid, (Ptr{Cvoid},))
            ccall(:uv_close, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), handle, close_cb)
            return _SigintWatcher(C_NULL, old_sa)
        end
    finally
        Base.iolock_end()
    end
    return _SigintWatcher(handle, old_sa)
end

function _stop_sigint_watcher(w::_SigintWatcher)::Nothing
    if w.handle != C_NULL
        close_cb = @cfunction(_uv_signal_close_cb, Cvoid, (Ptr{Cvoid},))
        Base.iolock_begin()
        try
            ccall(:uv_signal_stop, Cint, (Ptr{Cvoid},), w.handle)
            ccall(:uv_close, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), w.handle, close_cb)
        finally
            Base.iolock_end()
        end
        yield()
        @static if Sys.isunix()
            if w.old_sigaction !== nothing
                ccall(:sigaction, Cint, (Cint, Ptr{Cvoid}, Ptr{Cvoid}), _SIGINT_NUM, w.old_sigaction, C_NULL)
            end
        else
            try
                ccall(:jl_install_sigint_handler, Cvoid, ())
            catch
            end
        end
    end
    return nothing
end

function _shutdown_server(srv::HTTP.Server; grace_seconds::Float64=0.5, sig_count_at_start::Int=0)
    close_task = @async try
        close(srv)
    catch
    end
    try
        deadline = time() + grace_seconds
        while !istaskdone(close_task) && time() < deadline
            if sig_count_at_start > 0 && _SIGINT_COUNT[] > sig_count_at_start
                break
            end
            sleep(0.02)
        end
    catch e
        if !(e isa InterruptException)
            rethrow(e)
        end
    end
    if !istaskdone(close_task)
        try
            HTTP.forceclose(srv)
        catch
        end
        try
            force_deadline = time() + 0.5
            while !istaskdone(close_task) && time() < force_deadline
                sleep(0.01)
            end
        catch
        end
    end
    return nothing
end

"""
    serve(; dir::AbstractString=pwd(), host::AbstractString="127.0.0.1", port::Int=8080,
           async::Bool=false, allow_remote::Bool=false)

Start the local DngExplorer HTTP server serving the Zero-Build Dark-Studio Web UI and
REST/binary API for DNG inspection, raw analysis, and conversion.

This server exposes local-file read and conversion APIs, so by default it refuses to
bind to any non-loopback host (`localhost`, `127.0.0.0/8`, `::1`). Pass
`allow_remote=true` (CLI: `--allow-remote`) to explicitly opt in to binding a public
interface and exposing those APIs to the network.

When `async=true`, returns the running `HTTP.Server` instance (supports `port=0` for an
ephemeral port) so callers and tests can cleanly stop it via `close(srv)`.
"""
function serve(; dir::AbstractString=pwd(), host::AbstractString="127.0.0.1", port::Int=8080, async::Bool=false, allow_remote::Bool=false)
    host_str = strip(String(host))
    is_loopback = _is_loopback_host(host_str)
    if !allow_remote && !is_loopback
        throw(ArgumentError(
            "Refusing to bind non-loopback host '$(host_str)'. This server exposes local " *
            "file read/convert APIs; binding a public interface would expose them to " *
            "the network. Pass allow_remote=true (CLI: --allow-remote) to override.",
        ))
    end
    state = ServerState(dir; allow_remote=allow_remote)
    handler = req -> _route_request(state, req)

    if async
        return HTTP.serve!(handler, host_str, port; verbose=false)
    end

    Base.exit_on_sigint(false)
    srv = HTTP.serve!(handler, host_str, port; verbose=false)
    sig_watcher = _start_sigint_watcher()
    actual_port = try
        Int(srv.bound_port)
    catch
        port
    end
    url_host = (occursin(':', host_str) && !startswith(host_str, '[')) ? "[$(host_str)]" : host_str
    println("DngExplorer.jl Web Explorer running at http://$(url_host):$(actual_port)")
    println("  Root directory: $(state.root_dir)")
    println("  Web assets:     $(state.web_dir)")
    if allow_remote && !is_loopback
        println("  WARNING: Bound to non-loopback host '$(host_str)' (--allow-remote). " *
                "Unauthenticated local .DNG read APIs (including paths outside --dir) " *
                "and export APIs (within --dir) are exposed to the network.")
    end
    println("  Press Ctrl+C to stop.")
    flush(stdout)

    interrupted = false
    sig_count = 0
    try
        # HTTP.jl v2 runs connection tasks on the :interactive thread pool, which can
        # absorb Julia's thread-1 InterruptException after keep-alive requests.
        # Watching SIGINT via libuv guarantees immediate, deterministic shutdown.
        while isopen(srv) && _SIGINT_COUNT[] == 0
            sleep(0.05)
        end
        if _SIGINT_COUNT[] > 0
            interrupted = true
            sig_count = _SIGINT_COUNT[]
            println("\nShutting down DngExplorer.jl server…")
            flush(stdout)
        end
    catch e
        if e isa InterruptException
            interrupted = true
            sig_count = _SIGINT_COUNT[]
            println("\nShutting down DngExplorer.jl server…")
            flush(stdout)
        else
            rethrow(e)
        end
    finally
        _shutdown_server(srv; sig_count_at_start=sig_count)
        if interrupted
            println("Server stopped.")
            flush(stdout)
        end
        _stop_sigint_watcher(sig_watcher)
    end
    return nothing
end
