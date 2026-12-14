# TIFF 6.0 / TIFF-EP / EXIF 2.3 / GPS / DNG 1.0–1.7 / Leica MakerNote tag dictionaries,
# data type metadata, enum decoders, illuminant CCT tables, and human-readable formatters.

const TIFF_TYPES = Dict{UInt16, Tuple{String, Int}}(
    0x0001 => ("BYTE", 1),
    0x0002 => ("ASCII", 1),
    0x0003 => ("SHORT", 2),
    0x0004 => ("LONG", 4),
    0x0005 => ("RATIONAL", 8),
    0x0006 => ("SBYTE", 1),
    0x0007 => ("UNDEFINED", 1),
    0x0008 => ("SSHORT", 2),
    0x0009 => ("SLONG", 4),
    0x000a => ("SRATIONAL", 8),
    0x000b => ("FLOAT", 4),
    0x000c => ("DOUBLE", 8),
    0x000d => ("IFD", 4),
    0x0010 => ("LONG8", 8),
    0x0011 => ("SLONG8", 8),
    0x0012 => ("IFD8", 8),
)

function tiff_type_name(type_id::Integer)::String
    info = get(TIFF_TYPES, UInt16(type_id), nothing)
    return info === nothing ? @sprintf("UNKNOWN(%d)", type_id) : info[1]
end

function tiff_type_size(type_id::Integer)::Int
    info = get(TIFF_TYPES, UInt16(type_id), nothing)
    return info === nothing ? 1 : info[2]
end

