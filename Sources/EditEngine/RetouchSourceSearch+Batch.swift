import Foundation

extension RetouchSourceSearch {
    /// The outcome of finding sources for a whole batch of detected dust candidates.
    struct BatchResult: Equatable {
        /// Ready-to-commit heal spots, in candidate order (best first).
        var spots: [RetouchSpot]
        /// Candidates dropped because no source fit (near the frame edge, or every position blocked).
        var droppedNoSource: Int
        /// Candidates not tried because the cap was already reached.
        var droppedOverCap: Int
    }

    /// Finds a source for each candidate (best first) and converts it to a heal spot (feather 0.5, opacity 1).
    /// Each accepted spot, and its source circle, becomes an obstacle for the next, and EVERY candidate is an obstacle for
    /// source selection too (a source must never land on another piece of dust). Candidates with no source are dropped and
    /// counted. At most `cap` spots (callers pass `EditState.maxRetouchSpots - existing.count`; a non-positive cap gives none).
    /// Non-finite candidates are dropped as "no source".
    static func bestSources(
        in bitmap: Bitmap, for candidates: [DustDetector.Candidate], existing: [RetouchSpot], cap: Int,
        allCandidates: [DustDetector.Candidate]? = nil
    ) -> BatchResult {
        var obstacles = existing.map { Obstacle(x: $0.x, y: $0.y, radius: $0.radius) }
        // Weaker dust the sensitivity filter hid is still dust: callers pass the FULL list so it is never picked as a source.
        let hidden = (allCandidates ?? []).filter { all in !candidates.contains(all) }
            .map { Obstacle(x: $0.x, y: $0.y, radius: $0.radius) }
        let candidateObstacles = candidates.map { Obstacle(x: $0.x, y: $0.y, radius: $0.radius) }
        let room = max(cap, 0)
        var spots = [RetouchSpot]()
        var noSource = 0
        var overCap = 0
        for (index, candidate) in candidates.enumerated() {
            if spots.count >= room {
                overCap = candidates.count - index
                break
            }
            var others = obstacles + hidden
            for (i, o) in candidateObstacles.enumerated() where i != index { others.append(o) }
            guard let found = bestSource(in: bitmap, x: candidate.x, y: candidate.y, radius: candidate.radius, avoiding: others)
            else {
                noSource += 1
                continue
            }
            var spot = RetouchSpot()
            spot.x = candidate.x
            spot.y = candidate.y
            spot.radius = min(max(candidate.radius, RetouchSpot.radiusRange.lowerBound), RetouchSpot.radiusRange.upperBound)
            spot.sourceDX = found.dx
            spot.sourceDY = found.dy
            spot.mode = .heal
            spot.feather = 0.5
            spot.opacity = 1
            guard spot.isFinite else { noSource += 1; continue }
            spots.append(spot)
            obstacles.append(Obstacle(x: spot.x, y: spot.y, radius: spot.radius))
            // The source circle's centre in the same fractions (the frame is not square, so convert via the bitmap).
            let w = Double(bitmap.width), h = Double(bitmap.height), side = Double(min(bitmap.width, bitmap.height))
            obstacles.append(Obstacle(x: spot.x + spot.sourceDX * side / w, y: spot.y + spot.sourceDY * side / h, radius: spot.radius))
        }
        return BatchResult(spots: spots, droppedNoSource: noSource, droppedOverCap: overCap)
    }
}
