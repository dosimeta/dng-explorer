# C2PA (Coalition for Content Provenance and Authenticity) Content Credentials Parser & Verifier
# Decodes ISO 19566-5 JUMBF Manifest Stores embedded in DNG/TIFF tag 0xCD41 (52545),
# decodes RFC 8949 CBOR assertions/claims/COSE_Sign1 signatures, parses DER X.509 certificates,
# and performs local cryptographic verification (SHA-256/384/512 file data hash with exclusions,
# per-assertion hashes, ECDSA/RSA-PSS COSE_Sign1 signature, and X.509 certificate chain).

const _C2PA_TAG_ID = 0xcd41

# Known JUMBF Type UUID prefixes (first 4 bytes) -> readable labels
const _JUMBF_UUID_NAMES = Dict{String, String}(
    "c2pa" => "C2PA Manifest Store",
    "c2ma" => "C2PA Manifest",
    "c2as" => "C2PA Assertion Store",
    "c2cl" => "C2PA Claim",
    "c2cs" => "C2PA Signature (COSE_Sign1)",
    "c2sh" => "C2PA Standard Manifest",
    "c2um" => "C2PA Update Manifest",
    "cbor" => "CBOR Content",
    "json" => "JSON Content",
    "cods" => "Codestream",
    "xml " => "XML Content",
)

# Known COSE algorithm IDs (RFC 8152 / C2PA spec)
const _COSE_ALG_NAMES = Dict{Int, String}(
    -7  => "ES256 (ECDSA P-256 + SHA-256)",
    -35 => "ES384 (ECDSA P-384 + SHA-384)",
    -36 => "ES512 (ECDSA P-521 + SHA-512)",
    -37 => "PS256 (RSA-PSS + SHA-256)",
    -38 => "PS384 (RSA-PSS + SHA-384)",
    -39 => "PS512 (RSA-PSS + SHA-512)",
    -8  => "EdDSA",
)

# X.509 Distinguished Name OIDs -> short attribute names
const _X509_OID_NAMES = Dict{String, String}(
    "2.5.4.3"  => "CN",
    "2.5.4.5"  => "serialNumber",
    "2.5.4.6"  => "C",
    "2.5.4.7"  => "L",
    "2.5.4.8"  => "ST",
    "2.5.4.9"  => "street",
    "2.5.4.10" => "O",
    "2.5.4.11" => "OU",
    "2.5.4.17" => "postalCode",
    "1.2.840.113549.1.9.1" => "emailAddress",
)

const _PK_OID_NAMES = Dict{String, String}(
    "1.2.840.10045.2.1"    => "EC",
    "1.2.840.10045.3.1.7"  => "P-256 (prime256v1)",
    "1.3.132.0.34"         => "P-384 (secp384r1)",
    "1.3.132.0.35"         => "P-521 (secp521r1)",
    "1.2.840.113549.1.1.1" => "RSA",
    "1.3.101.112"          => "Ed25519",
)

struct _CborTag
    tag::UInt64
    value::Any
end

struct _JumbfBox
    btype::String
    file_offset::Int64
    size::Int64
    header_size::Int64
    payload::Vector{UInt8}
    raw::Vector{UInt8}
    uuid_hex::String
    uuid_name::String
    label::String
    children::Vector{_JumbfBox}
end

# ---------------------------------------------------------------------------
# Locate C2PA Tag in DngDocument
# ---------------------------------------------------------------------------
function _find_c2pa_tag(nodes::Vector{IfdNode})::Union{Tuple{IfdNode, TagEntry}, Nothing}
    for n in nodes
        t = get_tag(n, _C2PA_TAG_ID)
        if t !== nothing && t.byte_length >= 16
            return (n, t)
        end
        sub = _find_c2pa_tag(n.children)
        sub !== nothing && return sub
    end
    return nothing
end

"""
    has_c2pa(doc::DngDocument) -> Bool

Return `true` when the DNG document contains a C2PA Content Credentials JUMBF manifest
store in TIFF tag `0xCD41` (52545).
"""
has_c2pa(doc::DngDocument)::Bool = _find_c2pa_tag(doc.ifds) !== nothing

function _read_c2pa_bytes(doc::DngDocument)::Union{Tuple{Vector{UInt8}, Int64, Int64, String}, Nothing}
    found = _find_c2pa_tag(doc.ifds)
    found === nothing && return nothing
    node, tag = found
    off = tag.value_offset
    len = tag.byte_length
    (off >= 0 && len >= 16 && off + len <= doc.file_size) || return nothing
    buf = open(doc.path, "r") do io
        seek(io, off)
        read(io, len)
    end
    length(buf) == len || return nothing
    return (buf, off, len, node.path)
end

# ---------------------------------------------------------------------------
# JUMBF Box Parser (ISO/IEC 19566-5 / ISO BMFF)
# ---------------------------------------------------------------------------
@inline function _be_u32(buf::AbstractVector{UInt8}, pos::Int)::UInt32
    @inbounds return (UInt32(buf[pos]) << 24) |
                     (UInt32(buf[pos + 1]) << 16) |
                     (UInt32(buf[pos + 2]) << 8) |
                     UInt32(buf[pos + 3])
end

@inline function _be_u64(buf::AbstractVector{UInt8}, pos::Int)::UInt64
    return (UInt64(_be_u32(buf, pos)) << 32) | UInt64(_be_u32(buf, pos + 4))
end

