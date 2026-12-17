import Foundation

/// YouTube's most replayed heat map
public struct ReplayCurve: Equatable, Sendable {
    /// `count` evenly spaced values from 0 to 1
    public let intensities: [Double]
    /// Seconds to the most replayed stretch past the intro, nil if none stands out
    public let peak: Double?
}

/// A part of an episode, named by its uploader or by YouTube
public struct Chapter: Equatable, Sendable {
    public let title: String
    /// Seconds, it runs to the next one's start
    public let start: Double
}

/// The heat map and chapters, one answer as they come without each other as often as with
public struct Markers: Equatable, Sendable {
    package static let empty = Markers(replays: nil, chapters: [])
    public let replays: ReplayCurve?
    /// In order, empty unless at least two
    public let chapters: [Chapter]
}

extension Markers {
    /// Trims YouTube's 450 KB answer to the heat map's few KB
    private static let heatmapFieldMask =
        "frameworkUpdates.entityBatchUpdate.mutations.payload.macroMarkersListEntity.markersList("
        + "markerType,markers(startMillis,durationMillis,intensityScoreNormalized))"

    private static let chaptersFieldMask =
        "playerOverlays.playerOverlayRenderer.decoratedPlayerBarRenderer.decoratedPlayerBarRenderer.playerBar"
        + ".multiMarkersPlayerBarRenderer.markersMap(key,value.chapters.chapterRenderer(title\(FieldMasks.textPlain),timeRangeStartMillis))"

    /// Heat map and chapters together
    private static let fieldMask = "\(heatmapFieldMask),\(chaptersFieldMask)"

    static func fieldMask(includeChapters: Bool) -> String {
        includeChapters ? fieldMask : heatmapFieldMask
    }

    init(next: JSON) {
        replays = ReplayCurve(next: next)
        let maps = next[
            "playerOverlays", "playerOverlayRenderer", "decoratedPlayerBarRenderer", "decoratedPlayerBarRenderer", "playerBar",
            "multiMarkersPlayerBarRenderer", "markersMap"
        ].array
        // The uploader's over YouTube's own
        let map = maps.first { $0["key"].string == "DESCRIPTION_CHAPTERS" } ?? maps.first { $0["key"].string == "AUTO_CHAPTERS" }
        let chapters: [Chapter] = (map?["value", "chapters"].array ?? []).compactMap { item in
            let chapter = item["chapterRenderer"]
            // Within an Int, as its time is shown as one
            guard let title = chapter["title"].text?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let start = chapter["timeRangeStartMillis"].double, (0..<Double(Int.max)).contains(start)
            else { return nil }
            return Chapter(title: title, start: start / 1000)
        }
        let ordered = zip(chapters, chapters.dropFirst()).allSatisfy { $0.start < $1.start }
        self.chapters = chapters.count > 1 && ordered ? chapters : []
    }
}

extension [Chapter] {
    /// The one playing at `time`, nil before the first
    public func index(at time: Double) -> Int? {
        lastIndex { $0.start <= time }
    }
}

extension ReplayCurve {
    static let count = 100
    /// Seconds, every play starts in the intro so it always leads and the peak is sought past it
    static let intro = 10.0
    private static let introShare = 0.05
    /// The peak's least rise over the dip before it, on YouTube's 0 to 1 scale
    static let rise = 0.1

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
    /// From the web client as YouTube Music has none, omitting chapters on plain songs so YouTube sends only the heat map
    @concurrent
    package func markers(videoId: String, includeChapters: Bool = true) async throws -> Markers {
        let key = APICache.MarkersKey(videoId: videoId, includeChapters: includeChapters)
        return try await apiCache.markers.value(for: key) { [innerTube] in
            let next = try await innerTube.post(
                "next", body: ["videoId": videoId], client: .web, authenticated: false,
                needsVisitorData: false, retries: 0, fieldMask: Markers.fieldMask(includeChapters: includeChapters)
            )
            return Markers(next: next)
        }
    }
}