# ---------------------------------------------------------------------------
# TIFF 6.0, TIFF-EP, and DNG 1.0–1.7 Tags
# ---------------------------------------------------------------------------
const TIFF_TAGS = Dict{UInt16, String}(
    # Baseline & Extended TIFF 6.0 / TIFF-EP
    0x00fe => "NewSubfileType",
    0x00ff => "SubfileType",
    0x0100 => "ImageWidth",
    0x0101 => "ImageLength",
    0x0102 => "BitsPerSample",
    0x0103 => "Compression",
    0x0106 => "PhotometricInterpretation",
    0x0107 => "Threshholding",
    0x0108 => "CellWidth",
    0x0109 => "CellLength",
    0x010a => "FillOrder",
    0x010d => "DocumentName",
    0x010e => "ImageDescription",
    0x010f => "Make",
    0x0110 => "Model",
    0x0111 => "StripOffsets",
    0x0112 => "Orientation",
    0x0115 => "SamplesPerPixel",
    0x0116 => "RowsPerStrip",
    0x0117 => "StripByteCounts",
    0x0118 => "MinSampleValue",
    0x0119 => "MaxSampleValue",
    0x011a => "XResolution",
    0x011b => "YResolution",
    0x011c => "PlanarConfiguration",
    0x011d => "PageName",
    0x011e => "XPosition",
    0x011f => "YPosition",
    0x0120 => "FreeOffsets",
    0x0121 => "FreeByteCounts",
    0x0122 => "GrayResponseUnit",
    0x0123 => "GrayResponseCurve",
    0x0128 => "ResolutionUnit",
    0x0129 => "PageNumber",
    0x012d => "TransferFunction",
    0x0131 => "Software",
    0x0132 => "DateTime",
    0x013b => "Artist",
    0x013c => "HostComputer",
    0x013d => "Predictor",
    0x013e => "WhitePoint",
    0x013f => "PrimaryChromaticities",
    0x0140 => "ColorMap",
    0x0141 => "HalftoneHints",
    0x0142 => "TileWidth",
    0x0143 => "TileLength",
    0x0144 => "TileOffsets",
    0x0145 => "TileByteCounts",
    0x014a => "SubIFDs",
    0x014c => "InkSet",
    0x0152 => "ExtraSamples",
    0x0153 => "SampleFormat",
    0x0154 => "SMinSampleValue",
    0x0155 => "SMaxSampleValue",
    0x0156 => "TransferRange",
    0x015b => "JPEGTables",
    0x0200 => "JPEGProc",
    0x0201 => "JPEGInterchangeFormat",
    0x0202 => "JPEGInterchangeFormatLength",
    0x0211 => "YCbCrCoefficients",
    0x0212 => "YCbCrSubSampling",
    0x0213 => "YCbCrPositioning",
    0x0214 => "ReferenceBlackWhite",
    0x02bc => "XMP",
    0x4746 => "Rating",
    0x4749 => "RatingPercent",
    0x828d => "CFARepeatPatternDim",
    0x828e => "CFAPattern",
    0x828f => "BatteryLevel",
    0x8298 => "Copyright",
    0x829a => "ExposureTime",
    0x829d => "FNumber",
    0x83bb => "IPTC-NAA",
    0x8649 => "Photoshop",
    0x8769 => "ExifIFD",
    0x8773 => "ICCProfile",
    0x8822 => "ExposureProgram",
    0x8824 => "SpectralSensitivity",
    0x8825 => "GPSIFD",
    0x8827 => "ISOSpeedRatings",
    0x8828 => "OECF",
    0x8829 => "Interlace",
    0x882a => "TimeZoneOffset",
    0x882b => "SelfTimerMode",
    0x9003 => "DateTimeOriginal",
    0x9102 => "CompressedBitsPerPixel",
    0x9201 => "ShutterSpeedValue",
    0x9202 => "ApertureValue",
    0x9203 => "BrightnessValue",
    0x9204 => "ExposureBiasValue",
    0x9205 => "MaxApertureValue",
    0x9206 => "SubjectDistance",
    0x9207 => "MeteringMode",
    0x9208 => "LightSource",
    0x9209 => "Flash",
    0x920a => "FocalLength",
    0x920b => "FlashEnergy",
    0x920c => "SpatialFrequencyResponse",
    0x920d => "Noise",
    0x920e => "FocalPlaneXResolution",
    0x920f => "FocalPlaneYResolution",
    0x9210 => "FocalPlaneResolutionUnit",
    0x9211 => "ImageNumber",
    0x9212 => "SecurityClassification",
    0x9213 => "ImageHistory",
    0x9214 => "SubjectLocation",
    0x9215 => "ExposureIndex",
    0x9216 => "TIFF-EPStandardID",
    0x9217 => "SensingMethod",
    0x9c9b => "XPTitle",
    0x9c9c => "XPComment",
    0x9c9d => "XPAuthor",
    0x9c9e => "XPKeywords",
    0x9c9f => "XPSubject",
    0xc4a5 => "PrintIM",

    # DNG 1.0–1.7 Tags (50706 .. 52551+)
    0xc612 => "DNGVersion",
    0xc613 => "DNGBackwardVersion",
    0xc614 => "UniqueCameraModel",
    0xc615 => "LocalizedCameraModel",
    0xc616 => "CFAPlaneColor",
    0xc617 => "CFALayout",
    0xc618 => "LinearizationTable",
    0xc619 => "BlackLevelRepeatDim",
    0xc61a => "BlackLevel",
    0xc61b => "BlackLevelDeltaH",
    0xc61c => "BlackLevelDeltaV",
    0xc61d => "WhiteLevel",
    0xc61e => "DefaultScale",
    0xc61f => "DefaultCropOrigin",
    0xc620 => "DefaultCropSize",
    0xc621 => "ColorMatrix1",
    0xc622 => "ColorMatrix2",
    0xc623 => "CameraCalibration1",
    0xc624 => "CameraCalibration2",
    0xc625 => "ReductionMatrix1",
    0xc626 => "ReductionMatrix2",
    0xc627 => "AnalogBalance",
    0xc628 => "AsShotNeutral",
    0xc629 => "AsShotWhiteXY",
    0xc62a => "BaselineExposure",
    0xc62b => "BaselineNoise",
    0xc62c => "BaselineSharpness",
    0xc62d => "BayerGreenSplit",
    0xc62e => "LinearResponseLimit",
    0xc62f => "CameraSerialNumber",
    0xc630 => "DNGPrivateLensInfo",
    0xc631 => "ChromaBlurRadius",
    0xc632 => "AntiAliasStrength",
    0xc633 => "ShadowScale",
    0xc634 => "DNGPrivateData",
    0xc635 => "MakerNoteSafety",
    0xc65a => "CalibrationIlluminant1",
    0xc65b => "CalibrationIlluminant2",
    0xc65c => "BestQualityScale",
    0xc65d => "RawDataUniqueID",
    0xc68b => "OriginalRawFileName",
    0xc68c => "OriginalRawFileData",
    0xc68d => "ActiveArea",
    0xc68e => "MaskedAreas",
    0xc68f => "AsShotICCProfile",
    0xc690 => "AsShotPreProfileMatrix",
    0xc691 => "CurrentICCProfile",
    0xc692 => "CurrentPreProfileMatrix",
    0xc6bf => "ColorimetricReference",
    0xc6d2 => "PanasonicTitle",
    0xc6f3 => "CameraCalibrationSignature",
    0xc6f4 => "ProfileCalibrationSignature",
    0xc6f5 => "ExtraCameraProfiles",
    0xc6f6 => "AsShotProfileName",
    0xc6f7 => "NoiseReductionApplied",
    0xc6f8 => "ProfileName",
    0xc6f9 => "ProfileHueSatMapDims",
    0xc6fa => "ProfileHueSatMapData1",
    0xc6fb => "ProfileHueSatMapData2",
    0xc6fc => "ProfileToneCurve",
    0xc6fd => "ProfileEmbedPolicy",
    0xc6fe => "ProfileCopyright",
    0xc714 => "ForwardMatrix1",
    0xc715 => "ForwardMatrix2",
    0xc716 => "PreviewApplicationName",
    0xc717 => "PreviewApplicationVersion",
    0xc718 => "PreviewSettingsName",
    0xc719 => "PreviewSettingsDigest",
    0xc71a => "PreviewColorSpace",
    0xc71b => "PreviewDateTime",
    0xc71c => "RawImageDigest",
    0xc71d => "OriginalRawFileDigest",
    0xc71e => "SubTileBlockSize",
    0xc71f => "RowInterleaveFactor",
    0xc725 => "ProfileLookTableDims",
    0xc726 => "ProfileLookTableData",
    0xc740 => "OpcodeList1",
    0xc741 => "OpcodeList2",
    0xc74e => "OpcodeList3",
    0xc761 => "NoiseProfile",
    0xc763 => "TimeCodes",
    0xc764 => "FrameRate",
    0xc772 => "TStop",
    0xc789 => "ReelName",
    0xc791 => "OriginalDefaultFinalSize",
    0xc792 => "OriginalBestQualitySize",
    0xc793 => "OriginalDefaultCropSize",
    0xc7a1 => "CameraLabel",
    0xc7a3 => "ProfileHueSatMapEncoding",
    0xc7a4 => "ProfileLookTableEncoding",
    0xc7a5 => "BaselineExposureOffset",
    0xc7a6 => "DefaultBlackRender",
    0xc7a7 => "NewRawImageDigest",
    0xc7a8 => "RawToPreviewGain",
    0xc7aa => "CacheVersion",
    0xc7b5 => "DefaultUserCrop",
    0xc7d5 => "NikonNEFInfo",
    0xc7e9 => "DepthFormat",
    0xc7ea => "DepthNear",
    0xc7eb => "DepthFar",
    0xc7ec => "DepthUnits",
    0xc7ed => "DepthMeasureType",
    0xc7ee => "EnhanceParams",
    0xcd2d => "ProfileGainTableMap",
    0xcd2e => "SemanticName",
    0xcd30 => "SemanticInstanceID",
    0xcd31 => "CalibrationIlluminant3",
    0xcd32 => "CameraCalibration3",
    0xcd33 => "ColorMatrix3",
    0xcd34 => "ForwardMatrix3",
    0xcd35 => "IlluminantData1",
    0xcd36 => "IlluminantData2",
    0xcd37 => "IlluminantData3",
    0xcd38 => "MaskSubArea",
    0xcd39 => "ProfileHueSatMapData3",
    0xcd3a => "ReductionMatrix3",
    0xcd3b => "RGBTables",
    0xcd40 => "ProfileGainTableMap2",
    0xcd41 => "C2PA",
    0xcd43 => "ColumnInterleaveFactor",
    0xcd44 => "ImageSequenceInfo",
    0xcd46 => "ImageStats",
    0xcd47 => "ProfileDynamicRange",
    0xcd48 => "ProfileGroupName",
    0xcd49 => "JXLDistance",
    0xcd4a => "JXLEffort",
    0xcd4b => "JXLDecodeSpeed",
)