function _parse_jumbf_boxes(buf::AbstractVector{UInt8}, base_offset::Int64)::Vector{_JumbfBox}
    boxes = _JumbfBox[]
    pos = 1
    n = length(buf)
    while pos + 7 <= n
        sz32 = _be_u32(buf, pos)
        btype = String(UInt8[buf[pos + 4], buf[pos + 5], buf[pos + 6], buf[pos + 7]])
        hdr_len = Int64(8)
        box_sz = Int64(sz32)
        if sz32 == 1
            pos + 15 <= n || break
            box_sz = Int64(_be_u64(buf, pos + 8))
            hdr_len = Int64(16)
        elseif sz32 == 0
            box_sz = Int64(n - pos + 1)
        end
        if box_sz < hdr_len || pos + box_sz - 1 > n
            break
        end

        raw_slice = Vector{UInt8}(@view buf[pos:(pos + box_sz - 1)])
        pl_start = pos + hdr_len
        pl_end = pos + box_sz - 1
        payload = pl_start <= pl_end ? Vector{UInt8}(@view buf[pl_start:pl_end]) : UInt8[]
        file_off = base_offset + Int64(pos - 1)

        uuid_hex = ""
        uuid_name = ""
        label = ""
        children = _JumbfBox[]

        if btype == "jumb"
            children = _parse_jumbf_boxes(payload, file_off + hdr_len)
        elseif btype == "jumd" && length(payload) >= 17
            uuid_bytes = @view payload[1:16]
            uuid_hex = bytes2hex(uuid_bytes)
            if uuid_hex == "40cb0c32bb8a489da70b2ad6f47f4369"
                uuid_name = "Embedded File"
            else
                pfx = String(UInt8[uuid_bytes[1], uuid_bytes[2], uuid_bytes[3], uuid_bytes[4]])
                uuid_name = get(_JUMBF_UUID_NAMES, pfx, pfx)
            end
            toggles = payload[17]
            if (toggles & 0x02) != 0 && length(payload) >= 18
                nul = findnext(==(0x00), payload, 18)
                if nul !== nothing
                    label = String(payload[18:(nul - 1)])
                else
                    label = String(payload[18:end])
                end
            end
        end

        push!(boxes, _JumbfBox(btype, file_off, box_sz, hdr_len, payload, raw_slice, uuid_hex, uuid_name, label, children))
        pos += Int(box_sz)
    end
    return boxes
end

function _superbox_label(box::_JumbfBox)::String
    if box.btype == "jumb" && !isempty(box.children) && box.children[1].btype == "jumd"
        return box.children[1].label
    end
    return box.label
end

function _superbox_uuid_name(box::_JumbfBox)::String
    if box.btype == "jumb" && !isempty(box.children) && box.children[1].btype == "jumd"
        return box.children[1].uuid_name
    end
    return box.uuid_name
end

function _superbox_uuid_hex(box::_JumbfBox)::String
    if box.btype == "jumb" && !isempty(box.children) && box.children[1].btype == "jumd"
        return box.children[1].uuid_hex
    end
    return box.uuid_hex
end

function _find_superbox_by_label(boxes::Vector{_JumbfBox}, target::AbstractString)::Union{_JumbfBox, Nothing}
    for b in boxes
        if b.btype == "jumb"
            if _superbox_label(b) == target
                return b
            end
            r = _find_superbox_by_label(b.children, target)
            r !== nothing && return r
        end
    end
    return nothing
end

function _find_superboxes_by_uuid_prefix(boxes::Vector{_JumbfBox}, pfx_hex::AbstractString, out::_JumbfBox_vec=Vector{_JumbfBox}()) where {_JumbfBox_vec}
    for b in boxes
        if b.btype == "jumb"
            if startswith(_superbox_uuid_hex(b), pfx_hex)
                push!(out, b)
            end
            _find_superboxes_by_uuid_prefix(b.children, pfx_hex, out)
        end
    end
    return out
end

function _serialize_jumbf_box(b::_JumbfBox)::Dict{String, Any}
    return Dict{String, Any}(
        "type" => b.btype,
        "offset" => b.file_offset,
        "size" => b.size,
        "header_size" => b.header_size,
        "label" => b.btype == "jumb" ? _superbox_label(b) : b.label,
        "uuid_name" => b.btype == "jumb" ? _superbox_uuid_name(b) : b.uuid_name,
        "uuid_hex" => b.btype == "jumb" ? _superbox_uuid_hex(b) : b.uuid_hex,
        "children" => [_serialize_jumbf_box(ch) for ch in b.children],
    )
end

# ---------------------------------------------------------------------------
# Minimal RFC 8949 CBOR Decoder & Encoder
# ---------------------------------------------------------------------------
function _cbor_read_uint(buf::AbstractVector{UInt8}, ai::UInt8, pos::Int)::Tuple{UInt64, Int}
    if ai < 24
        return (UInt64(ai), pos)
    elseif ai == 24
        return (UInt64(buf[pos]), pos + 1)
    elseif ai == 25
        v = (UInt64(buf[pos]) << 8) | UInt64(buf[pos + 1])
        return (v, pos + 2)
    elseif ai == 26
        return (UInt64(_be_u32(buf, pos)), pos + 4)
    elseif ai == 27
        return (_be_u64(buf, pos), pos + 8)
    else
        error("Unsupported CBOR additional info: $(ai)")
    end
end

