[← Docs Index](README.md) · [Tab 2: IFD & Tag Explorer →](02-ifd-and-tag-explorer.md)

# Tab 1 — Overview & Byte Map

**Tab 1 answers one question: "where does every byte of this DNG go?"** DngExplorer.jl parses the TIFF/DNG container by hand, claims every byte range it can attribute to something (header, directory, tag data, XMP, MakerNote, opcodes, previews, raw sensor data), and fills whatever is left with *Padding*. The result is a **100%-coverage, non-overlapping** map of the file from offset `0x00000000` to EOF, drawn as one proportional bar, plus a filterable table of every segment and a hex/ASCII viewer to look at the actual bytes. Photographers use it to see why a DNG is 80 MB instead of 40 MB (embedded full-size JPEG previews, for instance). Engineers use it to verify byte order, confirm where the raw strip lives, and chase parser or writer bugs down to individual bytes.

**Contents:** [UI anatomy](#ui-anatomy--controls) · [Interpreting the byte map](#how-to-interpret-the-visualizations--numbers) · [Practical examples](#practical-examples--diagnostic-tips)

![Tab 1 — Overview & Byte Map on Leica M EV1](images/01-overview-bytemap.png)
*Leica M EV1 (`L1000291.DNG`): summary cards, proportional byte-layout bar highlighting 18.26 MB of embedded previews alongside 50.56 MB of lossless-JPEG raw CFA data, segment table, and Hex + ASCII inspector jumped to the `SubIFD[1]` JPEG SOI (`ff d8 ff db`) at `0x00005C00`.*

---

## UI Anatomy & Controls

Tab 1 is the default tab. It is drawn from top to bottom as: summary cards → the Proportional Byte Layout card → (side by side) the Byte Segments table and the Hex + ASCII Inspector.

The persistent **top bar** (file dropdown, `Open Path…`, `↻` rescan, and the metadata pills: camera model · `W×H · CFA · bits` · byte order · file size) is shared by all tabs and described in the [Docs Index](README.md).

### 1. Summary cards (six cards)

| Card | Main value | Sub-line | Where it comes from |
|---|---|---|---|
| **Camera Model** | `UniqueCameraModel`, falling back to `Model` | `DNG v<version> · Raw IFD: <path>` | DNGVersion tag; `Raw IFD` is the IFD path that the parser selected as the primary raw image (e.g. `IFD0` or `IFD0/SubIFD[0]`) |
| **Sensor Dimensions** | `width × height` of the raw IFD | `<MP> MP · <bits>-bit · CFA <pattern>` | `ImageWidth`/`ImageLength`/`BitsPerSample` of the raw IFD (falls back to `ActiveArea` if absent); `CFA` is the 2×2 pattern read from `CFAPattern` in order top-left, top-right, bottom-left, bottom-right (`RGGB`, `BGGR`, …) |
| **Encoding & Endian** | `Big-Endian (MM)` or `Little-Endian (II)` | Raw compression (e.g. `Uncompressed (1)` or `JPEG / Lossless JPEG (7)`) | First two bytes of the file; `Compression` tag of the raw IFD |
| **Raw CFA Stream** | Size of all `Raw CFA` bytes | `% of <file size>` | Sum of `raw_data` spans |
| **Embedded Previews** | `<size> (<count>)` | `% of file` | Sum of `preview_data` spans and the number of preview/thumbnail IFDs |
| **Metadata & Extras** | Sum of header + IFD tables + tag data + XMP + MakerNote + opcodes | `XMP: Yes/No · MakerNote: Yes/No · Opcodes: <n>` | Everything that is neither raw, previews, nor padding |

> [!NOTE]
> The three size cards intentionally **do not** include `Padding`. Raw + Previews + Metadata + Padding = 100% of the file; the padding figure appears in the breakdown strip below the byte bar.

### 2. Proportional Byte Layout card

- **Legend row** (top right of the card) — one colored swatch per category *that is actually present* in this file.
- **Byte-layout bar** — a single horizontal bar; each segment's width is proportional to its byte length. Hovering shows a floating tooltip: **label**, `(N spans)` if several tiny spans were visually merged, hex offset, size and percentage of file. **Clicking a segment** selects it (highlighted in both the bar and the segment table) and loads the span into the Hex + ASCII Inspector.
- **Breakdown strip** — one chip per present category: swatch, label, size, and percentage of the file (two decimals).

Two display-only rules keep the bar usable. Neither changes the data:

1. **Minimum visible width** — any segment narrower than about 0.18% of the file is drawn at roughly that minimum width, so a 12-byte TIFF header is still clickable. A bar with many tiny spans therefore reads *slightly* wider than the true proportions.
2. **Visual merging** — if a file has more than 350 spans, adjacent tiny spans of the same category (each under 0.2% of the file, merged group under 1%) are fused into one block. The tooltip then shows `(N spans)`. The table below always lists the individual spans.

#### Category colors

| Category (legend label) | Color | What it contains |
|---|---|---|
| **TIFF Header** | `#e04f3e` red | The 8-byte file header: byte-order mark (`II`/`MM`), magic `42` (`0x002A`), and the offset of IFD0 |
| **IFD Tables** | `#f59e0b` amber | Each directory: 2-byte entry count + 12 bytes × entries + 4-byte next-IFD pointer. Values ≤ 4 bytes live *inside* these 12-byte entries |
| **Tag Data** | `#eab308` yellow | Out-of-line values (> 4 bytes) of ordinary tags — strings, matrices, `StripOffsets` arrays, LUTs, ICC profiles — plus image strips/tiles of IFDs that are neither raw nor preview |
| **XMP XML** | `#a78bfa` violet | The `XMLPacket` (tag 700 / `0x02BC`) payload |
| **MakerNote** | `#f472b6` pink | The `MakerNote` (`0x927C`) blob, e.g. Leica's `LEICA\0` block, treated as one opaque span |
| **Opcodes** | `#2dd4bf` teal | `OpcodeList1`, `OpcodeList2`, `OpcodeList3` binary blobs |
| **Previews** | `#38bdf8` sky blue | JPEG preview/thumbnail payloads (via `JPEGInterchangeFormat`, strips, or tiles) |
| **Raw CFA** | `#34d399` green | The sensor data strips/tiles of the primary raw IFD |
| **Padding** | `#4b5563` gray | Every byte not claimed by anything above |

### 3. Byte Segments table

Header: **Byte Segments** with a count badge (`<shown>` or `<shown> / <total>` when filtered).

| Control | Behavior |
|---|---|
| **Category dropdown** | `All Categories`, `Header`, `IFD Tables`, `Tag Data`, `XMP XML`, `MakerNote`, `Opcodes`, `Preview Data`, `Raw CFA Data`, `Padding` |
| **Search box** (`Filter label / IFD…`) | Case-insensitive substring match on the span label, IFD path, category key, and the hex offset string. Typing `SubIFD[2]` shows only what belongs to that IFD; typing `0x0000A` finds spans at matching offsets |
| **Columns** | `Offset` (hex, cyan) · `Length` (B/KB/MB) · `Category` (swatch + label) · `IFD / Label` (`[IFD path]` prefix + label) |
| **Row click** | Selects the row and jumps the hex viewer to the segment (see below) |

Only the first **1,000** matching rows are rendered, for responsiveness. If you need something deeper in a huge file, narrow the filter. The count badge still shows the true total.

Typical labels you will see: `TIFF Header (II)` / `TIFF Header (MM)`; `IFD0 Directory (23 tags)`; `<TagName> data`; `XMP Metadata XML`; `MakerNote Data`; `OpcodeList3`; `Raw CFA Image (9536×6344)`; `Preview Image (1620×1080)`; `Thumbnail Image (160×120)`; `Image Strips` / `Image Tiles`; `… (N chunks)` for contiguous strips merged into one span; `Padding / Unclaimed`.

### 4. Hex + ASCII Inspector

Classic 16-bytes-per-row dump: **address** (`0x%08X`) · **16 hex bytes** · **ASCII** (printable `0x20–0x7E`, everything else shown as `.`).

| Control | Behavior |
|---|---|
| **Offset field** | Accepts `0x`-prefixed hex or plain decimal (`0x1A2B` or `6699`); `Enter` triggers **Go** |
| **Bytes-per-page dropdown** | `256 B`, `512 B` (default), `1 KB`, `2 KB`. Changing it reloads the current offset with the new page size |
| **Go** | Loads a page at the typed offset (label `Manual Jump`) |
| **◀ / ▶** | Previous / next page (steps by the current page size; ▶ stops 16 bytes before EOF) |
| **Header label** | `<label> · <start> – <end> (<n> B / <file size>)` |

The first line of every page is highlighted. When you click a span, the page length is the span length clamped to **64 B – 1 KB**, so a 40 MB raw strip shows its first 1 KB, not 40 MB. The initial page, when a file is first opened, is the `TIFF Header` at offset 0.

> [!TIP]
> The hex viewer is shared across tabs. The `@ 0x…` and **Value Offset** links in [Tab 2](02-ifd-and-tag-explorer.md) switch back to Tab 1 and load the exact bytes there.

---

## How to Interpret the Visualizations & Numbers

### The shape of a DNG

A DNG is a TIFF. It consists of a tiny header, a chain of **IFDs** (Image File Directories), and "everywhere else" — the bulk payloads that the directories point to. The header holds just three facts, within 8 bytes:

```
49 49 2A 00 08 00 00 00     II  42  → IFD0 at offset 8        (Little-Endian)
4D 4D 00 2A 00 00 00 08     MM  42  → IFD0 at offset 8        (Big-Endian)
```

Everything else is found by following offsets. The parser walks `IFD0 → IFD1 → …` through each directory's *next-IFD pointer*, and recurses into `SubIFDs` (tag `0x014A`), `ExifIFD` (`0x8769`), `GPSIFD` (`0x8825`) and the MakerNote when it contains a valid directory. Each directory gets a path such as `IFD0`, `IFD0/SubIFD[0]`, `IFD0/ExifIFD`, or `IFD0/MakerNote`. Those paths appear in the segment table, and again in [Tab 2](02-ifd-and-tag-explorer.md).

### How spans are claimed — priority and gaps

Several things can claim overlapping bytes (a MakerNote's inner tag values lie inside the MakerNote blob, for example). The parser resolves this with fixed priorities. Higher numbers win, and lower ones keep only the bytes left over:

| Priority | Category |
|---:|---|
| 100 | TIFF Header |
| 90 | IFD Tables |
| 85 | XMP XML, Opcodes |
| 80 | MakerNote |
| 70 | Raw CFA |
| 65 | Previews |
| 55 | Image strips/tiles of non-raw, non-preview IFDs (Tag Data) |
| 50 | Other external tag values (Tag Data) |
| — | **Padding** — every remaining gap in `[0, file size)` |

Result: the segments are sorted, never overlap, and sum to exactly the file size. This is why the breakdown percentages always add to 100%.

### Inline values vs. out-of-line values (why small tags have no span of their own)

Each IFD entry is 12 bytes: `tag(2) type(2) count(4) value-or-offset(4)`. If `count × type size ≤ 4`, the value is stored **inline** in those last four bytes. Otherwise those four bytes hold an **offset** to the data elsewhere, and *only then* does a separate Tag Data / XMP / MakerNote / Opcodes span exist. So the 12-byte entries (including every inline value) are all part of the amber **IFD Tables** span.

In the [Tab 2](02-ifd-and-tag-explorer.md) tag table, an inline value's **Value Offset** points *into the directory itself* (entry offset + 8), while an external value's offset points to a separate region of the file.

### Byte order: `II` vs `MM`, and left-justified inline values

* **`II`** (Intel, little-endian): the least-significant byte comes first. A `SHORT` of 16 is `10 00`.
* **`MM`** (Motorola, big-endian): the most-significant byte comes first. A `SHORT` of 16 is `00 10`.

The mark governs *every* multi-byte number in the TIFF structure (counts, offsets, tag values). Inline values are **left-justified** in their 4-byte slot, regardless of order. A big-endian `SHORT` of 16 is stored `00 10 00 00` — *not* `00 00 00 10`. A parser that reads the 4 bytes as a `LONG` for a `SHORT` tag will get `1,048,576` instead of `16`; DngExplorer reads the value with the tag's own type from the first byte of the slot, so MM files decode correctly. You can verify this yourself: click a short tag's **Value Offset** in Tab 2 and look at the four bytes in the hex view.

> [!NOTE]
> The *content* of some blobs does not follow the TIFF byte order. DNG `OpcodeList1/2/3` payloads are **always big-endian** per the DNG spec (see [Tab 3](03-previews-and-calibration.md#dng-opcode-lists)). Sensor data is encoded by `Compression`.

### Reading the bar: what is normal?

| Pattern | Meaning |
|---|---|
| One huge green block, tiny everything else | Typical "lean" DNG: raw dominates (≥ 90% of the file) |
| A large sky-blue (**Previews**) block | Embedded full-size JPEG preview(s). It can cost **tens of MB**; stripping it with a DNG tool would shrink the file without touching pixel data |
| Many small sky-blue blocks | Several preview resolutions (thumbnail, screen-size, full-size) – see [Tab 3](03-previews-and-calibration.md) |
| Pink block of a few KB | MakerNote – vendor-private settings such as lens, focus and film-style data |
| Violet block of a few KB | XMP packet (editing metadata, ratings, lens-profile hints). Usually padded to a fixed size |
| Gray **Padding** slivers between blocks | Word-alignment gaps (TIFF requires data offsets on even/word boundaries), vendor alignment, or unreferenced bytes. A handful of bytes each is normal |
| Large gray block (KBs or more) | Reserved/unreferenced space: reserved XMP room, deleted-then-rewritten data, or bytes the parser could not attribute. Worth a look in the hex view |
| Raw block split in several rows in the table | The raw image is stored as multiple strips or tiles. Contiguous chunks are merged and labeled `(N chunks)`; gaps between them mean non-contiguous strips |

---

## Practical Examples & Diagnostic Tips

The three reference cameras exercise the parser's main structural variants:

| Sample | Byte order | Raw location (`Raw IFD`) | Sensor / bits | CFA | Black / White | Notable |
|---|---|---|---|---|---|---|
| **Leica M (Typ 240)** | **Big-Endian `MM`** | `IFD0/SubIFD[0]` | 5984 × 4000, 16-bit container | `BGGR` | 0 / 15000 | DNG 1.3.0.0; one small 160×120 thumbnail |
| **Leica M EV1** | Little-Endian `II` | **`IFD0`** (raw directly in the first IFD) | 9536 × 6336 | `RGGB` | 1023 / 16383 | DNG 1.4.0.0, profile `PROFILE M11`; **4 SubIFD previews totaling ~19 MB** (160×120, 720×480, 2112×1408 and a 9504×6320 near-full-size JPEG) |
| **Leica Q3** | Little-Endian `II` | `IFD0/SubIFD[0]` | 9536 × 6344, **14-bit** | `RGGB` | 4-value BlackLevel / 16383 | `OpcodeList3` with `WarpRectilinear`; previews 720×480, 1620×1080 and a ~9520×6336 full-size JPEG |

### Example 1 — Big-Endian `MM` file with the raw in `SubIFD[0]` (Leica M240)

1. Open the M240 DNG. The **Encoding & Endian** card says `Big-Endian (MM)` and the top-bar pill reads `MM (Big-Endian)`.
2. In the hex view at offset 0 you should see `4D 4D 00 2A 00 00 00 08`: `MM`, `42`, IFD0 at 8.
3. **Camera Model** sub-line shows `Raw IFD: IFD0/SubIFD[0]`. IFD0 holds the global metadata, and the **real raw image is one level down** in the first SubIFD. The Raw CFA row in the segment table is labeled with `IFD0/SubIFD[0]`.
4. The **Raw CFA Stream** card shows the raw data as the overwhelming majority of the file.

**What to look for:** with `MM`, every offset and count in the hex dump reads left-to-right as a normal hex number. The first IFD entry begins at offset `0x0A` (after the 2-byte count at `0x08`).

### Example 2 — Raw in `IFD0` plus ~19 MB of SubIFD previews (Leica M EV1)

1. Open the M EV1 DNG: `Raw IFD: IFD0`, `Little-Endian (II)`.
2. Look at **Embedded Previews**: `<~19 MB> (4)`. The percentage tells you how much of the file is "just JPEGs".
3. Set the category filter to **Preview Data**. You will see four rows labeled by SubIFD path (e.g. `IFD0/SubIFD[0]` … `[3]`), each labeled `Preview Image (W×H)` or `Thumbnail Image (W×H)`.
4. Click the largest row. The hex view opens on its first KB and starts with `FF D8 FF` (JPEG SOI).

**What to look for:** the sky-blue part of the bar is small but visible. The raw data sits in `IFD0` itself, which is why the Tab 2 tree shows a green `raw_cfa` pill on `IFD0` and the previews as children under `IFD0/SubIFD[n]`.

### Example 3 — 14-bit raw with opcodes (Leica Q3)

1. Open the Q3 DNG. **Sensor Dimensions** shows `9536 × 6344` with `14-bit`.
2. **Metadata & Extras** sub-line shows `Opcodes: 1` (or more). The teal **Opcodes** block is a few hundred bytes; filter by `Opcodes` and click the row to see an `OpcodeList3` blob in hex.
3. Continue to [Tab 3 → DNG Opcode Lists](03-previews-and-calibration.md#dng-opcode-lists) to see the decoded `WarpRectilinear` coefficients.

**What to look for:** the opcode list is big-endian (e.g. `00 00 00 01` as the first `LONG`, the opcode ID) even in this `II` file.

### Diagnostic checklist

- **Is the file bloated by previews?** Compare the *Embedded Previews* card with *Raw CFA Stream*. If previews exceed ~10% of the file, check Tab 3 for a *Full-Size* badge.
- **Does the layout add up?** The breakdown chips should sum to the file size shown in the top bar. Percentages sum to 100.
- **Truncated or damaged file?** A raw block that is far smaller than `width × height × bits/8` (for uncompressed data), or a `Padding` block at the very end, suggests a truncated copy.
- **Something unexpected in the middle?** Large `Padding` between the last IFD and the raw data is often reserved XMP/tag space.
- **Find any tag's bytes fast:** use the Tab 2 search, then click its Value Offset. You land in this tab's hex viewer.
- **Resolve a hex address to a meaning:** type the offset into the **Hex Inspector** offset field, then search the same `0x…` string in the segment table to see which segment owns it.

---

[← Docs Index](README.md) · [Tab 2: IFD & Tag Explorer →](02-ifd-and-tag-explorer.md)