# ---------------------------------------------------------------------------
# EXIF 2.3 Tags
# ---------------------------------------------------------------------------
const EXIF_TAGS = Dict{UInt16, String}(
    0x829a => "ExposureTime",
    0x829d => "FNumber",
    0x8822 => "ExposureProgram",
    0x8824 => "SpectralSensitivity",
    0x8827 => "ISOSpeedRatings",
    0x8828 => "OECF",
    0x8830 => "SensitivityType",
    0x8831 => "StandardOutputSensitivity",
    0x8832 => "RecommendedExposureIndex",
    0x8833 => "ISOSpeed",
    0x8834 => "ISOSpeedLatitudeyyy",
    0x8835 => "ISOSpeedLatitudezzz",
    0x9000 => "ExifVersion",
    0x9003 => "DateTimeOriginal",
    0x9004 => "DateTimeDigitized",
    0x9010 => "OffsetTime",
    0x9011 => "OffsetTimeOriginal",
    0x9012 => "OffsetTimeDigitized",
    0x9101 => "ComponentsConfiguration",
    0x9102 => "CompressedBitsPerPixel",
    0x9201 => "ShutterSpeedValue",
    0x9202 => "ApertureValue",
    0x9203 => "BrightnessValue",
    0x9204 => "ExposureBiasValue",
    0x9205 => "MaxApertureValue",
    0x9206 => "SubjectDistance",
    0x9207 => "MeteringMode",
    0x9208 => "LightSource",
    0x9209 => "Flash",
    0x920a => "FocalLength",
    0x9214 => "SubjectArea",
    0x927c => "MakerNote",
    0x9286 => "UserComment",
    0x9290 => "SubSecTime",
    0x9291 => "SubSecTimeOriginal",
    0x9292 => "SubSecTimeDigitized",
    0x9400 => "Temperature",
    0x9401 => "Humidity",
    0x9402 => "Pressure",
    0x9403 => "WaterDepth",
    0x9404 => "Acceleration",
    0x9405 => "CameraElevationAngle",
    0xa000 => "FlashpixVersion",
    0xa001 => "ColorSpace",
    0xa002 => "PixelXDimension",
    0xa003 => "PixelYDimension",
    0xa004 => "RelatedSoundFile",
    0xa005 => "InteropIFD",
    0xa20b => "FlashEnergy",
    0xa20c => "SpatialFrequencyResponse",
    0xa20e => "FocalPlaneXResolution",
    0xa20f => "FocalPlaneYResolution",
    0xa210 => "FocalPlaneResolutionUnit",
    0xa214 => "SubjectLocation",
    0xa215 => "ExposureIndex",
    0xa217 => "SensingMethod",
    0xa300 => "FileSource",
    0xa301 => "SceneType",
    0xa302 => "CFAPattern",
    0xa401 => "CustomRendered",
    0xa402 => "ExposureMode",
    0xa403 => "WhiteBalance",
    0xa404 => "DigitalZoomRatio",
    0xa405 => "FocalLengthIn35mmFilm",
    0xa406 => "SceneCaptureType",
    0xa407 => "GainControl",
    0xa408 => "Contrast",
    0xa409 => "Saturation",
    0xa40a => "Sharpness",
    0xa40b => "DeviceSettingDescription",
    0xa40c => "SubjectDistanceRange",
    0xa420 => "ImageUniqueID",
    0xa430 => "CameraOwnerName",
    0xa431 => "BodySerialNumber",
    0xa432 => "LensSpecification",
    0xa433 => "LensMake",
    0xa434 => "LensModel",
    0xa435 => "LensSerialNumber",
    0xa460 => "CompositeImage",
    0xa500 => "Gamma",
)