function _cbor_decode(buf::AbstractVector{UInt8}, pos::Int=1)::Tuple{Any, Int}
    pos <= length(buf) || error("Unexpected end of CBOR buffer")
    initial = buf[pos]
    mt = initial >> 5
    ai = initial & 0x1f
    p = pos + 1

    if mt == 0 # unsigned int
        v, p = _cbor_read_uint(buf, ai, p)
        return (v <= typemax(Int64) ? Int64(v) : v, p)
    elseif mt == 1 # negative int
        v, p = _cbor_read_uint(buf, ai, p)
        return (Int64(-1) - Int64(v), p)
    elseif mt == 2 # byte string
        if ai == 31
            chunks = UInt8[]
            while p <= length(buf) && buf[p] != 0xff
                ch, p = _cbor_decode(buf, p)
                ch isa Vector{UInt8} && append!(chunks, ch)
            end
            return (chunks, min(p + 1, length(buf) + 1))
        end
        n, p = _cbor_read_uint(buf, ai, p)
        ni = Int(n)
        return (Vector{UInt8}(@view buf[p:(p + ni - 1)]), p + ni)
    elseif mt == 3 # text string
        if ai == 31
            io = IOBuffer()
            while p <= length(buf) && buf[p] != 0xff
                ch, p = _cbor_decode(buf, p)
                print(io, ch)
            end
            return (String(take!(io)), min(p + 1, length(buf) + 1))
        end
        n, p = _cbor_read_uint(buf, ai, p)
        ni = Int(n)
        return (String(@view buf[p:(p + ni - 1)]), p + ni)
    elseif mt == 4 # array
        arr = Any[]
        if ai == 31
            while p <= length(buf) && buf[p] != 0xff
                v, p = _cbor_decode(buf, p)
                push!(arr, v)
            end
            return (arr, min(p + 1, length(buf) + 1))
        end
        n, p = _cbor_read_uint(buf, ai, p)
        sizehint!(arr, Int(n))
        for _ in 1:Int(n)
            v, p = _cbor_decode(buf, p)
            push!(arr, v)
        end
        return (arr, p)
    elseif mt == 5 # map
        d = Dict{Any, Any}()
        if ai == 31
            while p <= length(buf) && buf[p] != 0xff
                k, p = _cbor_decode(buf, p)
                v, p = _cbor_decode(buf, p)
                d[k] = v
            end
            return (d, min(p + 1, length(buf) + 1))
        end
        n, p = _cbor_read_uint(buf, ai, p)
        for _ in 1:Int(n)
            k, p = _cbor_decode(buf, p)
            v, p = _cbor_decode(buf, p)
            d[k] = v
        end
        return (d, p)
    elseif mt == 6 # tag
        tag, p = _cbor_read_uint(buf, ai, p)
        v, p = _cbor_decode(buf, p)
        return (_CborTag(tag, v), p)
    else # mt == 7: simple / float
        if ai == 20
            return (false, p)
        elseif ai == 21
            return (true, p)
        elseif ai == 22 || ai == 23
            return (nothing, p)
        elseif ai == 25 # float16
            bits = (UInt16(buf[p]) << 8) | UInt16(buf[p + 1])
            return (Float64(reinterpret(Float16, bits)), p + 2)
        elseif ai == 26 # float32
            bits = _be_u32(buf, p)
            return (Float64(reinterpret(Float32, bits)), p + 4)
        elseif ai == 27 # float64
            bits = _be_u64(buf, p)
            return (reinterpret(Float64, bits), p + 8)
        elseif ai == 24
            return (Int(buf[p]), p + 1)
        else
            return (Int(ai), p)
        end
    end
end

function _cbor_write_head!(io::IOBuffer, mt::UInt8, n::UInt64)
    pfx = mt << 5
    if n < 24
        write(io, UInt8(pfx | UInt8(n)))
    elseif n <= 0xff
        write(io, UInt8(pfx | 24), UInt8(n))
    elseif n <= 0xffff
        write(io, UInt8(pfx | 25), hton(UInt16(n)))
    elseif n <= 0xffffffff
        write(io, UInt8(pfx | 26), hton(UInt32(n)))
    else
        write(io, UInt8(pfx | 27), hton(UInt64(n)))
    end
end

function _cbor_encode_sig_structure(protected_hdr::Vector{UInt8}, payload::Vector{UInt8})::Vector{UInt8}
    # RFC 8152 Sig_structure = ["Signature1", body_protected, external_aad (b""), payload]
    io = IOBuffer()
    _cbor_write_head!(io, 0x04, UInt64(4))
    ctx = codeunits("Signature1")
    _cbor_write_head!(io, 0x03, UInt64(length(ctx)))
    write(io, ctx)
    _cbor_write_head!(io, 0x02, UInt64(length(protected_hdr)))
    write(io, protected_hdr)
    _cbor_write_head!(io, 0x02, UInt64(0)) # empty external_aad
    _cbor_write_head!(io, 0x02, UInt64(length(payload)))
    write(io, payload)
    return take!(io)
end

function _cbor_to_jsonable(v)
    if v isa Vector{UInt8}
        return length(v) <= 64 ? "0x" * bytes2hex(v) : "<$(length(v)) bytes: 0x$(bytes2hex(@view v[1:16]))…>"
    elseif v isa AbstractDict
        out = Dict{String, Any}()
        for (k, val) in v
            out[string(k)] = _cbor_to_jsonable(val)
        end
        return out
    elseif v isa AbstractVector
        return [_cbor_to_jsonable(x) for x in v]
    elseif v isa _CborTag
        return Dict{String, Any}("_cbor_tag" => Int(v.tag), "value" => _cbor_to_jsonable(v.value))
    else
        return v
    end
end

# ---------------------------------------------------------------------------
# Pure-Julia ASN.1 DER / X.509 Certificate Metadata Parser
# ---------------------------------------------------------------------------
struct _Asn1Node
    tag::UInt8
    content::SubArray{UInt8, 1, Vector{UInt8}, Tuple{UnitRange{Int}}, true}
    next_pos::Int
end

function _asn1_read(buf::Vector{UInt8}, pos::Int, limit::Int=length(buf))::_Asn1Node
    pos <= limit || error("ASN.1 truncated")
    tag = buf[pos]
    p = pos + 1
    p <= limit || error("ASN.1 length truncated")
    len_b = buf[p]
    p += 1
    len = if (len_b & 0x80) == 0
        Int(len_b)
    else
        nbytes = Int(len_b & 0x7f)
        (nbytes >= 1 && nbytes <= 4 && p + nbytes - 1 <= limit) || error("Invalid ASN.1 length")
        l = 0
        for i in 0:(nbytes - 1)
            l = (l << 8) | Int(buf[p + i])
        end
        p += nbytes
        l
    end
    (p + len - 1 <= limit) || error("ASN.1 value exceeds bounds")
    return _Asn1Node(tag, @view(buf[p:(p + len - 1)]), p + len)
end

function _asn1_children(buf::Vector{UInt8}, start_pos::Int, end_pos::Int)::Vector{_Asn1Node}
    nodes = _Asn1Node[]
    p = start_pos
    while p <= end_pos
        nd = _asn1_read(buf, p, end_pos)
        push!(nodes, nd)
        p = nd.next_pos
    end
    return nodes
end

function _asn1_decode_oid(bytes::AbstractVector{UInt8})::String
    isempty(bytes) && return ""
    first_b = Int(bytes[1])
    parts = Int[div(first_b, 40), mod(first_b, 40)]
    val = 0
    for i in 2:length(bytes)
        b = Int(bytes[i])
        val = (val << 7) | (b & 0x7f)
        if (b & 0x80) == 0
            push!(parts, val)
            val = 0
        end
    end
    return join(parts, ".")
