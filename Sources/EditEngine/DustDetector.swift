import Foundation

/// Finds small, dark, round marks on smooth areas (sensor dust seen against sky, water, a studio backdrop) in a
/// small PERCEPTUAL (sRGB-gamma) bitmap. Pure CPU work over `RetouchSourceSearch.Bitmap` (row 0 = TOP), no Core Image,
/// so it is unit-testable with synthetic float bitmaps.
///
/// PIPELINE: luma -> large-window background (a median of 8 px block medians over an 11 x 11 block window, bilinearly
/// upsampled, so it follows gradients and vignettes) -> `D = background - luma` (positive = darker than its
/// surroundings) -> 3 x 3 mean of D (damps pixel noise) -> noise scale from a per-block MAD of that smoothed D ->
/// z = D / sigma -> 8-connected components of the pixels above the LOOSEST thresholds -> per-component shape,
/// ring-smoothness and chroma checks -> non-maximum suppression -> sorted by score.
///
/// SENSITIVITY: detection always runs at the loosest setting once; every candidate records the lowest sensitivity at
/// which it still passes the strength tests (`requiredSensitivity`), so `select` is a pure re-filter and a higher
/// sensitivity can only ADD candidates (a superset), never re-detect.
///
/// EVERY THRESHOLD BELOW IS A BY-EYE CONVENTION chosen on synthetic fixtures (smooth gradients, soft dark discs, seeded
/// noise, hair lines, a horizon step, a textured patch). None of them was tuned or validated on real photographs, and
/// no detection accuracy is claimed. Known limits: it proposes any small dark round thing (stars, birds, planes), and
/// it misses dust on texture, close to an edge, or close to the frame border.
enum DustDetector {
    struct Params: Equatable {
        /// 0...1. Higher finds weaker marks (and more false ones).
        var sensitivity: Double = defaultSensitivity

        init(sensitivity: Double = defaultSensitivity) {
            self.sensitivity = sensitivity.isFinite ? min(max(sensitivity, 0), 1) : defaultSensitivity
        }
    }

    struct Candidate: Equatable {
        /// Centre as fractions of the bitmap width / height, y UP (a `RetouchSpot`'s convention).
        var x: Double
        var y: Double
        /// Fraction of the short side, already inside `RetouchSpot.radiusRange`.
        var radius: Double
        /// Mean perceptual-luma darkening over the mark (0...1).
        var contrast: Double
        /// 0...1: how disc-like the mark is (1 = a filled circle).
        var roundness: Double
        /// Ranking value, higher = more convincing.
        var score: Double
        /// The lowest sensitivity (0...1) at which this candidate is offered.
        var requiredSensitivity: Double
    }

    // MARK: Constants (by eye, see the type doc)

    static let defaultSensitivity = 0.4
    /// Long side of the bitmap the Editor feeds the detector.
    static let detectionLongSide = 1024
    /// Largest dust radius considered, as a fraction of the short side.
    static let maxRadiusFraction = 0.02
    static let maxCandidates = 200

    private static let blockSize = 8
    private static let backgroundWindowBlocks = 11
    private static let sigmaFloor: Float = 0.004
    private static let looseZ: Float = 3.5
    private static let looseContrast: Float = 0.012
    private static let minArea = 3
    private static let maxAxisRatio = 2.0
    private static let minFill = 0.6
    private static let maxChromaShift: Float = 0.06
    private static let minRingCoverage = 0.6
    /// Existing spots / the frame edge: how far (in radii) a candidate must stay away.
    static let existingClearance = 2.5
    static let edgeClearance = 2.0

    /// Peak z needed at sensitivity `s`: 7.5 at 0 down to `looseZ` at 1.
    private static let peakZAtZero = 7.5, peakZSlope = 4.0
    private static let contrastAtZero = 0.045, contrastSlope = 0.03
    private static func requiredPeakZ(_ s: Double) -> Double { peakZAtZero - peakZSlope * s }
    /// Mean darkening needed at sensitivity `s`: 0.045 at 0 down to 0.015 at 1.
    private static func requiredContrast(_ s: Double) -> Double { contrastAtZero - contrastSlope * s }
    /// The inverses: the lowest sensitivity at which a measured peak z / mean darkening passes (may be < 0 or > 1).
    private static func sensitivity(forPeakZ z: Double) -> Double { (peakZAtZero - z) / peakZSlope }
    private static func sensitivity(forContrast c: Double) -> Double { (contrastAtZero - c) / contrastSlope }