# ---------------------------------------------------------------------------
# GPS IFD Tags
# ---------------------------------------------------------------------------
const GPS_TAGS = Dict{UInt16, String}(
    0x0000 => "GPSVersionID",
    0x0001 => "GPSLatitudeRef",
    0x0002 => "GPSLatitude",
    0x0003 => "GPSLongitudeRef",
    0x0004 => "GPSLongitude",
    0x0005 => "GPSAltitudeRef",
    0x0006 => "GPSAltitude",
    0x0007 => "GPSTimeStamp",
    0x0008 => "GPSSatellites",
    0x0009 => "GPSStatus",
    0x000a => "GPSMeasureMode",
    0x000b => "GPSDOP",
    0x000c => "GPSSpeedRef",
    0x000d => "GPSSpeed",
    0x000e => "GPSTrackRef",
    0x000f => "GPSTrack",
    0x0010 => "GPSImgDirectionRef",
    0x0011 => "GPSImgDirection",
    0x0012 => "GPSMapDatum",
    0x0013 => "GPSDestLatitudeRef",
    0x0014 => "GPSDestLatitude",
    0x0015 => "GPSDestLongitudeRef",
    0x0016 => "GPSDestLongitude",
    0x0017 => "GPSDestBearingRef",
    0x0018 => "GPSDestBearing",
    0x0019 => "GPSDestDistanceRef",
    0x001a => "GPSDestDistance",
    0x001b => "GPSProcessingMethod",
    0x001c => "GPSAreaInformation",
    0x001d => "GPSDateStamp",
    0x001e => "GPSDifferential",
    0x001f => "GPSHPositioningError",
)

