import CryptoKit
import Foundation

/// SponsorBlock's kinds of part, by the names its API takes
public enum SegmentCategory: String, Codable, CaseIterable, Sendable {
    case musicOfftopic = "music_offtopic"
    case sponsor
    case selfpromo
    case interaction
    case intro
    case outro

    /// Non-music parts are asked for music videos, the rest for episodes
    package var forEpisodes: Bool { self != .musicOfftopic }
}

/// A part to skip, in seconds of the video it was fetched for
public struct SkipSegment: Codable, Equatable, Sendable {
    public let category: SegmentCategory
    public let start: Double
    public let end: Double
    /// The video's length when it was marked, nil if unsaid
    package let length: Double?
}

/// sponsor.ajay.app, its data shared under CC BY-NC-SA 4.0
enum SponsorBlock {
    static let host = "sponsor.ajay.app"
    /// Five hex digits cut bucket size ~90% while still hiding the video across 1,048,576 buckets
    static let prefixLength = 5

    /// Only the start of the ID's hash is sent, never the ID
    static func request(videoId: String, categories: Set<SegmentCategory>) -> URLRequest? {
        var address = URLComponents()
        address.scheme = "https"
        address.host = host
        address.path = "/api/skipSegments/" + SHA256.hash(data: Data(videoId.utf8)).hex.prefix(prefixLength)
        address.queryItems = categories.map(\.rawValue).sorted().map { URLQueryItem(name: "category", value: $0) }
            + [URLQueryItem(name: "actionType", value: "skip")]
        guard let url = address.url else { return nil }
        var request = URLRequest(url: url)
        // Nobody asked for it, so Low Data Mode keeps it back
        request.allowsConstrainedNetworkAccess = false
        request.assumesHTTP3Capable = true
        return request
    }

    /// This video's skips in order, overlaps kept apart as each kind may be turned off
    static func segments(in data: Data, videoId: String) throws -> [SkipSegment] {
        let video = try JSON(data: data).array.first { $0["videoID"].string == videoId }
        return (video?["segments"].array ?? []).compactMap { (item: JSON) -> SkipSegment? in
            let bounds = item["segment"].array
            guard (item["actionType"].string ?? "skip") == "skip", let category = item["category"].string.flatMap(SegmentCategory.init),
                  bounds.count == 2, let start = bounds[0].double, let end = bounds[1].double, start.isFinite, end.isFinite, start >= 0, start < end
            else { return nil }
            let length = item["videoDuration"].double.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
            return SkipSegment(category: category, start: start, end: end, length: length)
        }
        .sorted { $0.start < $1.start }
    }
}

extension [SkipSegment] {
    /// Overlaps as one, the first's kind named, so a skip never lands inside another part, in order as given
    package func joined() -> [SkipSegment] {
        var joined: [SkipSegment] = []
        for segment in self {
            if let last = joined.last, segment.start <= last.end {
                joined[joined.count - 1] = SkipSegment(category: last.category, start: last.start, end: Swift.max(last.end, segment.end), length: last.length)
            } else {
                joined.append(segment)
            }
        }
        return joined
    }
}

extension YTMusic {
    /// None known is empty, as the site answers that with a 404
    @concurrent
    public func skipSegments(videoId: String, categories: Set<SegmentCategory>) async throws -> [SkipSegment] {
        guard let request = SponsorBlock.request(videoId: videoId, categories: categories) else { return [] }
        do {
            return try SponsorBlock.segments(in: try await ThirdParty.shared.data(for: request), videoId: videoId)
        } catch let error as YTMError where error.status == 404 {
            return []
        }
    }
}