    // MARK: Detection

    /// All candidates at the loosest sensitivity, best first. Empty for an unusable bitmap (nil, tiny, non-finite).
    static func detect(in bitmap: RetouchSourceSearch.Bitmap?) -> [Candidate] {
        guard let bitmap, bitmap.width >= 32, bitmap.height >= 32 else { return [] }
        let w = bitmap.width, h = bitmap.height
        guard bitmap.rgb.allSatisfy(\.isFinite) else { return [] }
        let n = w * h

        var luma = [Float](repeating: 0, count: n)
        for i in 0..<n {
            luma[i] = 0.2126 * bitmap.rgb[i * 3] + 0.7152 * bitmap.rgb[i * 3 + 1] + 0.0722 * bitmap.rgb[i * 3 + 2]
        }
        let background = backgroundImage(luma, w, h)
        var d = [Float](repeating: 0, count: n)
        for i in 0..<n { d[i] = background[i] - luma[i] }
        let ds = boxMean3(d, w, h)
        let (sigma, sigmaBW) = noiseScale(ds, w, h)

        // Components of the loosest mask.
        let minSide = Double(min(w, h))
        let maxRadiusPx = maxRadiusFraction * minSide
        let maxArea = Int((Double.pi * maxRadiusPx * maxRadiusPx).rounded(.up))
        var seen = [Bool](repeating: false, count: n)
        var stack = [Int]()
        var pixels = [Int]()
        var found = [Candidate]()

        for start in 0..<n where !seen[start] {
            guard isMasked(start, ds, sigma, sigmaBW, w) else { continue }
            seen[start] = true
            stack.removeAll(keepingCapacity: true)
            pixels.removeAll(keepingCapacity: true)
            stack.append(start)
            var oversize = false, touchesBorder = false
            while let p = stack.popLast() {
                if pixels.count <= maxArea { pixels.append(p) } else { oversize = true }
                let px = p % w, py = p / w
                if px == 0 || py == 0 || px == w - 1 || py == h - 1 { touchesBorder = true }
                for oy in -1...1 {
                    for ox in -1...1 where ox != 0 || oy != 0 {
                        let nx = px + ox, ny = py + oy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let q = ny * w + nx
                        if !seen[q], isMasked(q, ds, sigma, sigmaBW, w) {
                            seen[q] = true
                            stack.append(q)
                        }
                    }
                }
            }
            guard !oversize, !touchesBorder, pixels.count >= minArea else { continue }
            if let c = evaluate(pixels, bitmap: bitmap, luma: luma, ds: ds, sigma: sigma, sigmaBW: sigmaBW) {
                found.append(c)
            }
        }
        return suppressed(found, aspect: Double(w) / Double(h))
    }

    /// Convenience: detect, then filter at `params.sensitivity`.
    static func detect(in bitmap: RetouchSourceSearch.Bitmap?, params: Params, existing: [RetouchSourceSearch.Obstacle] = [],
                       limit: Int = maxCandidates) -> [Candidate] {
        let aspect = bitmap.map { Double($0.width) / Double($0.height) } ?? 1
        return select(detect(in: bitmap), sensitivity: params.sensitivity, existing: existing, aspect: aspect, limit: limit)
    }