# ---------------------------------------------------------------------------
# Leica MakerNote Tags (M8 / M9 / M240 / M10 / M11 / Q / Q2 / Q3 / SL)
# ---------------------------------------------------------------------------
const LEICA_MAKERNOTE_TAGS = Dict{UInt16, String}(
    0x0001 => "LeicaMode",
    0x0002 => "LeicaImageQuality",
    0x0003 => "LeicaWhiteBalance",
    0x0007 => "LeicaFocusMode",
    0x000f => "LeicaAFMode",
    0x0300 => "Quality",
    0x0302 => "UserProfile",
    0x0303 => "LensModelOrSerial",
    0x0304 => "WhiteBalance",
    0x0310 => "LensType",
    0x0311 => "ExternalSensorBrightnessValue",
    0x0312 => "MeasuredLV",
    0x0313 => "ApproximateFNumber",
    0x0320 => "CameraTemperature",
    0x0321 => "ColorTemperature",
    0x0322 => "WBRedLevel",
    0x0323 => "WBGreenLevel",
    0x0324 => "WBBlueLevel",
    0x0325 => "UVIRFilterCorrection",
    0x0330 => "CCDVersion",
    0x0331 => "CCDBoardVersion",
    0x0332 => "ControllerBoardVersion",
    0x0333 => "M16CVersion",
    0x0340 => "ImageIDNumber",
    0x0350 => "FirmwareVersion",
    0x0351 => "CameraModelInfo",
    0x0352 => "LensModelInfo",
    0x0353 => "LensSerialNumber",
    0x0354 => "FilterInfo",
    0x0355 => "FocusDistance",
    0x0356 => "FocusInfo",
    0x0400 => "LeicaM11Tag0400",
    0x0401 => "LeicaExposureMode",
    0x0402 => "LeicaDriveMode",
    0x0403 => "LeicaFilmStyle",
    0x0404 => "LeicaMeteringMode",
    0x0405 => "LeicaFocusDistance",
    0x0406 => "LeicaShutterType",
    0x0407 => "OriginalFileName",
    0x0408 => "OriginalDirectory",
    0x040a => "LeicaLensName",
    0x040b => "LeicaCropMode",
    0x040c => "LeicaDynamicRange",
    0x040d => "LeicaSensorTemp",
    0x0410 => "LeicaProfileInfo",
    0x0412 => "LeicaSerialInfo",
)

function tag_name(id::UInt16, namespace::Symbol=:tiff)::String
    if namespace === :exif
        return get(EXIF_TAGS, id, get(TIFF_TAGS, id, @sprintf("ExifTag_0x%04X", id)))
    elseif namespace === :gps
        return get(GPS_TAGS, id, @sprintf("GPSTag_0x%04X", id))
    elseif namespace === :makernote
        return get(LEICA_MAKERNOTE_TAGS, id, @sprintf("MakerNote_0x%04X", id))
    else
        return get(TIFF_TAGS, id, get(EXIF_TAGS, id, @sprintf("Tag_0x%04X", id)))
    end