end

function _asn1_parse_name(buf::Vector{UInt8}, node::_Asn1Node)::Tuple{String, Dict{String, String}}
    r0 = first(parentindices(node.content)[1])
    r1 = last(parentindices(node.content)[1])
    attrs = Dict{String, String}()
    parts = String[]
    for rdn in _asn1_children(buf, r0, r1)
        s0 = first(parentindices(rdn.content)[1])
        s1 = last(parentindices(rdn.content)[1])
        for atv in _asn1_children(buf, s0, s1)
            a0 = first(parentindices(atv.content)[1])
            a1 = last(parentindices(atv.content)[1])
            kids = _asn1_children(buf, a0, a1)
            length(kids) >= 2 || continue
            oid = _asn1_decode_oid(kids[1].content)
            key = get(_X509_OID_NAMES, oid, oid)
            val = String(copy(kids[2].content))
            attrs[key] = val
            push!(parts, "$(key)=$(val)")
        end
    end
    return (join(parts, ", "), attrs)
end

function _asn1_parse_time(node::_Asn1Node)::String
    s = String(copy(node.content))
    if node.tag == 0x17 && length(s) >= 12 # UTCTime YYMMDDHHMMSSZ
        yy = parse(Int, s[1:2])
        yyyy = yy >= 50 ? 1900 + yy : 2000 + yy
        return @sprintf("%04d-%s-%sT%s:%s:%sZ", yyyy, s[3:4], s[5:6], s[7:8], s[9:10], s[11:12])
    elseif node.tag == 0x18 && length(s) >= 14 # GeneralizedTime YYYYMMDDHHMMSSZ
        return @sprintf("%s-%s-%sT%s:%s:%sZ", s[1:4], s[5:6], s[7:8], s[9:10], s[11:12], s[13:14])
    end
    return s
end

function _parse_x509_der_info(der::Vector{UInt8})::Dict{String, Any}
    fp = bytes2hex(SHA.sha256(der))
    info = Dict{String, Any}(
        "size_bytes" => length(der),
        "sha256_fingerprint" => fp,
        "subject" => "",
        "subject_fields" => Dict{String, String}(),
        "issuer" => "",
        "issuer_fields" => Dict{String, String}(),
        "serial_hex" => "",
        "not_before" => "",
        "not_after" => "",
        "key_algorithm" => "Unknown",
    )
    try
        cert = _asn1_read(der, 1, length(der))
        c0 = first(parentindices(cert.content)[1])
        c1 = last(parentindices(cert.content)[1])
        cert_kids = _asn1_children(der, c0, c1)
        isempty(cert_kids) && return info
        tbs = cert_kids[1]
        t0 = first(parentindices(tbs.content)[1])
        t1 = last(parentindices(tbs.content)[1])
        tbs_kids = _asn1_children(der, t0, t1)

        idx = 1
        # Optional [0] version tag (0xa0)
        if idx <= length(tbs_kids) && tbs_kids[idx].tag == 0xa0
            idx += 1
        end
        # serialNumber
        if idx <= length(tbs_kids)
            info["serial_hex"] = uppercase(bytes2hex(tbs_kids[idx].content))
            idx += 1
        end
        # signature AlgorithmIdentifier
        idx += 1
        # issuer
        if idx <= length(tbs_kids)
            iss_str, iss_map = _asn1_parse_name(der, tbs_kids[idx])
            info["issuer"] = iss_str
            info["issuer_fields"] = iss_map
            idx += 1
        end
        # validity (SEQUENCE { notBefore, notAfter })
        if idx <= length(tbs_kids)
            v0 = first(parentindices(tbs_kids[idx].content)[1])
            v1 = last(parentindices(tbs_kids[idx].content)[1])
            vkids = _asn1_children(der, v0, v1)
            length(vkids) >= 2 && (info["not_before"] = _asn1_parse_time(vkids[1]); info["not_after"] = _asn1_parse_time(vkids[2]))
            idx += 1
        end
        # subject
        if idx <= length(tbs_kids)
            sub_str, sub_map = _asn1_parse_name(der, tbs_kids[idx])
            info["subject"] = sub_str
            info["subject_fields"] = sub_map
            idx += 1
        end
        # subjectPublicKeyInfo
        if idx <= length(tbs_kids)
            p0 = first(parentindices(tbs_kids[idx].content)[1])
            p1 = last(parentindices(tbs_kids[idx].content)[1])
            pkids = _asn1_children(der, p0, p1)
            if !isempty(pkids)
                a0 = first(parentindices(pkids[1].content)[1])
                a1 = last(parentindices(pkids[1].content)[1])
                akids = _asn1_children(der, a0, a1)
                oids = [_asn1_decode_oid(k.content) for k in akids if k.tag == 0x06]
                names = [get(_PK_OID_NAMES, o, o) for o in oids]
                !isempty(names) && (info["key_algorithm"] = join(names, " / "))
            end
        end
    catch
        # Preserve fingerprint and size even on unexpected DER quirks
    end
    return info
end

# ---------------------------------------------------------------------------
# OpenSSL_jll (libcrypto) Cryptographic Verification (COSE_Sign1 + X.509 Chain)
# ---------------------------------------------------------------------------
function _asn1_der_int(bytes::AbstractVector{UInt8})::Vector{UInt8}
    i = 1
    while i < length(bytes) && bytes[i] == 0x00
        i += 1
    end
    trimmed = Vector{UInt8}(@view bytes[i:end])
    if (trimmed[1] & 0x80) != 0
        pushfirst!(trimmed, 0x00)
    end
    return vcat(UInt8[0x02, UInt8(length(trimmed))], trimmed)
end

function _ecdsa_raw_rs_to_der(sig_rs::Vector{UInt8})::Vector{UInt8}
    half = length(sig_rs) ÷ 2
    r_der = _asn1_der_int(@view sig_rs[1:half])
    s_der = _asn1_der_int(@view sig_rs[(half + 1):end])
    body = vcat(r_der, s_der)
    if length(body) < 128
        return vcat(UInt8[0x30, UInt8(length(body))], body)
    else
        return vcat(UInt8[0x30, 0x81, UInt8(length(body))], body)
    end
