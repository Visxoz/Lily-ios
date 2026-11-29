import Foundation

/// YouTube's most replayed heat map, how often each stretch of the song is played again
public struct ReplayCurve: Equatable, Sendable {
    /// `count` of them, evenly spaced over the song, each from 0 to 1
    public let intensities: [Double]
    /// Start of the most replayed stretch after the intro in seconds, nil when nothing past it stands out
    public let peak: Double?
}

extension ReplayCurve {
    static let count = 100
    /// Every play starts at the intro so it always leads, hence the peak is sought after 10 s or 5 per cent of the song
    static let intro = 10.0
    static let introShare = 0.05
    /// How far above the dip before it the peak must be, on YouTube's scale of 0 to 1
    static let rise = 0.1
    /// Trims YouTube's answer of some 450 KB to the heat map's 10 KB
    static let fieldMask = "frameworkUpdates.entityBatchUpdate.mutations.payload.macroMarkersListEntity.markersList"

    /// Nil when YouTube has none, as for songs with few plays
    init?(next: JSON) {
        let list = next["frameworkUpdates", "entityBatchUpdate", "mutations"].array.lazy
            .map { $0["payload", "macroMarkersListEntity", "markersList"] }
            .first { $0["markerType"].string == "MARKER_TYPE_HEATMAP" }
        let markers: [(start: Double, end: Double, value: Double)] = (list?["markers"].array ?? []).compactMap { marker in
            guard let start = marker["startMillis"].double, let length = marker["durationMillis"].double, length > 0, (start + length).isFinite,
                  let value = marker["intensityScoreNormalized"].double, value.isFinite
            else { return nil }
            return (start / 1000, (start + length) / 1000, min(max(value, 0), 1))
        }
        guard let total = markers.last?.end, total > 0 else { return nil }

        var intensities: [Double] = []
        intensities.reserveCapacity(Self.count)
        var index = 0
        for bin in 0..<Self.count {
            let time = (Double(bin) + 0.5) * total / Double(Self.count)
            while index < markers.count - 1, markers[index].end <= time { index += 1 }
            intensities.append(markers[index].value)
        }
        self.intensities = intensities

        // Measured from the dip before it, so a curve that only falls from the intro or stays flat has no peak
        let skip = max(Self.intro, total * Self.introShare)
        var lowest = Double.infinity
        var best: (start: Double, value: Double)?
        for marker in markers where marker.start >= skip {
            lowest = min(lowest, marker.value)
            if marker.value - lowest >= Self.rise, marker.value > best?.value ?? 0 { best = (start: marker.start, value: marker.value) }
        }
        peak = best?.start
    }
}

extension YTMusic {
    /// From YouTube's website, as YouTube Music's answers have no heat map, and not retried as it's only decoration
    /// asked again when next shown
    @concurrent
    public func replayCurve(videoId: String) async throws -> ReplayCurve? {
        let next = try await innerTube.post(
            "next", body: ["videoId": videoId], client: .web, authenticated: false, retries: 0, fieldMask: ReplayCurve.fieldMask
        )
        return ReplayCurve(next: next)
    }
}