end

# ---------------------------------------------------------------------------
# Enum Decoders & Illuminant CCT Map
# ---------------------------------------------------------------------------
const COMPRESSION_NAMES = Dict{Int, String}(
    1 => "Uncompressed",
    2 => "CCITT 1D",
    3 => "T4/Group 3 Fax",
    4 => "T6/Group 4 Fax",
    5 => "LZW",
    6 => "JPEG (Old-style)",
    7 => "JPEG / Lossless JPEG",
    8 => "Adobe Deflate",
    9 => "JBIG B&W",
    10 => "JBIG Color",
    32773 => "PackBits",
    32946 => "Deflate",
    34892 => "Lossy JPEG",
    52546 => "JPEG XL",
)

const PHOTOMETRIC_NAMES = Dict{Int, String}(
    0 => "WhiteIsZero",
    1 => "BlackIsZero",
    2 => "RGB",
    3 => "Palette Color",
    4 => "Transparency Mask",
    5 => "CMYK",
    6 => "YCbCr",
    8 => "CIELab",
    9 => "ICCLab",
    10 => "ITULab",
    32803 => "CFA (Color Filter Array)",
    32844 => "LinearLogL",
    32845 => "LinearLogLuv",
    34892 => "LinearRaw",
    51177 => "Depth",
    52527 => "SemanticMask",
)

const ORIENTATION_NAMES = Dict{Int, String}(
    1 => "Horizontal (normal)",
    2 => "Mirror horizontal",
    3 => "Rotate 180",
    4 => "Mirror vertical",
    5 => "Mirror horizontal and rotate 270 CW",
    6 => "Rotate 90 CW",
    7 => "Mirror horizontal and rotate 90 CW",
    8 => "Rotate 270 CW",
)

const RESOLUTION_UNIT_NAMES = Dict{Int, String}(
    1 => "None",
    2 => "Inches",
    3 => "Centimeters",
)

const PLANAR_CONFIG_NAMES = Dict{Int, String}(
    1 => "Chunky",
    2 => "Planar",
)

const EXPOSURE_PROGRAM_NAMES = Dict{Int, String}(
    0 => "Not Defined",
    1 => "Manual",
    2 => "Program AE",
    3 => "Aperture-priority AE",
    4 => "Shutter speed priority AE",
    5 => "Creative (Slow speed)",
    6 => "Action (High speed)",
    7 => "Portrait",
    8 => "Landscape",
)

const METERING_MODE_NAMES = Dict{Int, String}(
    0 => "Unknown",
    1 => "Average",
    2 => "Center-weighted average",
    3 => "Spot",
    4 => "Multi-spot",
    5 => "Multi-segment",
    6 => "Partial",
    255 => "Other",
)

const COLOR_SPACE_NAMES = Dict{Int, String}(
    1 => "sRGB",
    2 => "Adobe RGB",
    65535 => "Uncalibrated",
)

const PREVIEW_COLOR_SPACE_NAMES = Dict{Int, String}(
    0 => "Unknown",
    1 => "Gray Gamma 2.2",
    2 => "sRGB",
    3 => "Adobe RGB",
    4 => "ProPhoto RGB",
)

# EXIF LightSource / DNG CalibrationIlluminant => (Name, CCT in Kelvin)
const ILLUMINANT_INFO = Dict{Int, Tuple{String, Float64}}(
    0 => ("Unknown", 5500.0),
    1 => ("Daylight", 5500.0),
    2 => ("Fluorescent", 4200.0),
    3 => ("Tungsten (Incandescent)", 2856.0),
    4 => ("Flash", 5500.0),
    9 => ("Fine Weather", 5500.0),
    10 => ("Cloudy Weather", 6500.0),
    11 => ("Shade", 7500.0),
    12 => ("Daylight Fluorescent", 6400.0),
    13 => ("Day White Fluorescent", 5000.0),
    14 => ("Cool White Fluorescent", 4150.0),
    15 => ("White Fluorescent", 3500.0),
    16 => ("Warm White Fluorescent", 2950.0),
    17 => ("Standard Light A", 2856.0),
    18 => ("Standard Light B", 4874.0),
    19 => ("Standard Light C", 6774.0),
    20 => ("D55", 5503.0),
    21 => ("D65", 6504.0),
    22 => ("D75", 7504.0),
    23 => ("D50", 5003.0),
    24 => ("ISO Studio Tungsten", 3200.0),
    255 => ("Other", 5500.0),
)

