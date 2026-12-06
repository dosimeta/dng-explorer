# Direct zero-reencoding extraction of embedded JPEG previews and thumbnails from DNG IFDs.

function _extract_jpeg_dimensions(bytes::Vector{UInt8})::Tuple{Int, Int}
    n = length(bytes)
    (n < 4 || bytes[1] != 0xff || bytes[2] != 0xd8) && return (0, 0)
    i = 3
    while i + 3 <= n
        if bytes[i] != 0xff
            i += 1
            continue
        end
        while i <= n && bytes[i] == 0xff
            i += 1
        end
        i > n && break
        marker = bytes[i]
        i += 1
        if marker == 0xd9 || marker == 0xda # EOI or SOS
            break
        elseif marker == 0x01 || (0xd0 <= marker <= 0xd7)
            continue
        end
        i + 1 > n && break
        seg_len = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
        seg_len < 2 && break
        if marker in (0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf)
            if i + 6 <= n
                h = (Int(bytes[i + 3]) << 8) | Int(bytes[i + 4])
                w = (Int(bytes[i + 5]) << 8) | Int(bytes[i + 6])
                return (w, h)
            end
        end
        i += seg_len
    end
    return (0, 0)
end

function _find_jpeg_eoi_end(bytes::Vector{UInt8})::Int
    n = length(bytes)
    (n < 4 || bytes[1] != 0xff || bytes[2] != 0xd8) && return n
    # If already cleanly terminated with EOI, keep as-is
    if bytes[n - 1] == 0xff && bytes[n] == 0xd9
        return n
    end

    # Spec-compliant JPEG marker walk from SOI (handles EXIF APP1 thumbnails,
    # progressive multi-scan SOS, 0xFF00 byte-stuffing, and RST0..RST7 markers)
    i = 3
    while i < n
        if bytes[i] != 0xff
            # Unexpected non-marker byte; fall back to tail scan
            break
        end
        while i <= n && bytes[i] == 0xff
            i += 1
        end
        i > n && break
        marker = bytes[i]
        i += 1

        if marker == 0xd9 # EOI!
            return i - 1
        elseif marker == 0x00 || marker == 0x01 || (0xd0 <= marker <= 0xd8)
            continue
        elseif marker == 0xda # SOS: skip header, then scan entropy-coded data
            i + 1 > n && break
            seg_len = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
            seg_len < 2 && break
            i += seg_len
            # Scan entropy-coded data until a real marker (0xFF followed by non-0x00, non-RST)
            while i < n
                if @inbounds(bytes[i]) == 0xff
                    j = i + 1
                    while j <= n && @inbounds(bytes[j]) == 0xff
                        j += 1
                    end
                    j > n && break
                    m2 = @inbounds bytes[j]
                    if m2 == 0x00 || (0xd0 <= m2 <= 0xd7)
                        i = j + 1
                        continue
                    elseif m2 == 0xd9 # EOI!
                        return j
                    else
                        # Another marker (e.g. next SOS in progressive JPEG, DHT, DQT, COM)
                        i = j - 1
                        break
                    end
                else
                    i += 1
                end
            end
        else
            # Regular length-prefixed marker segment (APPn, DQT, DHT, SOFn, DRI, COM, etc.)
            i + 1 > n && break
            seg_len = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
            seg_len < 2 && break
            i += seg_len
        end
    end

    # Fallback: scan trailing 4096 bytes backwards for EOI (0xFF 0xD9)
    search_start = max(3, n - 4096)
    for k in (n - 1):-1:search_start
        if bytes[k] == 0xff && bytes[k + 1] == 0xd9
            return k + 1
        end
    end
    return n
end

function _trim_jpeg_trailing_padding(bytes::Vector{UInt8})::Vector{UInt8}
    eoi_end = _find_jpeg_eoi_end(bytes)
    return eoi_end < length(bytes) ? bytes[1:eoi_end] : bytes
end

