[← Docs Index](README.md) · [← Tab 1: Overview & Byte Map](01-overview-and-bytemap.md) · [Tab 3: Previews & Calibration →](03-previews-and-calibration.md)

# Tab 2 — IFD & Tag Explorer

**Tab 2 is the structured, human-readable view of the same bytes that Tab 1 draws as a map.** It lists every IFD (Image File Directory) in the file as a collapsible card, with each tag's ID, name, TIFF data type and count, the file offset of its value, and a decoded value (for example `CFA (Color Filter Array) (32803)` instead of a bare `32803`). It also shows the embedded **XMP XML** packet with syntax highlighting. Photographers use it to read exposure, lens and white-balance metadata that other tools hide. Engineers use it to verify DNG tags (`BlackLevel`, `ColorMatrix1`, `OpcodeList3`, …), find which IFD holds the raw image, and jump from any tag straight to its raw bytes in Tab 1's hex viewer.

**Contents:** [UI anatomy](#ui-anatomy--controls) · [Interpreting IFDs & tags](#how-to-interpret-the-visualizations--numbers) · [Practical examples](#practical-examples--diagnostic-tips)

![Tab 2 — IFD & Tag Explorer on Leica Q3](images/02-ifd-explorer.png)
*Leica Q3 (`Q1002754.DNG`): expandable IFD hierarchy (`IFD0`, `SubIFD[0..2]`, `ExifIFD`, 73-tag `MakerNote`, `GPSIFD`), live cross-IFD tag search, `XMP XML` viewer toggle, and clickable byte offsets linking directly into Tab 1's Hex Inspector.*

---

## UI Anatomy & Controls

### Toolbar card

| Control | Behavior |
|---|---|
| **Search box** — *"Search tags by name, hex ID (e.g. 0xC61A), decimal ID, or value across all IFDs…"* | Live, case-insensitive substring filter over **tag name, decimal ID, hex ID (`0x….`), type name, decoded value, and the IFD path**, across all IFDs at once. IFD cards with no matching tag disappear; remaining cards show only matching rows and a `matches / total tags` badge |
| **Expand All** / **Collapse All** | Open or close every IFD card currently shown (does not change the filter) |
| **Segmented toggle: `IFD Tag Tree` · `XMP XML`** | Switches between the tag view and the XMP viewer. The `XMP XML` button carries a badge with the packet size (or `None`) |

Search examples: `0xC61A` or `50714` finds `BlackLevel`; `matrix` finds all color/forward/camera-calibration matrices; `SubIFD[1]` lists everything in that IFD (the path is part of the search text); `RGGB` or `Uncompressed` search decoded values; `Leica` finds MakerNote entries and strings.

### IFD Tag Tree view

**Left sidebar — "IFD Hierarchy".** A flat, indented outline of every IFD path with a per-IFD tag-count badge, e.g.

```
IFD0                  23
  IFD0/SubIFD[0]      31
  IFD0/ExifIFD        28
  IFD0/MakerNote      40
```

Click an entry to expand that card (if collapsed), smooth-scroll to it, and highlight the entry.

**Main column — one card per IFD** (children are indented slightly):

| Part of the card header | Meaning |
|---|---|
| **▼ caret** + **IFD path** (monospace) | Click anywhere on the header (except the offset link) to collapse/expand |
| **Role pill** | Parser's classification: `raw_cfa` (green), `exif` / `gps` (amber), `makernote` (pink), and `preview_jpeg`, `thumbnail_jpeg`, `other` (default sky blue) |
| **`N tags`** badge | Tag count (shows `matches / total` when searching) |
| **Size** | Byte length of the IFD table itself (`2 + 12×entries + 4`) |
| **`@ 0x…` link** | Jumps to the IFD *table* bytes in the Tab 1 hex viewer (page length clamped to 64 B – 1 KB) |

Inside each card is a five-column table:

| Column | Content |
|---|---|
| **Tag ID** | Hex ID (`0x%04X`) followed by the decimal ID in parentheses, e.g. `0xC61A (50714)` |
| **Name** | Tag name from the built-in dictionaries (TIFF 6.0 / TIFF-EP / DNG 1.0–1.7, Exif 2.3, GPS, Leica MakerNote). Unknown tags appear as `Tag_0xXXXX`, `ExifTag_0xXXXX`, `GPSTag_0xXXXX`, or `MakerNote_0xXXXX` |
| **Type [Count]** | TIFF data type and number of elements, e.g. `SHORT [1]`, `RATIONAL [3]`, `UNDEFINED [9728]` |
| **Value Offset** | Clickable hex offset of the value. Click → switches to Tab 1 and loads the bytes there (length = the value's byte size, clamped to 16 B – 1 KB). Label: `<IFD path> · <TagName>` |
| **Decoded Value** | Human-readable value (see formatting rules below) |

### XMP XML view

- Header: **Embedded XMP Metadata (XML)** with `N characters embedded in Tag 700 (XMLPacket)` (or "No embedded XMP packet found in this DNG file.").
- The packet is shown in a monospace viewer with syntax coloring for tags, attributes, values and comments.
- **Copy XML** copies the whole raw packet to the clipboard and shows a toast (`XMP XML copied to clipboard`; if the browser refuses, `Clipboard permission denied`).

---

## How to Interpret the Visualizations & Numbers

### The IFD tree and where the raw image lives

An IFD is a table: a 2-byte entry count, N × 12-byte entries, then a 4-byte pointer to the *next* IFD. DNG adds *child* IFDs via the `SubIFDs` tag (`0x014A`), which holds a list of offsets. The path names tell you the route the parser took:

| Path | Reached by |
|---|---|
| `IFD0`, `IFD1`, … | Following the chain of "next IFD" pointers from the file header |
| `IFD0/SubIFD[n]` | The *n*-th offset (0-based) in IFD0's `SubIFDs` tag |
| `IFD0/ExifIFD` | The `ExifIFD` pointer tag (`0x8769`): exposure time, aperture, ISO, lens info… |
| `IFD0/GPSIFD` | The `GPSIFD` pointer tag (`0x8825`) |
| `IFD0/MakerNote` | A directory discovered inside the `MakerNote` blob (`0x927C`), when the blob contains a valid IFD |

**DNG files differ in where they put the raw data.** The role pill and tags tell you which is which:

- **Raw directly in `IFD0`** (e.g. Leica M EV1): `IFD0` has the green `raw_cfa` pill and `PhotometricInterpretation = CFA (Color Filter Array) (32803)`; previews live in `SubIFD[n]` children.
- **Raw in `SubIFD[0]`** (e.g. Leica M240, Leica Q3): `IFD0` carries top-level metadata (and often a small preview), while the first SubIFD carries `NewSubfileType = Full-resolution image (0)` and the CFA photometric tag. IFD0 is *not* the raw image.

How the app decides: an IFD is `raw_cfa` when `PhotometricInterpretation` is `32803` (CFA) or `34892` (LinearRaw) *and* it is a full-resolution image (`NewSubfileType` is 0, absent, or has the "reduced-resolution" bit cleared). The primary raw IFD (also shown in Tab 1's **Camera Model** card) is the first one with `NewSubfileType == 0` and a CFA/LinearRaw photometric.

The other roles come from the same tags:

| Role | Rule |
|---|---|
| `preview_jpeg` | Has image data (`StripOffsets`, `TileOffsets` or `JPEGInterchangeFormat`) and is JPEG/RGB/YCbCr (`Compression` 6 or 7, `PhotometricInterpretation` 2 or 6, or a `JPEGInterchangeFormat` pointer), with the long side > 320 px |
| `thumbnail_jpeg` | Same, with long side ≤ 320 px (e.g. 160×120) |
| `exif`, `gps`, `makernote` | By namespace of the pointer that led there |
| `other` | Everything else |

### Reading a tag row: type, count, and the 4-byte inline rule

`Type [Count]` determines byte size = count × size-of-type: `BYTE`/`ASCII`/`SBYTE`/`UNDEFINED` = 1 byte, `SHORT`/`SSHORT` = 2, `LONG`/`SLONG`/`FLOAT`/`IFD` = 4, `RATIONAL`/`SRATIONAL`/`DOUBLE`/`LONG8` = 8.

- **≤ 4 bytes → inline.** The value lives *inside* the 12-byte directory entry (offset +8). The **Value Offset** link in this case points into the IFD table. In a big-endian (`MM`) file, short inline values are **left-justified** in the 4-byte slot (`SHORT` 16 → `00 10 00 00`), while the same number in an `II` file is `10 00 00 00`. See [Tab 1: Byte order](01-overview-and-bytemap.md#byte-order-ii-vs-mm-and-left-justified-inline-values).
- **> 4 bytes → external.** The 4 bytes hold a file offset to the data. Large payloads become their own span in Tab 1's byte map (`Tag Data`, `XMP XML`, `MakerNote`, or `Opcodes`).

Rationals are numerator/denominator pairs of two `LONG`s (e.g. exposure time `1/250` is stored as `1, 250`). Unrecognized or oversized values are never truncated in the *file*. Only the *display* is shortened.

### How "Decoded Value" is formatted

| Situation | Display |
|---|---|
| Enumerated tags | Name plus numeric code, e.g. `Uncompressed (1)`, `CFA (Color Filter Array) (32803)`, `Full-resolution image (0)`, `Horizontal (normal) (1)` |
| Illuminant tags (`CalibrationIlluminant1/2`, …) | `D65 (21, 6504 K)`, `Standard Light A (17, 2856 K)` … |
| `CFAPattern` | Letters in reading order TL, TR, BL, BR: `RGGB`, `BGGR`, `GRBG`, `GBRG` |
| `DNGVersion`, `DNGBackwardVersion` | Dotted: `1.4.0.0` |
| 3×3 matrices (`ColorMatrix1/2`, `CameraCalibration1/2`, `ForwardMatrix1/2`) | `[a, b, c; d, e, f; g, h, i]` with 4 decimals (row-major, as stored) |
| Exif exposure / aperture / focal length | `1/250 s`, `f/2.8`, `35.0 mm` |
| Short numeric arrays (≤ 12 values) | Fully listed: `[1023, 1023, 1023, 1023]` |
| Long arrays (> 12 values) | First six values plus `... (N values)` |
| Byte blobs | ≤ 16 bytes: hex dump. Longer: `<N bytes: aa bb cc … ...>` (first 8 bytes) |
| Strings | NUL-trimmed; truncated with `...` after 120 characters |
| `XMLPacket` | `<XMP XML, N bytes>` (full text is in the XMP viewer) |
| `OpcodeList1/2/3` | `<OpcodeList binary, N bytes>` (decoded on [Tab 3](03-previews-and-calibration.md#dng-opcode-lists)) |
| `MakerNote` (Exif) | `<MakerNote, N bytes>` |
| Opaque `BYTE`/`SBYTE`/`UNDEFINED` blobs over 64 KB | `<N bytes>` (not loaded, except essential tags like strip tables, `LinearizationTable`, `ProfileToneCurve`, opcodes, XMP, MakerNote) |

> [!NOTE]
> `StripOffsets`/`StripByteCounts`/`TileOffsets`/`TileByteCounts` on a raw IFD can list thousands of values. They are shown as the first six plus a count. The *total* bytes they address is the green **Raw CFA** segment in Tab 1.

### The Leica MakerNote

The `MakerNote` tag (`0x927C`, Exif) is a manufacturer-private binary blob. DngExplorer tries hard to open it as a directory: it recognizes the Leica `LEICA\0` header (as on the M8/M9/M240/M10/M11, Q-series and SL) and tries several layouts (a TIFF header embedded at +0/+8/+10/+12, an 8-byte header followed directly by an IFD, or an IFD at the start). It also tries both byte orders and picks the base for out-of-line offsets that makes the entries land inside the file. When a valid directory is found it appears as an **`IFD0/MakerNote`** card with the `makernote` pink pill. Tags are named from a built-in Leica table where known (e.g. `LensType`, `FirmwareVersion`, `LeicaFilmStyle`, `FocusDistance`, `WBRedLevel`) and otherwise as `MakerNote_0xXXXX`.

Treat MakerNote contents as *informative, not authoritative*: formats are undocumented and vary per camera and firmware. If no directory validates, there is no MakerNote card, and the blob appears as a single pink segment in Tab 1.

### The XMP packet

XMP is an XML document embedded in tag `0x02BC` (`XMLPacket`). In DNGs it typically carries camera-profile hints, editing history/ratings (if present), crop and lens-correction settings, and Exif mirror fields. The viewer shows the **exact** characters as stored (trailing NUL padding removed). The badge shows the packet length (`None` if absent). DNG writers often pad the packet with whitespace so it can be edited in place, which is why you will see a long run of spaces at the end and sometimes a large violet block in Tab 1.

---

## Practical Examples & Diagnostic Tips

### Example 1 — Is this the raw IFD? (M240 vs M EV1)

| Open… | Sidebar shows | Raw IFD card |
|---|---|---|
| **Leica M240** (`MM`) | `IFD0` → `IFD0/SubIFD[0]` … | `IFD0/SubIFD[0]` with the **green `raw_cfa`** pill, `ImageWidth 5984`, `ImageLength 4000`, `BitsPerSample 16`, `CFAPattern BGGR` |
| **Leica M EV1** (`II`) | `IFD0` with several `IFD0/SubIFD[n]` children | **`IFD0`** itself has the green pill, `ImageWidth 9536`, `ImageLength 6336`, `CFAPattern RGGB`, `BlackLevel` `1023`; the SubIFD children are `preview_jpeg`/`thumbnail_jpeg` |
| **Leica Q3** (`II`) | `IFD0` → `IFD0/SubIFD[0]` … | `IFD0/SubIFD[0]` raw, `BitsPerSample 14`, `BlackLevel [ … ]` with **4 values** (one per 2×2 CFA position), `OpcodeList3` present |

**What to look for:** search for `PhotometricInterpretation` and confirm that exactly one full-resolution IFD reports `CFA (Color Filter Array) (32803)`. Everything labeled `Reduced-resolution` (`NewSubfileType` `1`) is a preview, not the sensor image.

### Example 2 — Verify the black/white levels that the rest of the app uses

1. Search `BlackLevel`. For the M EV1 you should see `[1023, 1023, 1023, 1023]`, or a single value, plus `BlackLevelRepeatDim` `[2, 2]` if present.
2. Search `WhiteLevel` (`50717`). M EV1: `16383` (14-bit full scale); M240: `15000`.
3. These are exactly the numbers [Tab 3](03-previews-and-calibration.md#white-balance--photometry-card) and the Raw Sensor Inspector use.

**What to look for:** a `WhiteLevel` *below* the 2^bits − 1 full scale (M240: 15000 in a 16-bit container) means the sensor saturates early. Pixels above it are clipped in the processing pipeline, but they still exist in the raw data.

### Example 3 — Find the exact bytes of a tag

1. Search `ColorMatrix1` (or `0xC621`). Click its **Value Offset** link.
2. You jump to Tab 1; the hex viewer shows 72 bytes (9 × `SRATIONAL` = 9 × 8 bytes).
3. For an `MM` file, read the first rational: 4 bytes numerator, 4 bytes denominator, both big-endian.

### Example 4 — Inspect Leica-specific data

Search `MakerNote_` to find entries the app has no name for, or `Lens`, `Firmware`, `Film` to see decoded Leica fields. If you see only the single `MakerNote` Exif tag with `<MakerNote, N bytes>` and no `IFD0/MakerNote` card, the blob did not validate as an IFD. Open its Value Offset in the hex viewer and look for the `LEICA` ASCII signature.

### Example 5 — XMP sanity check

Toggle to **XMP XML**. Confirm the packet starts with `<?xpacket begin=` and contains `x:xmpmeta`. Use **Copy XML** to paste it into a validator or diff tool. A badge of `None` means the writer did not embed XMP, and that is legal.

### Diagnostic tips

- **Wrong colors/exposure in another tool?** Search `AsShotNeutral`, `CalibrationIlluminant`, `BaselineExposure`, `ProfileToneCurve` and compare them with [Tab 3](03-previews-and-calibration.md).
- **Why is the file huge?** Look for `JPEGInterchangeFormatLength` / `StripByteCounts` in preview IFDs and cross-check in Tab 1.
- **Which tags are unknown to the app?** Names like `Tag_0x….` / `MakerNote_0x….` mark tags outside the built-in dictionary; the raw offset link still lets you inspect them.
- **A tag you expect is missing?** Clear the search box. A search that hides cards with no matches can look like a missing IFD.
- **Compare byte order effects:** open an `MM` file and an `II` file side by side and click any short tag's Value Offset. The inline bytes are left-justified in both, but the byte order inside the number differs.
- **Only classic TIFF** (magic `42`, 32-bit offsets) is parsed. A BigTIFF-style file will be rejected on open.

---

[← Docs Index](README.md) · [← Tab 1: Overview & Byte Map](01-overview-and-bytemap.md) · [Tab 3: Previews & Calibration →](03-previews-and-calibration.md)
