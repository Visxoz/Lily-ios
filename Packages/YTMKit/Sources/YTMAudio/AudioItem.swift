import Foundation

public struct AudioItem: Sendable {
    /// URL parameters naming the file, its format, length and encode
    public static let fileParameters = ["itag", "clen", "lmt"]

    /// Stable for one entry of the queue, so events name the entry they concern.
    public let id: String
    public let url: URL
    public let headers: [String: String]
    /// 0 when the server did not say.
    public let contentLength: Int64
    /// Names the file in the disk cache, so the same encode plays from there next time.
    public let cacheKey: String
    package var transfers: AudioTransfers?
    /// A SABR stream's encode, as its address names none
    package var lastModified: UInt64?
    /// The correction to the reference loudness, turning down or up, applied only while the player normalises.
    public let loudnessDB: Float
    /// A fresh URL and headers for the same file, asked for when the old URL is refused part way through. Told
    /// whether the last fresh URL was refused too.
    public let refresh: @Sendable (_ again: Bool) async throws -> Fresh
    /// Asked once the file is cached whole, kept with it to replay without a stream
    public let record: (@Sendable () -> Data?)?
    public typealias Fetch = @Sendable (Range<Int64>) -> AsyncThrowingStream<Data, any Error>
    /// A fresh URL and headers for the same file, or its fetch when only SABR serves it now
    public typealias Fresh = (url: URL, headers: [String: String], fetch: Fetch?)

    /// Fetches the file's bytes in place of `url`, for SABR, which takes no byte ranges
    public let fetch: Fetch?
    /// The file's Automix analyses kept from an earlier play
    public let analyses: AutomixAnalyses?
    /// Handed the file's analyses each time one is made, to keep
    public let analysed: (@Sendable (AutomixAnalyses) -> Void)?
    /// Fetched only off cellular, hotspots and Low Data Mode, the system refusing it there
    public let cheapOnly: Bool
    /// Set for a host the caller vets that no fixed list covers, which is held to what the caller checked
    public let pinned: Pinned?

    /// Pins the host, through `admits` on every redirect, the length `total` on every range and the first bytes, `head`;
    /// the rest of the file goes unchecked, left to the reader's bounds and the decoder
    public struct Pinned: Sendable {
        public let admits: @Sendable (URL) -> Bool
        public let head: Data
        public let total: Int64
        /// Whether the host still resolves to public addresses as each download opens, nil if it can't tell
        public let reachable: @Sendable () async -> Bool?
        /// Each range's connected address, as metrics give it after; nil leaves it to the user's own proxy
        public let admitsAddress: (@Sendable (String) -> Bool)?

        public init(
            admits: @escaping @Sendable (URL) -> Bool, head: Data, total: Int64, reachable: @escaping @Sendable () async -> Bool?,
            admitsAddress: (@Sendable (String) -> Bool)?
        ) {
            self.admits = admits
            self.head = head
            self.total = total
            self.reachable = reachable
            self.admitsAddress = admitsAddress
        }
    }

    public init(
        id: String,
        url: URL,
        headers: [String: String],
        contentLength: Int64,
        cacheKey: String,
        loudnessDB: Float,
        refresh: @escaping @Sendable (_ again: Bool) async throws -> Fresh,
        record: (@Sendable () -> Data?)? = nil,
        fetch: Fetch? = nil,
        analyses: AutomixAnalyses? = nil,
        analysed: (@Sendable (AutomixAnalyses) -> Void)? = nil,
        cheapOnly: Bool = false,
        pinned: Pinned? = nil
    ) {
        self.id = id
        self.url = url
        self.headers = headers
        self.contentLength = contentLength
        self.cacheKey = cacheKey
        self.loudnessDB = loudnessDB
        self.record = record
        self.refresh = refresh
        self.fetch = fetch
        self.analyses = analyses
        self.analysed = analysed
        self.cheapOnly = cheapOnly
        self.pinned = pinned
    }

    var loudnessGain: Float { pow(10, loudnessDB / 20) }

    /// Whether bytes held of `earlier` are this file's too, false when nothing names the encode
    func continues(_ earlier: AudioItem) -> Bool {
        guard contentLength > 0, cacheKey == earlier.cacheKey, lastModified == earlier.lastModified else { return false }
        return lastModified == nil ? matchesFile(at: earlier.url, length: earlier.contentLength) : contentLength == earlier.contentLength
    }

    /// A fresh signature can point at the same bytes, even on another server
    func matchesFile(at address: URL, length: Int64) -> Bool {
        guard length == contentLength else { return false }
        if address == url { return true }
        return HTTPByteSource.isGooglevideoHTTPS(address) && HTTPByteSource.isGooglevideoHTTPS(url)
            && StreamLoader.sameFile(address, url, length: length)
    }
}

public enum AudioEvent: Sendable, Equatable {
    /// The first sound of an item started by `play`.
    case started(id: String)
    /// The next item became the one heard, with no gap or as a blend began.
    case advanced(id: String)
    /// The last item ended with nothing queued after it.
    case finished
    /// The item could not play, one queued by `setNext` is dropped and the current one ends with `finished` so the next loads afresh
    /// fromCopy when it played the copy in the play cache rather than streaming
    case failed(id: String, failure: AudioFailure, fromCopy: Bool = false)
    /// The item's download gave up on a connection that stopped answering; for the item queued by `setNext`, it was
    /// dropped as for `failed`.
    case dropped(id: String)
    /// The system withheld the output, as during a call, dropped as for `failed`
    case outputFailed(id: String)
    case buffering(Bool)
    /// A seek in the current item dropped the next one, which had already started following it; queue it again.
    case nextDropped
    /// The item ended before this loop's start, so the loop's gone
    case loopDropped(ClosedRange<Double>)
    /// Only while `reportsAutomix` is on, nil once nothing plays
    case automix(AutomixState?)
}