    /// Pure re-filter: the candidates offered at `sensitivity`, best first, away from `existing` spots (2.5 radii of
    /// either) and from the frame edge (2 radii) in a frame of width / height `aspect`, at most `limit`. Monotonic: a larger sensitivity returns a superset
    /// when `existing` and `limit` are unchanged and `limit` does not bind.
    static func select(_ candidates: [Candidate], sensitivity: Double, existing: [RetouchSourceSearch.Obstacle] = [],
                       aspect: Double = 1, limit: Int = maxCandidates) -> [Candidate] {
        guard sensitivity.isFinite, limit > 0 else { return [] }
        let s = min(max(sensitivity, 0), 1)
        let k = scales(aspect)
        let live = existing.filter { $0.x.isFinite && $0.y.isFinite && $0.radius.isFinite }
        // Sorted best-first by `detect`; re-sort defensively so an arbitrary input order is also deterministic.
        let ordered = candidates.sorted(by: better)
        var out = [Candidate]()
        for c in ordered where c.requiredSensitivity <= s + 1e-12 {
            guard c.x.isFinite, c.y.isFinite, c.radius.isFinite else { continue }
            if nearFrameEdge(c, k) { continue }
            if live.contains(where: { clash(c, $0, k) }) { continue }
            out.append(c)
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: Pieces

    private static func better(_ a: Candidate, _ b: Candidate) -> Bool {
        if a.score != b.score { return a.score > b.score }
        if a.y != b.y { return a.y > b.y }
        return a.x < b.x
    }

    /// Fractions -> short-side units for a frame of width / height = `aspect`.
    private static func scales(_ aspect: Double) -> (x: Double, y: Double) {
        let a = aspect.isFinite && aspect > 0 ? aspect : 1
        return a >= 1 ? (a, 1) : (1, 1 / a)
    }

    private static func nearFrameEdge(_ c: Candidate, _ k: (x: Double, y: Double)) -> Bool {
        let margin = edgeClearance * c.radius
        return c.x * k.x < margin || (1 - c.x) * k.x < margin || c.y * k.y < margin || (1 - c.y) * k.y < margin
    }

    private static func clash(_ c: Candidate, _ o: RetouchSourceSearch.Obstacle, _ k: (x: Double, y: Double)) -> Bool {
        let dx = (c.x - o.x) * k.x, dy = (c.y - o.y) * k.y
        return (dx * dx + dy * dy).squareRoot() < existingClearance * (c.radius + o.radius)
    }

    private static func suppressed(_ list: [Candidate], aspect: Double) -> [Candidate] {
        let k = scales(aspect)
        var kept = [Candidate]()
        for c in list.sorted(by: better) {
            if kept.contains(where: {
                let dx = (c.x - $0.x) * k.x, dy = (c.y - $0.y) * k.y
                return (dx * dx + dy * dy).squareRoot() < 1.5 * (c.radius + $0.radius)
            }) { continue }
            kept.append(c)
            if kept.count >= maxCandidates { break }
        }
        return kept
    }

    private static func isMasked(_ i: Int, _ ds: [Float], _ sigma: [Float], _ sigmaBW: Int, _ w: Int) -> Bool {
        let v = ds[i]
        guard v >= looseContrast else { return false }
        return v / sigma[blockIndex(i, w, sigmaBW)] >= looseZ
    }

    @inline(__always)
    private static func blockIndex(_ i: Int, _ w: Int, _ bw: Int) -> Int {
        ((i / w) / blockSize) * bw + (i % w) / blockSize
    }

    /// Checks a component and builds its candidate (nil = rejected).
    private static func evaluate(
        _ pixels: [Int], bitmap: RetouchSourceSearch.Bitmap, luma: [Float], ds: [Float], sigma: [Float], sigmaBW: Int
    ) -> Candidate? {
        let w = bitmap.width, h = bitmap.height
        let minSide = Double(min(w, h))
        let area = Double(pixels.count)
        var sx = 0.0, sy = 0.0, peakZ: Float = 0, sumD = 0.0
        for p in pixels {
            sx += Double(p % w); sy += Double(p / w)
            peakZ = max(peakZ, ds[p] / sigma[blockIndex(p, w, sigmaBW)])
            sumD += Double(ds[p])
        }
        let cx = sx / area, cy = sy / area
        var mxx = 0.0, myy = 0.0, mxy = 0.0
        for p in pixels {
            let dx = Double(p % w) - cx, dy = Double(p / w) - cy
            mxx += dx * dx; myy += dy * dy; mxy += dx * dy
        }
        // A single pixel's own extent (1/12) keeps tiny components from having a zero minor axis.
        mxx = mxx / area + 1.0 / 12; myy = myy / area + 1.0 / 12; mxy /= area
        let tr = mxx + myy, det = mxx * myy - mxy * mxy
        let disc = max(tr * tr / 4 - det, 0).squareRoot()
        let l1 = tr / 2 + disc, l2 = max(tr / 2 - disc, 1e-9)
        let axisRatio = (l1 / l2).squareRoot()
        guard axisRatio <= maxAxisRatio else { return nil }
        // A uniform ellipse has area pi * a * b with a = 2 sqrt(l1), b = 2 sqrt(l2).
        let fill = min(area / (Double.pi * 4 * (l1 * l2).squareRoot()), 1)
        guard fill >= minFill else { return nil }
        let rEq = (area / Double.pi).squareRoot()
        let contrast = sumD / area

        // Ring just outside the mark: smooth and flat (no texture, no edge).
        let inner = 1.5 * rEq + 1, outer = 2.5 * rEq + 2
        var ringCount = 0, ringTotal = 0
        var ringSum = 0.0, ringSq = 0.0
        var rc = [Float](repeating: 0, count: 3)
        let x0 = Int((cx - outer).rounded(.down)), x1 = Int((cx + outer).rounded(.up))
        let y0 = Int((cy - outer).rounded(.down)), y1 = Int((cy + outer).rounded(.up))
        for y in y0...y1 {
            for x in x0...x1 {
                let dx = Double(x) - cx, dy = Double(y) - cy
                let dist = (dx * dx + dy * dy).squareRoot()
                guard dist >= inner, dist <= outer else { continue }
                ringTotal += 1
                guard x >= 0, y >= 0, x < w, y < h else { continue }
                let v = Double(ds[y * w + x])
                ringCount += 1; ringSum += v; ringSq += v * v
                let sum = max(bitmap.rgb[(y * w + x) * 3] + bitmap.rgb[(y * w + x) * 3 + 1] + bitmap.rgb[(y * w + x) * 3 + 2], 1e-4)
                rc[0] += bitmap.rgb[(y * w + x) * 3] / sum
                rc[2] += bitmap.rgb[(y * w + x) * 3 + 2] / sum
            }
        }
        guard ringTotal > 0, Double(ringCount) / Double(ringTotal) >= minRingCoverage, ringCount >= 8 else { return nil }
        let ringMean = ringSum / Double(ringCount)
        let ringStd = max(ringSq / Double(ringCount) - ringMean * ringMean, 0).squareRoot()
        let localSigma = Double(sigma[blockIndex(Int(cy.rounded()) * w + Int(cx.rounded()), w, sigmaBW)])
        guard abs(ringMean) <= 0.35 * contrast + 2 * localSigma else { return nil }
        guard ringStd <= 0.4 * contrast + 2 * localSigma else { return nil }

        // Chroma: dust darkens without changing hue; a coloured dark object does not.
        var mr: Float = 0, mb: Float = 0
        for p in pixels {
            let sum = max(bitmap.rgb[p * 3] + bitmap.rgb[p * 3 + 1] + bitmap.rgb[p * 3 + 2], 1e-4)
            mr += bitmap.rgb[p * 3] / sum; mb += bitmap.rgb[p * 3 + 2] / sum
        }
        mr /= Float(pixels.count); mb /= Float(pixels.count)
        let shift = max(abs(mr - rc[0] / Float(ringCount)), abs(mb - rc[2] / Float(ringCount)))
        guard shift <= maxChromaShift else { return nil }

        // The lowest sensitivity at which both strength tests pass.
        let sZ = sensitivity(forPeakZ: Double(peakZ))
        let sC = sensitivity(forContrast: contrast)
        let required = max(0, sZ, sC)
        guard required <= 1 else { return nil }

        let radiusPx = rEq * 1.25 + 1.5
        guard radiusPx <= maxRadiusFraction * minSide * 1.5 else { return nil }
        let radius = min(max(radiusPx / minSide, RetouchSpot.radiusRange.lowerBound), RetouchSpot.radiusRange.upperBound)
        // Frame edge: the whole repair ring (2 radii) must fit inside the bitmap.
        let margin = edgeClearance * radiusPx
        guard cx >= margin, cy >= margin, Double(w) - cx >= margin, Double(h) - cy >= margin else { return nil }

        let roundness = fill / max(axisRatio, 1)
        return Candidate(
            x: (cx + 0.5) / Double(w), y: 1 - (cy + 0.5) / Double(h), radius: radius,
            contrast: contrast, roundness: roundness,
            score: min(Double(peakZ), 60) * roundness, requiredSensitivity: required)
    }

    // MARK: Image helpers

    private static func median(_ v: inout [Float]) -> Float {
        v.sort()
        return v[v.count / 2]
    }

    /// Large-window local background of `luma`.
    private static func backgroundImage(_ luma: [Float], _ w: Int, _ h: Int) -> [Float] {
        let bs = blockSize
        let bw = (w + bs - 1) / bs, bh = (h + bs - 1) / bs
        var blockMedian = [Float](repeating: 0, count: bw * bh)
        var scratch = [Float]()
        for by in 0..<bh {
            for bx in 0..<bw {
                scratch.removeAll(keepingCapacity: true)
                for y in (by * bs)..<min((by + 1) * bs, h) {
                    for x in (bx * bs)..<min((bx + 1) * bs, w) { scratch.append(luma[y * w + x]) }
                }
                blockMedian[by * bw + bx] = median(&scratch)
            }
        }
        let half = backgroundWindowBlocks / 2
        var grid = [Float](repeating: 0, count: bw * bh)
        for by in 0..<bh {
            for bx in 0..<bw {
                scratch.removeAll(keepingCapacity: true)
                for y in max(0, by - half)...min(bh - 1, by + half) {
                    for x in max(0, bx - half)...min(bw - 1, bx + half) { scratch.append(blockMedian[y * bw + x]) }
                }
                grid[by * bw + bx] = median(&scratch)
            }
        }
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let fy = min(max((Float(y) + 0.5) / Float(bs) - 0.5, 0), Float(bh - 1))
            let y0 = Int(fy), y1 = min(y0 + 1, bh - 1), ty = fy - Float(y0)
            for x in 0..<w {
                let fx = min(max((Float(x) + 0.5) / Float(bs) - 0.5, 0), Float(bw - 1))
                let x0 = Int(fx), x1 = min(x0 + 1, bw - 1), tx = fx - Float(x0)
                let top = grid[y0 * bw + x0] * (1 - tx) + grid[y0 * bw + x1] * tx
                let bottom = grid[y1 * bw + x0] * (1 - tx) + grid[y1 * bw + x1] * tx
                out[y * w + x] = top * (1 - ty) + bottom * ty
            }
        }
        return out
    }

    private static func boxMean3(_ v: [Float], _ w: Int, _ h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for oy in -1...1 {
                    for ox in -1...1 {
                        sum += v[min(max(y + oy, 0), h - 1) * w + min(max(x + ox, 0), w - 1)]
                    }
                }
                out[y * w + x] = sum / 9
            }
        }
        return out
    }

    /// Per-block noise scale (1.4826 * MAD of the smoothed difference image, 3 x 3 block mean, floored), so a textured
    /// area has a large scale and its weak marks are not believed. Returns the per-block array and its width.
    private static func noiseScale(_ ds: [Float], _ w: Int, _ h: Int) -> ([Float], Int) {
        let bs = blockSize
        let bw = (w + bs - 1) / bs, bh = (h + bs - 1) / bs
        var raw = [Float](repeating: 0, count: bw * bh)
        var scratch = [Float]()
        for by in 0..<bh {
            for bx in 0..<bw {
                scratch.removeAll(keepingCapacity: true)
                for y in (by * bs)..<min((by + 1) * bs, h) {
                    for x in (bx * bs)..<min((bx + 1) * bs, w) { scratch.append(ds[y * w + x]) }
                }
                let m = median(&scratch)
                for i in 0..<scratch.count { scratch[i] = abs(scratch[i] - m) }
                raw[by * bw + bx] = 1.4826 * median(&scratch)
            }
        }
        var out = [Float](repeating: 0, count: bw * bh)
        for by in 0..<bh {
            for bx in 0..<bw {
                var sum: Float = 0, count: Float = 0
                for y in max(0, by - 1)...min(bh - 1, by + 1) {
                    for x in max(0, bx - 1)...min(bw - 1, bx + 1) { sum += raw[y * bw + x]; count += 1 }
                }
                out[by * bw + bx] = max(sum / count, sigmaFloor)
            }
        }
        return (out, bw)
    }
}

/// The wording of the Retouch tab's detection summary row (pure, so it is tested).
enum DustCandidateSummary {
    /// "N candidates (M will fit)": `willFit` is what the spot limit leaves room for (never more than `candidates`).
    static func text(candidates: Int, willFit: Int) -> String {
        let n = max(candidates, 0)
        let fit = min(max(willFit, 0), n)
        let noun = n == 1 ? "candidate" : "candidates"
        return "\(n) \(noun) (\(fit) will fit)"
    }

    static let caption = "Finds small dark round marks on smooth areas such as sky. It will miss dust on texture, near edges, or near the frame border."
}
