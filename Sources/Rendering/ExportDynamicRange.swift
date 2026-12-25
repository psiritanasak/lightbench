import CoreGraphics
import CoreImage
import Foundation
import os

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
    /// An ordinary 8-bit SDR file (the same bytes as `.sdr` for the base image) PLUS an HDR gain map (ISO 21496-1, `GainMapExport`): SDR
    /// readers show the normal picture, HDR-aware ones (Photos, Quick Look) add the highlights above white. HEIC or JPEG, macOS 15+.
    case gainMap

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sdr: return "SDR"
        case .hdrPQ: return "HDR (PQ)"
        case .hdrHLG: return "HDR (HLG)"
        case .gainMap: return "HDR gain map (SDR compatible)"
        }
    }

    /// A 10-bit Rec.2100 file (PQ or HLG). The gain-map choice is NOT this: it is an 8-bit SDR file with an extra image.
    var isHDR: Bool { self == .hdrPQ || self == .hdrHLG }

    /// The output colour space of an HDR file; nil for SDR (the user's `ExportColorSpace` applies).
    var cgColorSpace: CGColorSpace? {
        switch self {
        case .sdr, .gainMap: return nil
        case .hdrPQ: return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        case .hdrHLG: return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        }
    }

    /// Factor applied to the linear values before the encode. 1: the measured placement of linear 1.0 is already 203 nits (see above).
    static let referenceWhiteScale: Float = 1

    /// DEFAULT hard ceiling of the largest linear BT.2020 channel written (the user can choose another, see `ceilingStopSteps`) (a multiple of SDR white). A BY-EYE CONVENTION, not a measured optimum: it
    /// keeps a blown-out sun from becoming thousands of nits. Measured effect: 4.0 decodes at 812.7 nits in PQ and at code 0.9677 in HLG
    /// (below its nominal peak), and a 4.0 ramp reads back within about 1% (PQ 3.967, HLG 3.990 at the ramp's end). No soft knee.
    /// The cap SCALES the whole pixel (`HDRPrepare.cikernel`), so hue and saturation survive: an (8, 4, 1) orange highlight stays orange at
    /// half the brightness it asked for, where per-channel clipping would give (4, 4, 1), a yellow. (The SDR export clips such a pixel to white.)
    static let headroomCeiling: Float = 4

    /// The user's ceiling choices, in STOPS above SDR white (ceiling = 2^stops): 2x, 2.8x, 4x (the default, today's file), 5.7x, 8x.
    static let ceilingStopSteps: [Double] = [1, 1.5, 2, 2.5, 3]
    static let defaultCeilingStops: Double = 2

    /// The largest choice offered for an encoding. MEASURED (`HDRCeilingProbeTests`, macOS 27, 2026-12-25), a ramp that peaks AT the ceiling:
    ///  - PQ reads back within about 2 % at every ceiling tried (2, 2.83, 4, 5.66, 8, 16): 8 -> 7.983 at the end of the ramp.
    ///  - HLG CLIPS: whatever the ceiling, the largest value that comes back is 4.926 (an 8.0 ramp reads 4.926 at its end and 4.926 at 6.0;
    ///    5.66 reads 4.926, 13 % low). 4.0 reads 3.990 and 2.83 reads 2.815. So HLG is offered only up to +2 stops (4x).
    ///  - Gain map: the ISO gain map recovers a 6.0 highlight under an 8.0 ceiling at 5.918 (1.4 % low) and a 3.0 one at 2.967; 16 behaves the
    ///    same, so it is offered up to +3 stops like PQ.
    /// The 3-stop (8x) PQ end is a by-eye convention, like the 4.0 default (no soft knee): 8x SDR white is about 1625 nits (COMPUTED as 8 x the measured 203 nits, not measured; 4.0 itself measured 812.7).
    static func maximumCeilingStops(for range: ExportDynamicRange) -> Double { range == .hdrHLG ? 2 : ceilingStopSteps.last ?? defaultCeilingStops }

    /// The steps offered for an HDR choice (empty for SDR, which has no ceiling).
    static func ceilingStopOptions(for range: ExportDynamicRange) -> [Double] {
        range == .sdr ? [] : ceilingStopSteps.filter { $0 <= maximumCeilingStops(for: range) }
    }

    /// `stops` as a usable choice: not finite -> the default; otherwise the nearest offered step, never above `range`'s maximum (nil range =
    /// the global grid, for decoding a stored value before the encoding is known).
    static func snappedCeilingStops(_ stops: Double, for range: ExportDynamicRange? = nil) -> Double {
        guard stops.isFinite else { return defaultCeilingStops }
        let limit = range.map { maximumCeilingStops(for: $0) } ?? (ceilingStopSteps.last ?? defaultCeilingStops)
        let allowed = ceilingStopSteps.filter { $0 <= limit }
        return allowed.min { abs($0 - stops) < abs($1 - stops) } ?? defaultCeilingStops
    }

    /// The linear cap for a choice: 2^stops (2 stops = 4.0 = `headroomCeiling`, exactly).
    static func ceiling(forStops stops: Double) -> Float { Float(pow(2, stops)) }

    /// "+2 stops (4x white)"; the default is marked.
    static func ceilingLabel(_ stops: Double) -> String {
        let times = pow(2, stops)
        let n = stops == stops.rounded() ? String(Int(stops)) : String(stops)
        let x = times == times.rounded() ? String(Int(times)) : String(format: "%.1f", times)
        return "+\(n) stops (\(x)x white)" + (stops == defaultCeilingStops ? " (default)" : "")
    }

    /// The largest finite half-float, the working format's limit (`HDRPrepare.cikernel` clamps to the same number).
    static let halfFloatMaximum: Float = 65504

    /// `image` prepared for the 10-bit encode, returned in the working (extended-linear sRGB) space: transparency flattened over black IN
    /// THE WORKING space, scaled to the reference white, converted to linear BT.2020 (the encoder's gamut), where `HDRPrepare.cikernel` clamps
    /// negatives to 0 and applies the hue-preserving cap, then converted back for the encoder.
    /// Negatives are clamped in BT.2020, NOT in sRGB: a Display P3 red is (1.225, -0.042, -0.020) in extended sRGB, and clamping there
    /// moved its decoded BT.2020 value from 0.754, 0.046, -0.001 to 0.767, 0.085, 0.020 (PROBE N; orange-shifted, narrower than the SDR P3
    /// file). Clamped in BT.2020 it decodes at 0.7575, 0.0456, 0.0000, the same as handing the encoder the unclamped values (it handles small
    /// negatives itself, by clipping at 0); the clamp stays so the encoder never sees a value outside what PQ/HLG can code.
    /// Not `flattenedOverBlack`: that blends in the OUTPUT-encoded values, which for PQ turns half-transparent white into 0.044
    /// instead of the 0.5 a linear blend gives (PROBE F), a visible darkening. An infinite extent is returned as is.
    static func prepared(_ image: CIImage, ceiling: Float = headroomCeiling) -> CIImage {
        let extent = image.extent
        if extent.isInfinite { return image }
        // Over opaque black the result already has alpha 1; `settingAlphaOne` is belt and braces.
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
        // Limit every channel to the half-float range BEFORE the matrix conversion: an infinite channel times a matrix coefficient of 0 is
        // NaN, which would turn the whole pixel black (a black hole in the brightest part of the picture).
        let half = CGFloat(halfFloatMaximum)
        out = out.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: -half, y: -half, z: -half, w: 0),
            "inputMaxComponents": CIVector(x: half, y: half, z: half, w: 1),
        ])
        guard let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
              let in2020 = out.matchedFromWorkingSpace(to: rec2020) else { return out.settingProperties(image.properties) }
        let limited: CIImage
        if let kernel = kernelProvider(),
           let result = kernel.apply(extent: extent, arguments: [in2020, ceiling]) {
            limited = result
        } else {
            // Kernel unavailable: per-channel clamp (hue is NOT preserved above the cap). Loud in a debug build, logged in a shipped one.
            Logger(subsystem: "com.photoapp.PhotoApp", category: "HDRExport").error("HDRPrepare.cikernel failed to load: HDR export falls back to a per-channel cap")
            if !suppressKernelFailureAssertion { assertionFailure("HDRPrepare.cikernel failed to load") }
            let cap = CGFloat(ceiling)
            limited = in2020.applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: cap, y: cap, z: cap, w: 1),
            ])
        }
        return (limited.matchedToWorkingSpace(from: rec2020) ?? limited).cropped(to: extent).settingProperties(image.properties)
    }

    /// Test hooks: the kernel source of `prepared`, and whether its absence trips `assertionFailure` (a test of the fallback sets both).
    nonisolated(unsafe) static var kernelProvider: () -> CIColorKernel? = { hdrPrepareKernel }
    nonisolated(unsafe) static var suppressKernelFailureAssertion = false

    /// `HDRPrepare.cikernel`; `nil` degrades to a per-channel clamp.
    private static let hdrPrepareKernel: CIColorKernel? = {
        guard let url = Bundle.main.url(forResource: "HDRPrepare", withExtension: "cikernel"),
              let source = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return CIColorKernel(source: source)
    }()
}

extension ExportSettings {
    /// These settings with a gain-map choice reset to SDR when this machine cannot write one for this format. `writable` is evaluated only
    /// when the settings actually use a gain map.
    func resolvingGainMap(writable: (ExportFormat) -> Bool) -> ExportSettings {
        guard usesGainMap, !writable(format) else { return self }
        var result = self
        result.dynamicRange = .sdr
        return result
    }

    /// These settings with a HDR choice reset to SDR when this machine cannot write HDR. `writable` is evaluated only when the settings
    /// actually use HDR (a rendered HEIC), so an SDR export never runs the probe.
    func resolvingHDR(writable: @autoclosure () -> Bool) -> ExportSettings {
        guard usesHDR, !writable() else { return self }
        var result = self
        result.dynamicRange = .sdr
        return result
    }
}
