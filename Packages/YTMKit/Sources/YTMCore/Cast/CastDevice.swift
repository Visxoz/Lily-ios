import Foundation
import Network
import Synchronization

/// A Cast device found on the local network
public struct CastDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// What it is, such as "Nest Hub", nil when it doesn't say or it's no more than the name
    public let model: String?
    let endpoint: NWEndpoint

    init?(_ result: NWBrowser.Result) {
        guard case .service(let service, _, _, _) = result.endpoint else { return nil }
        let txt: NWTXTRecord? = if case .bonjour(let record) = result.metadata { record } else { nil }
        // Not the record's "id", which another device could copy to take this one's place in the list
        id = service
        // The name people gave it
        let name = txt?["fn"] ?? service
        let model = txt?["md"]
        self.name = name
        self.model = model?.isEmpty == false && model != name ? model : nil
        endpoint = result.endpoint
    }

    /// Cast devices by name, kept up to date while iterated, browsing stops as the iteration does so it runs only
    /// while the picker shows
    public static func browse() -> AsyncStream<[CastDevice]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { found in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: NWParameters())
            let lastYielded = Mutex<[CastDevice]?>(nil)
            browser.browseResultsChangedHandler = { results, _ in
                // A device on two interfaces shows up twice
                var seen = Set<String>()
                let devices = results.compactMap(CastDevice.init)
                    .filter { seen.insert($0.id).inserted }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                let changed = lastYielded.withLock { previous in
                    guard previous != devices else { return false }
                    previous = devices
                    return true
                }
                if changed { found.yield(devices) }
            }
            found.onTermination = { _ in browser.cancel() }
            browser.start(queue: CastSession.queue)
        }
    }
}

/// A song as the Default Media Receiver plays it, straight from googlevideo
public struct CastItem: Sendable {
    let url: URL
    let contentType: String
    let title: String
    let artist: String
    let album: String?
    let artwork: URL?
    let duration: Double?

    /// Nil for a stream a receiver can't fetch by itself, such as SABR's with no plain URL or one off the allowlist
    public init?(track: Track, stream: ResolvedStream) {
        guard stream.sabr == nil, HTTP.isAllowed(stream.url) else { return nil }
        switch stream.codec {
        case .opus: contentType = "audio/webm"
        case .aac: contentType = "audio/mp4"
        case .flac, .alac: return nil
        }
        url = stream.url
        title = track.title
        artist = track.artistNames
        album = track.album?.name
        artwork = track.thumbnail.flatMap { ImagePipeline.requestURL($0, edge: Self.artworkEdge) }
        duration = track.seconds > 0 ? track.seconds : stream.duration
    }

    /// Whether `status` is about this song, told by the URL it went with so the URL itself stays in here
    public func isCurrent(in status: CastMediaStatus) -> Bool {
        status.contentId == url.absoluteString
    }

    /// Big enough for a TV's player screen
    private static let artworkEdge = 720

    /// A QueueItem, URL as contentId as every receiver reads it there, `autoplay` false loads it paused
    func json(autoplay: Bool = true) -> [String: Any] {
        var metadata: [String: Any] = ["metadataType": 3, "title": title, "artist": artist]
        if let album { metadata["albumName"] = album }
        if let artwork { metadata["images"] = [["url": artwork.absoluteString]] }
        var media: [String: Any] = [
            "contentId": url.absoluteString, "streamType": "BUFFERED", "contentType": contentType, "metadata": metadata,
        ]
        if let duration { media["duration"] = duration }
        return ["media": media, "autoplay": autoplay]
    }
}