end

function _openssl_parse_x509(der::Vector{UInt8})::Ptr{Cvoid}
    ptr_ref = Ref{Ptr{UInt8}}(pointer(der))
    GC.@preserve der begin
        return ccall(
            (:d2i_X509, OpenSSL_jll.libcrypto),
            Ptr{Cvoid},
            (Ptr{Ptr{Cvoid}}, Ref{Ptr{UInt8}}, Clong),
            C_NULL, ptr_ref, Clong(length(der)),
        )
    end
end

function _verify_cose_signature_openssl(
    alg_id::Int,
    leaf_der::Vector{UInt8},
    sig_struct::Vector{UInt8},
    sig_raw::Vector{UInt8},
)::Tuple{Bool, String}
    x509 = _openssl_parse_x509(leaf_der)
    x509 == C_NULL && return (false, "Failed to parse leaf X.509 certificate")
    ctx = C_NULL
    try
        pkey = ccall((:X509_get0_pubkey, OpenSSL_jll.libcrypto), Ptr{Cvoid}, (Ptr{Cvoid},), x509)
        pkey == C_NULL && return (false, "Failed to extract public key from leaf certificate")

        md = if alg_id in (-7, -37)
            ccall((:EVP_sha256, OpenSSL_jll.libcrypto), Ptr{Cvoid}, ())
        elseif alg_id in (-35, -38)
            ccall((:EVP_sha384, OpenSSL_jll.libcrypto), Ptr{Cvoid}, ())
        elseif alg_id in (-36, -39)
            ccall((:EVP_sha512, OpenSSL_jll.libcrypto), Ptr{Cvoid}, ())
        else
            return (false, "Unsupported COSE algorithm id: $(alg_id)")
        end

        sig_bytes = if alg_id in (-7, -35, -36)
            (length(sig_raw) >= 64 && iseven(length(sig_raw))) || return (false, "Invalid ECDSA signature length: $(length(sig_raw))")
            _ecdsa_raw_rs_to_der(sig_raw)
        else
            sig_raw
        end

        ctx = ccall((:EVP_MD_CTX_new, OpenSSL_jll.libcrypto), Ptr{Cvoid}, ())
        ctx == C_NULL && return (false, "EVP_MD_CTX_new failed")
        pctx_ref = Ref{Ptr{Cvoid}}(C_NULL)

        rc_init = ccall(
            (:EVP_DigestVerifyInit, OpenSSL_jll.libcrypto),
            Cint,
            (Ptr{Cvoid}, Ref{Ptr{Cvoid}}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
            ctx, pctx_ref, md, C_NULL, pkey,
        )
        rc_init == 1 || return (false, "EVP_DigestVerifyInit failed (rc=$(rc_init))")

        # Configure RSA-PSS padding when PS256 / PS384 / PS512
        if alg_id in (-37, -38, -39) && pctx_ref[] != C_NULL
            # RSA_PKCS1_PSS_PADDING = 6, RSA_PSS_SALTLEN_DIGEST = -1
            ccall((:EVP_PKEY_CTX_set_rsa_padding, OpenSSL_jll.libcrypto), Cint, (Ptr{Cvoid}, Cint), pctx_ref[], Cint(6))
            ccall((:EVP_PKEY_CTX_set_rsa_pss_saltlen, OpenSSL_jll.libcrypto), Cint, (Ptr{Cvoid}, Cint), pctx_ref[], Cint(-1))
        end

        rc_ver = GC.@preserve sig_bytes sig_struct begin
            ccall(
                (:EVP_DigestVerify, OpenSSL_jll.libcrypto),
                Cint,
                (Ptr{Cvoid}, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t),
                ctx, pointer(sig_bytes), Csize_t(length(sig_bytes)), pointer(sig_struct), Csize_t(length(sig_struct)),
            )
        end
        if rc_ver == 1
            return (true, "Verified OK")
        else
            return (false, "Signature mismatch (rc=$(rc_ver))")
        end
    finally
        ctx != C_NULL && ccall((:EVP_MD_CTX_free, OpenSSL_jll.libcrypto), Cvoid, (Ptr{Cvoid},), ctx)
        ccall((:X509_free, OpenSSL_jll.libcrypto), Cvoid, (Ptr{Cvoid},), x509)
    end
end

function _verify_cert_chain_openssl(ders::Vector{Vector{UInt8}})::Tuple{Bool, String}
    length(ders) < 2 && return (length(ders) == 1, length(ders) == 1 ? "Single leaf certificate (no intermediate embedded)" : "No certificates embedded")
    for i in 1:(length(ders) - 1)
        child = _openssl_parse_x509(ders[i])
        parent = _openssl_parse_x509(ders[i + 1])
        try
            (child == C_NULL || parent == C_NULL) && return (false, "Failed to parse certificate $(i) or $(i + 1)")
            ppkey = ccall((:X509_get0_pubkey, OpenSSL_jll.libcrypto), Ptr{Cvoid}, (Ptr{Cvoid},), parent)
            ppkey == C_NULL && return (false, "Failed to extract issuer public key for certificate $(i + 1)")
            rc = ccall((:X509_verify, OpenSSL_jll.libcrypto), Cint, (Ptr{Cvoid}, Ptr{Cvoid}), child, ppkey)
            rc == 1 || return (false, "Certificate $(i) signature by certificate $(i + 1) failed (rc=$(rc))")
        finally
            child != C_NULL && ccall((:X509_free, OpenSSL_jll.libcrypto), Cvoid, (Ptr{Cvoid},), child)
            parent != C_NULL && ccall((:X509_free, OpenSSL_jll.libcrypto), Cvoid, (Ptr{Cvoid},), parent)
        end
    end
    return (true, "$(length(ders))-certificate chain cryptographically linked")
end

# ---------------------------------------------------------------------------
# Streaming File Hash Verification with Byte Exclusions
# ---------------------------------------------------------------------------
function _new_hash_ctx(alg::AbstractString)
    a = lowercase(strip(String(alg)))
    if a == "sha256" || a == "sha-256"
        return SHA.SHA256_CTX()
    elseif a == "sha384" || a == "sha-384"
        return SHA.SHA384_CTX()
    elseif a == "sha512" || a == "sha-512"
        return SHA.SHA512_CTX()
    else
        return nothing
    end
end

function _hash_bytes(alg::AbstractString, data::AbstractVector{UInt8})::Union{Vector{UInt8}, Nothing}
    ctx = _new_hash_ctx(alg)
    ctx === nothing && return nothing
    SHA.update!(ctx, data)
    return SHA.digest!(ctx)
end

function _compute_file_hash_excluding(
    path::AbstractString,
    file_size::Int64,
    alg::AbstractString,
    exclusions::Vector{Tuple{Int64, Int64}},
)::Union{Vector{UInt8}, Nothing}
    ctx = _new_hash_ctx(alg)
    ctx === nothing && return nothing

    # Sort and merge exclusion intervals [start, end)
    sorted = sort(exclusions; by=first)
    merged = Tuple{Int64, Int64}[]
    for (s, e) in sorted
        cs = clamp(s, Int64(0), file_size)
        ce = clamp(e, cs, file_size)
        if isempty(merged) || cs > merged[end][2]
            push!(merged, (cs, ce))
        else
            merged[end] = (merged[end][1], max(merged[end][2], ce))
        end
    end

    chunk_buf = Vector{UInt8}(undef, 1024 * 1024)
    open(path, "r") do io
        cur = Int64(0)
        for (ex_s, ex_e) in merged
            if ex_s > cur
                seek(io, cur)
                rem = ex_s - cur
                while rem > 0
                    n = Int(min(rem, Int64(length(chunk_buf))))
                    nb = readbytes!(io, chunk_buf, n)
                    nb == 0 && break
                    SHA.update!(ctx, @view chunk_buf[1:nb])
                    rem -= nb
                end
            end
            cur = max(cur, ex_e)
        end
        if cur < file_size
            seek(io, cur)
            rem = file_size - cur
            while rem > 0
                n = Int(min(rem, Int64(length(chunk_buf))))
                nb = readbytes!(io, chunk_buf, n)
                nb == 0 && break
                SHA.update!(ctx, @view chunk_buf[1:nb])
                rem -= nb
            end
        end
    end
    return SHA.digest!(ctx)
end

# ---------------------------------------------------------------------------
# Public API: extract_c2pa_thumbnail & extract_c2pa
# ---------------------------------------------------------------------------
function _extract_thumbnail_from_boxes(boxes::Vector{_JumbfBox})::Union{Tuple{Vector{UInt8}, String, String}, Nothing}
    for b in boxes
        if b.btype == "jumb"
            lbl = _superbox_label(b)
            if startswith(lbl, "c2pa.thumbnail.")
                mime = occursin("png", lowercase(lbl)) ? "image/png" : "image/jpeg"
                for ch in b.children
                    if ch.btype == "bfdb" && length(ch.payload) >= 2
                        # bfdb: 1-byte toggles + null-terminated media type
                        nul = findnext(==(0x00), ch.payload, 2)
                        if nul !== nothing && nul > 2
                            m = String(ch.payload[2:(nul - 1)])
                            !isempty(m) && (mime = m)
                        end
                    elseif ch.btype == "bidb" && !isempty(ch.payload)
                        return (ch.payload, mime, lbl)
                    end
                end
            end
            sub = _extract_thumbnail_from_boxes(b.children)
            sub !== nothing && return sub
        end
    end
    return nothing
end

"""
    extract_c2pa_thumbnail(doc::DngDocument) -> Union{Tuple{Vector{UInt8}, String}, Nothing}

Extracts the C2PA signed claim thumbnail (`c2pa.thumbnail.claim.jpeg` / `.png`) bytes
and MIME type directly from the embedded JUMBF store, or `nothing` if absent.
"""
function extract_c2pa_thumbnail(doc::DngDocument)::Union{Tuple{Vector{UInt8}, String}, Nothing}
    raw_info = _read_c2pa_bytes(doc)
    raw_info === nothing && return nothing
    buf, off, _, _ = raw_info
    boxes = _parse_jumbf_boxes(buf, off)
    res = _extract_thumbnail_from_boxes(boxes)
    res === nothing && return nothing
    return (res[1], res[2])
end

"""
    extract_c2pa(doc::DngDocument; verify::Bool=true) -> Dict{String, Any}

Parses and optionally cryptographically verifies the C2PA Content Credentials JUMBF
manifest store embedded in `doc` (TIFF tag `0xCD41`). Returns a JSON-ready dictionary
with `present => false` when the file has no C2PA metadata.
"""
function extract_c2pa(doc::DngDocument; verify::Bool=true)::Dict{String, Any}
    t0 = time_ns()
    raw_info = _read_c2pa_bytes(doc)
    if raw_info === nothing
        return Dict{String, Any}(
            "present" => false,
            "ifd_path" => nothing,
            "offset" => 0,
            "byte_length" => 0,
            "parse_ms" => round((time_ns() - t0) / 1.0e6, digits=2),
        )
    end

    buf, base_off, byte_len, ifd_path = raw_info
    boxes = _parse_jumbf_boxes(buf, base_off)

    # Locate active manifest (last c2ma superbox in the store per C2PA spec)
    c2ma_hex = bytes2hex(codeunits("c2ma"))
    manifests = _find_superboxes_by_uuid_prefix(boxes, c2ma_hex)
    active_manifest = isempty(manifests) ? nothing : manifests[end]
    manifest_label = active_manifest === nothing ? "" : _superbox_label(active_manifest)

    # Parse c2pa.claim
    claim_box = active_manifest === nothing ? _find_superbox_by_label(boxes, "c2pa.claim") : _find_superbox_by_label(active_manifest.children, "c2pa.claim")
    claim_cbor_bytes = UInt8[]
    claim_dict = Dict{String, Any}()
    claim_raw_map = Dict{Any, Any}()
    claim_alg = "sha256"

    if claim_box !== nothing
        for ch in claim_box.children
            if ch.btype == "cbor"
                claim_cbor_bytes = ch.payload
                val, _ = _cbor_decode(claim_cbor_bytes)
                if val isa AbstractDict
                    claim_raw_map = val
                    claim_dict = _cbor_to_jsonable(val)
                    claim_alg = string(get(val, "alg", "sha256"))
                end
                break
            end
        end
    end

    # Parse assertions under c2pa.assertions
    as_store = active_manifest === nothing ? _find_superbox_by_label(boxes, "c2pa.assertions") : _find_superbox_by_label(active_manifest.children, "c2pa.assertions")
    assertion_boxes = Dict{String, _JumbfBox}()
    if as_store !== nothing
        for ch in as_store.children
            ch.btype == "jumb" || continue
            lbl = _superbox_label(ch)
            !isempty(lbl) && (assertion_boxes[lbl] = ch)
        end
    end

    # Build expected assertion hash lookup from c2pa.claim
    claim_assertions_raw = get(claim_raw_map, "assertions", Any[])
    expected_hashes = Dict{String, Tuple{Vector{UInt8}, String}}()
    if claim_assertions_raw isa AbstractVector
        for a in claim_assertions_raw
            a isa AbstractDict || continue
            url = string(get(a, "url", ""))
            lbl = occursin("/", url) ? String(split(url, "/")[end]) : url
            hbytes = get(a, "hash", nothing)
            a_alg = string(get(a, "alg", claim_alg))
            if hbytes isa Vector{UInt8}
                expected_hashes[lbl] = (hbytes, a_alg)
            end
        end
    end

    assertions_json = Vector{Dict{String, Any}}()
    assertions_verified_count = 0
    assertions_total_checked = 0

    data_hash_info = nothing
    creative_work = nothing
    signed_exif = nothing
    thumb_info = nothing

    for ch in (as_store === nothing ? _JumbfBox[] : as_store.children)
        ch.btype == "jumb" || continue
        lbl = _superbox_label(ch)
        uuid_name = _superbox_uuid_name(ch)

        content_type = "binary"
        decoded_data = nothing
        for sub in ch.children
            sub.btype == "jumd" && continue
            if sub.btype == "json"
                content_type = "json"
                try
                    decoded_data = JSON.parse(String(copy(sub.payload)))
                catch
                    decoded_data = String(copy(sub.payload))
                end
            elseif sub.btype == "cbor"
                content_type = "cbor"
                try
                    cval, _ = _cbor_decode(sub.payload)
                    decoded_data = _cbor_to_jsonable(cval)
                    if lbl == "c2pa.hash.data" && cval isa AbstractDict
                        excls = Vector{Dict{String, Any}}()
                        excl_tuples = Tuple{Int64, Int64}[]
                        raw_excls = get(cval, "exclusions", Any[])
                        if raw_excls isa AbstractVector
                            for ex in raw_excls
                                ex isa AbstractDict || continue
                                s = Int64(get(ex, "start", 0))
                                l = Int64(get(ex, "length", 0))
                                push!(excl_tuples, (s, s + l))
                                push!(excls, Dict{String, Any}(
                                    "start" => s,
                                    "length" => l,
                                    "end" => s + l,
                                    "matches_c2pa_tag" => (s == base_off && l == byte_len),
                                ))
                            end
                        end
                        hd_alg = string(get(cval, "alg", claim_alg))
                        hd_expected = get(cval, "hash", UInt8[])
                        hd_match = false
                        hd_computed_hex = ""
                        if verify && hd_expected isa Vector{UInt8} && !isempty(hd_expected)
                            comp = _compute_file_hash_excluding(doc.path, doc.file_size, hd_alg, excl_tuples)
                            if comp !== nothing
                                hd_computed_hex = bytes2hex(comp)
                                hd_match = (comp == hd_expected)
                            end
                        end
                        data_hash_info = Dict{String, Any}(
                            "alg" => hd_alg,
                            "name" => string(get(cval, "name", "")),
                            "expected_hex" => hd_expected isa Vector{UInt8} ? bytes2hex(hd_expected) : "",
                            "computed_hex" => hd_computed_hex,
                            "verified" => hd_match,
                            "exclusions" => excls,
                            "excluded_bytes_total" => sum(Int64(e["length"]) for e in excls; init=Int64(0)),
                        )
                    end
                catch e
                    decoded_data = Dict{String, Any}("error" => sprint(showerror, e))
                end
            elseif sub.btype == "bidb"
                content_type = "thumbnail"
                mime = occursin("png", lowercase(lbl)) ? "image/png" : "image/jpeg"
                for bf in ch.children
                    if bf.btype == "bfdb" && length(bf.payload) >= 2
                        nul = findnext(==(0x00), bf.payload, 2)
                        if nul !== nothing && nul > 2
                            m = String(bf.payload[2:(nul - 1)])
                            !isempty(m) && (mime = m)
                        end
                    end
                end
                thumb_info = Dict{String, Any}(
                    "label" => lbl,
                    "mime" => mime,
                    "byte_length" => length(sub.payload),
                    "offset" => sub.file_offset,
                )
                decoded_data = thumb_info
            end
        end

        if lbl == "stds.schema-org.CreativeWork"
            creative_work = decoded_data
        elseif lbl == "stds.exif"
            signed_exif = decoded_data
        end

        # Verify assertion hash against c2pa.claim
        hash_ok = nothing
        hash_alg_used = claim_alg
        expected_hex = ""
        if verify && haskey(expected_hashes, lbl)
            exp_bytes, a_alg = expected_hashes[lbl]
            hash_alg_used = a_alg
            expected_hex = bytes2hex(exp_bytes)
            assertions_total_checked += 1
            comp_super = _hash_bytes(a_alg, ch.payload)
            if comp_super == exp_bytes
                hash_ok = true
                assertions_verified_count += 1
            else
                # Fallback check for C2PA v2 content-box-only hashing
                content_bytes = UInt8[]
                for sub in ch.children
                    sub.btype == "jumd" && continue
                    append!(content_bytes, sub.payload)
                end
                comp_pl = _hash_bytes(a_alg, content_bytes)
                hash_ok = (comp_pl == exp_bytes)
                hash_ok && (assertions_verified_count += 1)
            end
        end

        push!(assertions_json, Dict{String, Any}(
            "label" => lbl,
            "uuid_name" => uuid_name,
            "content_type" => content_type,
            "offset" => ch.file_offset,
            "size" => ch.size,
            "hash_alg" => hash_alg_used,
            "expected_hash_hex" => expected_hex,
            "hash_verified" => hash_ok,
            "data" => decoded_data,
        ))
    end

    # Parse & verify c2pa.signature (COSE_Sign1) and X.509 certificate chain
    sig_box = active_manifest === nothing ? _find_superbox_by_label(boxes, "c2pa.signature") : _find_superbox_by_label(active_manifest.children, "c2pa.signature")
    sig_alg_id = 0
    sig_alg_name = "Unknown"
    sig_len = 0
    sig_verified = false
    sig_message = "No c2pa.signature box found"
    cert_chain_json = Vector{Dict{String, Any}}()
    chain_verified = false
    chain_message = "No X.509 certificates embedded"

    if sig_box !== nothing
        for ch in sig_box.children
            ch.btype == "cbor" || continue
            try
                cval, _ = _cbor_decode(ch.payload)
                cose = cval isa _CborTag ? cval.value : cval
                if cose isa AbstractVector && length(cose) >= 4
                    prot_bytes = cose[1] isa Vector{UInt8} ? cose[1] : UInt8[]
                    unprot = cose[2] isa AbstractDict ? cose[2] : Dict{Any, Any}()
                    sig_raw = cose[4] isa Vector{UInt8} ? cose[4] : UInt8[]
                    sig_len = length(sig_raw)

                    prot = isempty(prot_bytes) ? Dict{Any, Any}() : first(_cbor_decode(prot_bytes))
                    if prot isa AbstractDict
                        sig_alg_id = Int(get(prot, 1, 0))
                        sig_alg_name = get(_COSE_ALG_NAMES, sig_alg_id, "COSE alg $(sig_alg_id)")
                    end

                    x5_raw = get(prot isa AbstractDict ? prot : Dict(), 33, get(unprot, 33, nothing))
                    ders = Vector{Vector{UInt8}}()
                    if x5_raw isa Vector{UInt8}
                        push!(ders, x5_raw)
                    elseif x5_raw isa AbstractVector
                        for item in x5_raw
                            item isa Vector{UInt8} && push!(ders, item)
                        end
                    end

                    for (idx, der) in enumerate(ders)
                        ci = _parse_x509_der_info(der)
                        ci["index"] = idx - 1
                        ci["role"] = idx == 1 ? "Leaf (Signer)" : (idx == length(ders) ? "Intermediate / Issuing CA" : "Intermediate CA")
                        push!(cert_chain_json, ci)
                    end

                    if verify
                        if !isempty(ders) && !isempty(claim_cbor_bytes) && !isempty(sig_raw)
                            sig_struct = _cbor_encode_sig_structure(prot_bytes, claim_cbor_bytes)
                            sig_verified, sig_message = _verify_cose_signature_openssl(sig_alg_id, ders[1], sig_struct, sig_raw)
                        else
                            sig_message = "Incomplete COSE_Sign1 signature or missing leaf certificate"
                        end
                        chain_verified, chain_message = _verify_cert_chain_openssl(ders)
                    else
                        sig_message = "Verification skipped"
                        chain_message = "Verification skipped"
                    end
                end
            catch e
                sig_message = "COSE_Sign1 decode error: $(sprint(showerror, e))"
            end
            break
        end
    end

    all_assertions_ok = (assertions_total_checked > 0 && assertions_verified_count == assertions_total_checked)
    data_hash_ok = (data_hash_info !== nothing && Bool(data_hash_info["verified"]))
    overall_crypto_ok = verify && data_hash_ok && all_assertions_ok && sig_verified && chain_verified

    elapsed_ms = (time_ns() - t0) / 1.0e6

    return Dict{String, Any}(
        "present" => true,
        "ifd_path" => ifd_path,
        "tag_id" => "0xCD41",
        "offset" => base_off,
        "byte_length" => byte_len,
        "parse_ms" => round(elapsed_ms, digits=2),
        "manifest_count" => length(manifests),
        "active_manifest_label" => manifest_label,
        "claim" => Dict{String, Any}(
            "generator" => string(get(claim_dict, "claim_generator", "")),
            "generator_info" => get(claim_dict, "claim_generator_info", Any[]),
            "title" => string(get(claim_dict, "dc:title", "")),
            "format" => string(get(claim_dict, "dc:format", "")),
            "instance_id" => string(get(claim_dict, "instanceID", "")),
            "alg" => claim_alg,
            "assertion_count" => length(assertions_json),
            "offset" => claim_box === nothing ? 0 : claim_box.file_offset,
            "size" => claim_box === nothing ? 0 : claim_box.size,
        ),
        "signature" => Dict{String, Any}(
            "alg_id" => sig_alg_id,
            "alg_name" => sig_alg_name,
            "signature_bytes" => sig_len,
            "verified" => sig_verified,
            "message" => sig_message,
            "offset" => sig_box === nothing ? 0 : sig_box.file_offset,
            "size" => sig_box === nothing ? 0 : sig_box.size,
        ),
        "certificates" => cert_chain_json,
        "data_hash" => data_hash_info,
        "creative_work" => creative_work,
        "signed_exif" => signed_exif,
        "thumbnail" => thumb_info,
        "assertions" => assertions_json,
        "boxes" => [_serialize_jumbf_box(b) for b in boxes],
        "verification" => Dict{String, Any}(
            "verified_locally" => overall_crypto_ok,
            "data_hash_ok" => data_hash_ok,
            "assertions_ok" => all_assertions_ok,
            "assertions_verified" => assertions_verified_count,
            "assertions_total" => assertions_total_checked,
            "signature_ok" => sig_verified,
            "signature_message" => sig_message,
            "cert_chain_ok" => chain_verified,
            "cert_chain_message" => chain_message,
            "trust_anchor_status" => "offline_unverified",
            "trust_anchor_note" => "Local cryptographic checks (file hash, assertion hashes, COSE signature, and embedded X.509 chain) run offline without a C2PA Trust List root store.",
        ),
    )
end
