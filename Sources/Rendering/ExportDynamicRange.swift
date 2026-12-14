import CoreGraphics
import CoreImage
import Foundation

/// Whether a rendered HEIC export keeps the highlights above white (HDR) or is the ordinary 8-bit file (SDR, the default, today's
/// behaviour byte for byte). HDR is a SETTING of the HEIC format, not a format of its own: file name, extension, commit and batch
/// summary are the HEIC ones. Written as a 10-bit HEIC in Rec.2100 (BT.2020 primaries) with the PQ or HLG transfer.
///
/// Numbers in this file come from `HDRExportProbeTests` (macOS 27, 2026-12-14; the PROBE lines are printed by that file):
///  - PQ: extended-linear 1.0 decodes at code 0.5806 (10-bit 594) = 202.9 nits on the ST 2084 EOTF; 0.18 = 36.4 nits; 4.0 = 812.7 nits.
///  - HLG: 1.0 decodes at code 0.7498 (10-bit 767), the BT.2408 "75% = 203 nits" reference white; 4.0 = code 0.9677 (10-bit 990).
/// So CoreGraphics' conversion already places SDR white at the BT.2408 203 nits in both encodings and no pre-scale is needed
/// (`referenceWhiteScale` is 1). An SDR photo therefore looks like its SDR export on an HDR display.
enum ExportDynamicRange: String, CaseIterable, Identifiable, Sendable, Codable {
    case sdr, hdrPQ, hdrHLG

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sdr: return "SDR"
        case .hdrPQ: return "HDR (PQ)"
        case .hdrHLG: return "HDR (HLG)"
        }
    }

    var isHDR: Bool { self != .sdr }

    /// The output colour space of an HDR file; nil for SDR (the user's `ExportColorSpace` applies).
    var cgColorSpace: CGColorSpace? {
        switch self {
        case .sdr: return nil
        case .hdrPQ: return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        case .hdrHLG: return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        }
    }

    /// Factor applied to the linear values before the encode. 1: the measured placement of linear 1.0 is already 203 nits (see above).
    static let referenceWhiteScale: Float = 1

    /// Hard ceiling of the linear value written (a multiple of SDR white). A BY-EYE CONVENTION, not a measured optimum: it keeps a
    /// blown-out sun from becoming thousands of nits. Measured effect: 4.0 decodes at 812.7 nits in PQ and at code 0.9677 in HLG
    /// (below its nominal peak), and a 4.0 ramp reads back within about 1% (PQ 3.967, HLG 3.990 at the ramp's end). No soft knee.
    static let headroomCeiling: Float = 4

    /// `image` prepared for the 10-bit encode: transparency flattened over black IN THE WORKING (extended-linear) space with alpha 1,
    /// scaled to the reference white, and capped at `headroomCeiling`. Negative components (out-of-sRGB colours) are clamped to 0.
    /// Not `flattenedOverBlack`: that blends in the OUTPUT-encoded values, which for PQ turns half-transparent white into 0.044
    /// instead of the 0.5 a linear blend gives (PROBE F), a visible darkening. An infinite extent is returned as is.
    static func prepared(_ image: CIImage) -> CIImage {
        let extent = image.extent
        if extent.isInfinite { return image }
        var out = image.composited(over: CIImage(color: .black).cropped(to: extent)).settingAlphaOne(in: extent)
        if referenceWhiteScale != 1 {
            let s = CGFloat(referenceWhiteScale)
            out = out.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        }
        let ceiling = CGFloat(headroomCeiling)
        return out.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: ceiling, y: ceiling, z: ceiling, w: 1),
        ]).cropped(to: extent).settingProperties(image.properties)
    }
}