function illuminant_name(id::Integer)::String
    return get(ILLUMINANT_INFO, Int(id), ("Illuminant($(id))", 5500.0))[1]
end

function illuminant_cct(id::Integer)::Float64
    return get(ILLUMINANT_INFO, Int(id), ("Illuminant($(id))", 5500.0))[2]
end

const CFA_COLOR_NAMES = Dict{UInt8, String}(
    0x00 => "R",
    0x01 => "G",
    0x02 => "B",
    0x03 => "C",
    0x04 => "M",
    0x05 => "Y",
    0x06 => "W",
)

function cfa_pattern_string(vals)::String
    io = IOBuffer()
    for v in vals
        print(io, get(CFA_COLOR_NAMES, UInt8(v), "?"))
    end
    return String(take!(io))
end

const DNG_OPCODE_NAMES = Dict{UInt32, String}(
    UInt32(1) => "WarpRectilinear",
    UInt32(2) => "WarpFisheye",
    UInt32(3) => "FixVignetteRadial",
    UInt32(4) => "FixBadPixelsConstant",
    UInt32(5) => "FixBadPixelsList",
    UInt32(6) => "TrimBounds",
    UInt32(7) => "MapTable",
    UInt32(8) => "MapPolynomial",
    UInt32(9) => "GainMap",
    UInt32(10) => "DeltaPerRow",
    UInt32(11) => "DeltaPerColumn",
    UInt32(12) => "ScalePerRow",
    UInt32(13) => "ScalePerColumn",
    UInt32(14) => "WarpRectilinear2",
)

function opcode_name(id::Integer)::String
    return get(DNG_OPCODE_NAMES, UInt32(id), "UnknownOpcode($(id))")
end

function compression_label(code::Integer)::String
    name = get(COMPRESSION_NAMES, Int(code), "Unknown")
    return "$(name) ($(Int(code)))"
end

function photometric_label(code::Integer)::String
    name = get(PHOTOMETRIC_NAMES, Int(code), "Unknown")
    return "$(name) ($(Int(code)))"
end

function orientation_label(code::Integer)::String
    name = get(ORIENTATION_NAMES, Int(code), "Unknown")
    return "$(name) ($(Int(code)))"
end

function new_subfile_type_label(code::Integer)::String
    c = Int(code)
    if c == 0
        return "Full-resolution image (0)"
    end
    flags = String[]
    (c & 1) != 0 && push!(flags, "Reduced-resolution")
    (c & 2) != 0 && push!(flags, "Single page")
    (c & 4) != 0 && push!(flags, "Transparency mask")
    (c & 8) != 0 && push!(flags, "Depth map")
    (c & 16) != 0 && push!(flags, "Enhanced")
    (c & 65536) != 0 && push!(flags, "Alternate")
    desc = isempty(flags) ? "Special" : join(flags, ", ")
    return "$(desc) ($(c))"
end

# ---------------------------------------------------------------------------
# Human-Readable Tag Value Formatter
# ---------------------------------------------------------------------------
function _format_num(x)::String
    if x isa AbstractFloat
        if !isfinite(x)
            return string(x)
        elseif abs(x - round(x)) < 1e-6 && abs(x) < 1e12
            return string(round(Int64, x))
        else
            return @sprintf("%.4g", Float64(x))
        end
    else
        return string(x)
    end
end