function _read_stream_chunks(io::IO, file_size::Int64, offsets::Vector{Int64}, counts::Vector{Int64})::Tuple{Int64, Vector{UInt8}}
    n = min(length(offsets), length(counts))
    n == 0 && return (Int64(0), UInt8[])

    first_off = offsets[1]
    if n == 1
        off = offsets[1]
        cnt = counts[1]
        if off < 0 || cnt <= 0 || off + cnt > file_size
            return (off, UInt8[])
        end
        seek(io, off)
        return (off, read(io, cnt))
    end

    total = Int64(0)
    for i in 1:n
        o = offsets[i]
        c = counts[i]
        if o >= 0 && c > 0 && o + c <= file_size
            total += c
        end
    end
    buf = Vector{UInt8}(undef, total)
    pos = 1
    for i in 1:n
        o = offsets[i]
        c = counts[i]
        if o >= 0 && c > 0 && o + c <= file_size
            seek(io, o)
            readbytes!(io, @view(buf[pos:(pos + c - 1)]), c)
            pos += c
        end
    end
    return (first_off, buf)
end

"""
    extract_previews(doc::DngDocument) -> Vector{EmbeddedPreview}

Extract all embedded JPEG previews and thumbnails directly from `doc` without re-encoding.
Scans all IFDs with `role in (:preview_jpeg, :thumbnail_jpeg)` using `JPEGInterchangeFormat`/
`JPEGInterchangeFormatLength`, `StripOffsets`/`StripByteCounts`, or `TileOffsets`/`TileByteCounts`.
"""
function extract_previews(doc::DngDocument)::Vector{EmbeddedPreview}
    isfile(doc.path) || throw(ArgumentError("DNG file not found: $(doc.path)"))

    # Determine raw dimensions to classify full-size previews
    raw_w = 0
    raw_h = 0
    if doc.raw_ifd_path !== nothing
        raw_node = find_ifd(doc, doc.raw_ifd_path)
        if raw_node !== nothing
            raw_w = _int_tag(raw_node.tags, 0x0100, 0)
            raw_h = _int_tag(raw_node.tags, 0x0101, 0)
        end
    end

    preview_nodes = IfdNode[]
    function _collect(node::IfdNode)
        if node.role in (:preview_jpeg, :thumbnail_jpeg)
            push!(preview_nodes, node)
        end
        for ch in node.children
            _collect(ch)
        end
    end
    for root in doc.ifds
        _collect(root)
    end

    previews = EmbeddedPreview[]
    isempty(preview_nodes) && return previews

    open(doc.path, "r") do io
        for node in preview_nodes
            width = _int_tag(node.tags, 0x0100, 0)
            height = _int_tag(node.tags, 0x0101, 0)
            compression = UInt16(_int_tag(node.tags, 0x0103, 1))
            photometric = UInt16(_int_tag(node.tags, 0x0106, 0))

            jpeg_offs = _u64_vec_tag(node.tags, 0x0201)
            jpeg_cnts = _u64_vec_tag(node.tags, 0x0202)
            strip_offs = _u64_vec_tag(node.tags, 0x0111)
            strip_cnts = _u64_vec_tag(node.tags, 0x0117)
            tile_offs = _u64_vec_tag(node.tags, 0x0144)
            tile_cnts = _u64_vec_tag(node.tags, 0x0145)

            offset, bytes = if !isempty(jpeg_offs) && !isempty(jpeg_cnts)
                _read_stream_chunks(io, doc.file_size, jpeg_offs, jpeg_cnts)
            elseif !isempty(strip_offs) && !isempty(strip_cnts)
                _read_stream_chunks(io, doc.file_size, strip_offs, strip_cnts)
            elseif !isempty(tile_offs) && !isempty(tile_cnts)
                _read_stream_chunks(io, doc.file_size, tile_offs, tile_cnts)
            else
                (Int64(0), UInt8[])
            end

            isempty(bytes) && continue

            is_jpeg = length(bytes) >= 4 && bytes[1] == 0xff && bytes[2] == 0xd8
            if is_jpeg
                bytes = _trim_jpeg_trailing_padding(bytes)
                if width == 0 || height == 0
                    jw, jh = _extract_jpeg_dimensions(bytes)
                    width == 0 && (width = jw)
                    height == 0 && (height = jh)
                end
            end

            is_full_size = if raw_w > 0 && raw_h > 0
                max(width, height) >= round(Int, 0.85 * max(raw_w, raw_h))
            else
                max(width, height) >= 2000
            end

            push!(previews, EmbeddedPreview(
                node.path,
                node.role,
                width,
                height,
                offset,
                Int64(length(bytes)),
                compression,
                photometric,
                is_full_size,
                is_jpeg,
                bytes,
            ))
        end
    end

    return previews
end
