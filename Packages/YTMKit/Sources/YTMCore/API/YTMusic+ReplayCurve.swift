import Foundation

/// YouTube's most replayed heat map
public struct ReplayCurve: Equatable, Sendable {
    /// `count` evenly spaced values from 0 to 1
    public let intensities: [Double]
    /// Seconds to the most replayed stretch past the intro, nil if none stands out
    public let peak: Double?
}

extension ReplayCurve {
    static let count = 100
    /// Seconds, every play starts in the intro so it always leads and the peak is sought past it
    static let intro = 10.0
    private static let introShare = 0.05
    /// The peak's least rise over the dip before it, on YouTube's 0 to 1 scale
    static let rise = 0.1
    /// Trims YouTube's 450 KB answer to the heat map's 10 KB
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

        // From the dip before it, so a falling or flat curve has no peak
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
    /// From the web client as YouTube Music has none, unretried as it's asked again when shown
    @concurrent
    public func replayCurve(videoId: String) async throws -> ReplayCurve? {
        let next = try await innerTube.post(
            "next", body: ["videoId": videoId], client: .web, authenticated: false, retries: 0, fieldMask: ReplayCurve.fieldMask
        )
        return ReplayCurve(next: next)
    }
}