function format_tag_value(id::UInt16, namespace::Symbol, type_id::UInt16, count::UInt32, raw_value)::String
    raw_value === nothing && return ""

    # Special semantic formatters by tag ID
    if namespace === :tiff
        if id == 0x00fe && raw_value isa Integer
            return new_subfile_type_label(raw_value)
        elseif id == 0x0103 && raw_value isa Integer
            return compression_label(raw_value)
        elseif id == 0x0106 && raw_value isa Integer
            return photometric_label(raw_value)
        elseif id == 0x0112 && raw_value isa Integer
            return orientation_label(raw_value)
        elseif id == 0x011c && raw_value isa Integer
            return "$(get(PLANAR_CONFIG_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x0128 && raw_value isa Integer
            return "$(get(RESOLUTION_UNIT_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x828e && raw_value isa AbstractVector{<:Integer}
            return cfa_pattern_string(raw_value)
        elseif id in (0xc612, 0xc613) && raw_value isa AbstractVector{<:Integer} && length(raw_value) == 4
            return join(Int.(raw_value), ".")
        elseif id in (0xc65a, 0xc65b, 0xcd31) && raw_value isa Integer
            return "$(illuminant_name(raw_value)) ($(Int(raw_value)), $(round(Int, illuminant_cct(raw_value))) K)"
        elseif id == 0xc71a && raw_value isa Integer
            return "$(get(PREVIEW_COLOR_SPACE_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x02bc
            n = raw_value isa AbstractString ? ncodeunits(raw_value) : (raw_value isa AbstractVector ? length(raw_value) : Int(count))
            return "<XMP XML, $(n) bytes>"
        elseif id in (0xc740, 0xc741, 0xc74e)
            n = raw_value isa AbstractVector ? length(raw_value) : Int(count)
            return "<OpcodeList binary, $(n) bytes>"
        elseif id == 0xcd41
            return "<C2PA JUMBF Manifest Store, $(Int(count)) bytes>"
        elseif id in (0xc621, 0xc622, 0xc623, 0xc624, 0xc714, 0xc715) && raw_value isa AbstractVector{<:Real} && length(raw_value) == 9
            vals = [@sprintf("%.4f", Float64(v)) for v in raw_value]
            return "[$(vals[1]), $(vals[2]), $(vals[3]); $(vals[4]), $(vals[5]), $(vals[6]); $(vals[7]), $(vals[8]), $(vals[9])]"
        end
    elseif namespace === :exif
        if id == 0x829a && raw_value isa Real && raw_value > 0
            v = Float64(raw_value)
            if v < 0.5
                denom = round(Int, 1.0 / v)
                return "1/$(denom) s"
            else
                return @sprintf("%.3g s", v)
            end
        elseif id == 0x829d && raw_value isa Real
            return @sprintf("f/%.2g", Float64(raw_value))
        elseif id == 0x920a && raw_value isa Real
            return @sprintf("%.1f mm", Float64(raw_value))
        elseif id == 0x8822 && raw_value isa Integer
            return "$(get(EXPOSURE_PROGRAM_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x9207 && raw_value isa Integer
            return "$(get(METERING_MODE_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x9208 && raw_value isa Integer
            return "$(illuminant_name(raw_value)) ($(Int(raw_value)))"
        elseif id == 0xa001 && raw_value isa Integer
            return "$(get(COLOR_SPACE_NAMES, Int(raw_value), "Unknown")) ($(Int(raw_value)))"
        elseif id == 0x9000 && raw_value isa AbstractVector{UInt8}
            return String(copy(raw_value))
        elseif id == 0xa000 && raw_value isa AbstractVector{UInt8}
            return String(copy(raw_value))
        elseif id == 0x927c
            n = raw_value isa AbstractVector ? length(raw_value) : Int(count)
            return "<MakerNote, $(n) bytes>"
        end
    end

    # Generic formatting
    if raw_value isa AbstractString
        s = strip(replace(String(raw_value), '\0' => ""))
        return length(s) > 120 ? first(s, 117) * "..." : s
    elseif raw_value isa AbstractVector{UInt8}
        n = length(raw_value)
        if n <= 16
            return join([@sprintf("%02x", b) for b in raw_value], " ")
        else
            preview = join([@sprintf("%02x", b) for b in @view raw_value[1:8]], " ")
            return "<$(n) bytes: $(preview) ...>"
        end
    elseif raw_value isa AbstractVector
        n = length(raw_value)
        if n == 0
            return "[]"
        elseif n <= 12
            return "[" * join([_format_num(v) for v in raw_value], ", ") * "]"
        else
            head = join([_format_num(v) for v in @view raw_value[1:6]], ", ")
            return "[$(head), ... ($(n) values)]"
        end
    else
        return _format_num(raw_value)
    end
end
