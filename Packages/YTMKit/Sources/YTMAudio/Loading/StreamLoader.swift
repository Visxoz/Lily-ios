import Foundation
import os

/// Asks in ranges, as googlevideo throttles large ones, and on a refusal carries on from the same byte at a fresh URL
/// for the same file. The ranges follow `readPosition`, so a seek ahead is fetched next and the gaps after.
final class StreamLoader {
    static let rangeLength: Int64 = 1 << 20
    /// Cold-start paced ranges step 256 KiB, 512 KiB, 1 MiB so quick skips fetch less while keeping the 1 MiB boundary
    static let initialRangeLength: Int64 = 256 << 10
    static let secondRangeLength: Int64 = 512 << 10
    /// Playback byte past which read-ahead widens from 512 KiB to `playCushion`
    static let startThreshold: Int64 = 256 << 10
    /// Read-ahead kept until `burstAfter`, then the low-water mark that starts a refill
    static let playCushion: Int64 = 1_536 << 10
    /// Playback byte, a minute or two in, past which read-ahead refills in bursts, so an early skip costs no more
    static let burstAfter: Int64 = 2 << 20
    /// Refills end on multiples of this, so a settled song wakes the radio once or twice rather than every MiB
    static let refillLength: Int64 = 4 << 20
    static let pauseCushion: Int64 = 256 << 10
    /// Bytes pre-fetched for a queued next track until it starts decoding or playing
    static let upcomingLimit: Int64 = 1 << 20
    private static let maxRetries = 4
    static let retryDelay = Duration.milliseconds(500)
    static let maxRetryDelay = Duration.seconds(5)
    /// How long a connection that stops answering is retried, so one that comes back within it plays on.
    static let rideOut = Duration.seconds(60)
    /// Fresh URLs asked for in a row without a whole range arriving: one per plain-URL client in YTMCore, which this
    /// module can't see, and one for the token path; StreamRecoveryTests keeps the two in step.
    static let maxRefreshes = 3
    private static let replayLength: Int64 = 256 << 10
    static let warmLength: Int64 = 64 << 10
    /// How much of the first range has to land before we prefetch the next one, so the first chunk gets the full connection
    static let aheadAfter: Int64 = 256 << 10

    /// Its descriptor follows the file as a finished part becomes the cached file.
    let reader: FileHandle
    /// Where the reader wants bytes from, which the download fetches first: 0, or a seek point past the bytes held.
    var readPosition: Int64 = 0 {
        didSet { pace.setReadPosition(readPosition) }
    }
    private var held: HeldBlocks
    private(set) var isComplete: Bool
    private var item: AudioItem
    private let cache: AudioCache
    private var url: URL
    /// The headers of the client that gave `url`, as googlevideo checks them.
    private var headers: [String: String]
    /// The item's, or SABR's once a refresh finds only SABR serves the file
    private var fetch: AudioItem.Fetch?
    private var writer: FileHandle?
    private var part: URL?
    /// The first retry's wait, which later ones multiply: `retryDelay` but in tests
    private let baseRetryDelay: Duration
    let pace: Pace

    init(
        item: AudioItem,
        cache: AudioCache,
        paced: Bool = false,
        baseRetryDelay: Duration = StreamLoader.retryDelay
    ) throws(AudioFailure) {
        self.item = item
        self.cache = cache
        self.baseRetryDelay = baseRetryDelay
        url = item.url
        headers = item.headers
        fetch = item.fetch
        do {
            // A downloaded song plays from its own file, which the cache never holds.
            if let file = item.url.isFileURL ? item.url : cache.completeFile(for: item.cacheKey, length: item.contentLength) {
                reader = try FileHandle(forReadingFrom: file)
                held = HeldBlocks(total: try Int64(reader.seekToEnd()))
                held.put(at: 0, count: held.total)
                isComplete = true
                // So a copy kept before its record said what was asked, or asked as less, may then play with no request
                if !item.url.isFileURL, let record = item.record?() { AudioCache.restamp(record, on: file) }
            } else {
                let part = try cache.makePart(for: item.cacheKey)
                self.part = part
                writer = try FileHandle(forWritingTo: part)
                reader = try FileHandle(forReadingFrom: part)
                held = HeldBlocks(total: max(item.contentLength, 0))
                isComplete = false
            }
        } catch {
            throw .storage
        }
        pace = Pace(paced: paced, total: held.total)
        if !item.url.isFileURL { cache.hold(item.cacheKey) }
    }

    deinit {
        if let part, !isComplete {
            cache.discard(part)
        }
        if !item.url.isFileURL { cache.release(item.cacheKey) }
    }

    /// Opened the whole copy in the play cache, with nothing to download
    var playsCopy: Bool { part == nil && !item.url.isFileURL }

    /// The file's length, or 0 until a download of unknown length ends.
    var total: Int64 { held.total }
    /// Bytes on disk from the start of the file.
    var available: Int64 { held.runEnd(from: 0) }
    /// A long file sought past its start, which may play out on the seek run before the prefix, fetched last, arrives
    var skipsPrefix: Bool { held.total > HeldBlocks.skipPrefixOver && readPosition > HeldBlocks.skipPrefixAfter }

    func runEnd(from offset: Int64) -> Int64 {
        held.runEnd(from: offset)
    }

    func setPaced(_ paced: Bool) {
        pace.setPaced(paced)
    }

    func setPlaybackByte(_ byte: Int64) {
        pace.setPlaybackByte(byte)
    }

    func setPaused(_ paused: Bool) {
        pace.setPaused(paused)
    }

    func setUpcomingCap(_ cap: Int64?) {
        pace.setUpcomingCap(cap)
    }

    /// Raises the pacing floor so decoders needing headers, moov-at-end or unindexed seeks never starve
    func demand(upTo byte: Int64) {
        pace.demand(upTo: byte)
    }

    /// Updates stream address and headers when a warmed partial download is reopened with a fresh resolve
    func update(with fresh: AudioItem) {
        item = fresh
        url = fresh.url
        headers = fresh.headers
        // Keep a warmed fetch so its buffered segment remainder, continuation and cookie carry on
        if fetch == nil || fresh.fetch == nil {
            fetch = fresh.fetch
        }
    }

    /// Nil once complete or cancelled, `onBytes` in order, `onElsewhere` for the rest
    func run(
        isolation: isolated (any Actor)? = #isolation,
        source: any ByteSource,
        onBytes: (Data) -> Void = { _ in },
        onElsewhere: () -> Void = {}
    ) async -> AudioFailure? {
        if isComplete {
            return await replay(from: 0, upTo: total, onBytes)
        }
        // The start `warm` fetched, and any blocks a run cut short left, are on disk already.
        var delivered = available
        if delivered > 0, let failure = await replay(from: 0, upTo: delivered, onBytes) {
            return failure
        }
        var retries = 0
        // Kept apart, so a stray error once a lost connection is back gets its own tries.
        var drops = 0
        var refreshes = 0
        // From the first failure in a row, not the last byte: a phone back from a dead zone fails at once.
        var failingSince: ContinuousClock.Instant?
        // The range after the one arriving, asked for already so it follows with no round trip.
        var ahead: (start: Int64, bytes: AsyncThrowingStream<Data, any Error>)?
        // Only the very first cold range waits to prefetch the next one, later gap fills fire right away
        var cold = available == 0
        while total <= 0 || available < total {
            guard !Task.isCancelled else { return nil }
            let currentRead = readPosition
            guard let start = held.nextRange(readingAt: currentRead) else { break }
            let (allowed, shouldWait) = pace.decision(for: start)
            if shouldWait {
                ahead = nil
                await pace.wait { $0.readPosition == currentRead && $0.shouldWait(for: start) }
                continue
            }
            let paced = allowed < .max
            let isFetch = fetch != nil
            // A fetch isn't throttled, so it asks for the whole gap up to the pacing ceiling, floored to a normal range
            let end: Int64 = if isFetch, total > 0 {
                min(held.gapEnd(from: start), max(allowed, Self.rangeEnd(from: start, total: total, paced: paced)))
            } else {
                Self.rangeEnd(from: start, total: total, paced: paced)
            }
            let bytes = if let ahead, ahead.start == start {
                ahead.bytes
            } else {
                request(start..<end, from: source)
            }
            ahead = nil
            var deferAhead = false
            // A fetch's gap ends only at bytes held, so nothing follows it with no round trip
            if !isFetch, end < total, end < allowed {
                if cold {
                    deferAhead = true
                } else {
                    ahead = nextAhead(from: start, upTo: end, source: source)
                }
            }
            do {
                var at = start
                for try await data in bytes {
                    guard !Task.isCancelled else { return nil }
                    if at < end {
                        // Never past the range, as the block after it may be held already.
                        let piece = Int64(data.count) > end - at ? data.prefix(Int(end - at)) : data
                        try write(piece, at: at)
                        if !piece.isEmpty { cold = false }
                        if at == delivered {
                            onBytes(piece)
                            delivered += Int64(piece.count)
                        } else {
                            onElsewhere()
                        }
                        at += Int64(piece.count)
                        // A range that reaches blocks held already joins them to the bytes from the start.
                        if available > delivered {
                            if let failure = await replay(from: delivered, upTo: available, onBytes) {
                                return failure
                            }
                            delivered = available
                        }
                    }
                    // A fetch drains to EOF so SABR can finish its boundary segment and save its continuation
                    if !isFetch, at == end {
                        break
                    }
                    if at < end {
                        // A seek out of the range is fetched now, not once the range ends, the block keeps what it has.
                        // A fetch's gap counts as a megabyte on from where it is
                        if total > 0 {
                            let sameBlock = !isFetch && Int(max(readPosition, 0) / HeldBlocks.length) == Int(start / HeldBlocks.length)
                            if !sameBlock {
                                let range = !isFetch ? start..<end : at..<min(at + Self.rangeLength, end)
                                if held.nextRange(readingAt: readPosition).map({ !range.contains($0) }) ?? true {
                                    break
                                }
                            }
                        }
                        if deferAhead, at - start >= Self.aheadAfter {
                            deferAhead = false
                            if !pace.isPaced || end < pace.allowedEnd() {
                                ahead = nextAhead(from: at, upTo: end, source: source)
                            }
                        }
                    }
                }
                guard !Task.isCancelled else { return nil }
                guard at > start else { throw ByteSourceError.empty }
                if end == .max {
                    held.total = at
                }
                retries = 0
                drops = 0
                refreshes = 0
                failingSince = nil
            } catch {
                ahead = nil
                guard !Task.isCancelled else { return nil }
                if let failure = error as? AudioFailure {
                    return failure
                }
                // A range that broke off after some bytes still got somewhere: only a stretch with nothing gives up.
                let arrived = held.runEnd(from: start) > start
                if arrived {
                    retries = 0
                    drops = 0
                    failingSince = nil
                }
                if error as? ByteSourceError == .refused {
                    guard refreshes < Self.maxRefreshes, let fresh = await refreshed(again: refreshes > 0) else { return .refused }
                    refreshes += 1
                    url = fresh.url
                    headers = fresh.headers
                    fetch = fresh.fetch
                    continue
                }
                if Self.isConnection(error) {
                    let since = failingSince ?? .now
                    failingSince = since
                    // A host that won't answer at all is left at once for the second one YouTube names, as its web player does
                    if !arrived, fetch == nil, let second = Self.secondHost(url) {
                        Logger.audio.warning("A stream host is unreachable, trying its second one: \(Self.reason(error), privacy: .public)")
                        url = second
                        continue
                    }
                    guard let delay = Self.rideOutDelay(drops: drops, failingFor: .now - since, base: baseRetryDelay) else {
                        Logger.audio.warning("A download lost its connection for good: \(Self.reason(error), privacy: .public)")
                        return .dropped
                    }
                    drops += 1
                    Logger.audio.debug("Download lost its connection, retry \(drops): \(Self.reason(error), privacy: .public)")
                    try? await Task.sleep(for: delay)
                    continue
                }
                // A whole file for a range comes again on every retry, and a fetch has retried all it should
                guard retries < Self.maxRetries, error as? ByteSourceError != .notPartial, fetch == nil else {
                    Logger.audio.warning("A download failed after \(retries) retries: \(Self.reason(error), privacy: .public)")
                    return .download
                }
                retries += 1
                Logger.audio.debug("Download range failed, retry \(retries): \(Self.reason(error), privacy: .public)")
                try? await Task.sleep(for: baseRetryDelay * retries)
            }
        }
        try? writer?.close()
        writer = nil
        if let part {
            cache.commit(part, as: item.cacheKey, record: item.record?())
        }
        isComplete = true
        return nil
    }

    /// Ends on a megabyte, as a cut-off URL serves the first and refuses the rest, so the range after a warm-up's
    /// start must not run past it. Paced streams step 256 KiB, 512 KiB, 1 MiB first, unknown length asks to the end.
    static func rangeEnd(from start: Int64, total: Int64, paced: Bool = false) -> Int64 {
        guard total > 0 else { return .max }
        if paced, start < rangeLength {
            let boundary: Int64 = if start < initialRangeLength {
                initialRangeLength
            } else if start < secondRangeLength {
                secondRangeLength
            } else {
                rangeLength
            }
            return min(boundary, total)
        }
        return min((start / rangeLength + 1) * rangeLength, total)
    }

    /// Only a head start for `run`, so it never retries.
    func warm(isolation: isolated (any Actor)? = #isolation, source: any ByteSource) async {
        guard available == 0, total > 0 else { return }
        let isFetch = fetch != nil
        do {
            for try await data in request(0..<min(Self.warmLength, total), from: source) {
                guard !Task.isCancelled else { return }
                let room = Self.warmLength - available
                if room > 0 {
                    let piece = Int64(data.count) > room ? data.prefix(Int(room)) : data
                    try write(piece, at: available)
                }
                // A whole file answered in place of the range is too much for a warm-up, while a fetch finishes its segment
                if !isFetch, available >= Self.warmLength { return }
            }
        } catch {
            Logger.audio.debug("Could not warm a stream")
        }
    }

    private func nextAhead(
        from at: Int64, upTo end: Int64, source: any ByteSource
    ) -> (start: Int64, bytes: AsyncThrowingStream<Data, any Error>)? {
        // Dropped next time round should the reader have moved by then
        var after = held
        after.put(at: at, count: end - at)
        guard let next = after.nextRange(readingAt: readPosition) else { return nil }
        let paced = pace.isPaced
        if paced, pace.shouldWait(for: next) { return nil }
        return (next, request(next..<Self.rangeEnd(from: next, total: total, paced: paced), from: source))
    }

    private func request(_ range: Range<Int64>, from source: any ByteSource) -> AsyncThrowingStream<Data, any Error> {
        fetch?(range) ?? source.bytes(of: url, headers: headers, range: range)
    }

    /// Bytes that fail to be written are not counted, so a later range writes them again
    private func write(_ data: Data, at offset: Int64) throws(AudioFailure) {
        guard let writer, !data.isEmpty else { return }
        let fd = writer.fileDescriptor
        // Single pwrite syscall skips FileHandle's seek + write pair and Obj-C bridging per chunk
        let written = data.withUnsafeBytes { bytes -> Int in
            guard let base = bytes.baseAddress else { return 0 }
            var done = 0
            while done < bytes.count {
                let n = pwrite(fd, base + done, bytes.count - done, off_t(offset + Int64(done)))
                if n > 0 {
                    done += n
                } else if n == 0 || errno != EINTR {
                    return -1
                }
            }
            return done
        }
        guard written == data.count else { throw .storage }
        held.put(at: offset, count: Int64(data.count))
    }

    /// Bytes on disk, read without moving `reader`, which a replay may be part way through
    func bytes(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count >= 0 else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { readBytes(at: offset, count: count, into: $0) }
        return ok ? data : nil
    }

    /// Reads straight into a caller-owned buffer so seek runs avoid allocating and zeroing per pull
    func readBytes(at offset: Int64, count: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        guard offset >= 0, count >= 0, count <= buffer.count else { return false }
        if count == 0 { return true }
        guard let base = buffer.baseAddress else { return false }
        let fd = reader.fileDescriptor
        var done = 0
        while done < count {
            let n = pread(fd, base + done, count - done, off_t(offset + Int64(done)))
            if n > 0 {
                done += n
            } else if n == 0 || errno != EINTR {
                return false
            }
        }
        return true
    }

    /// Yields between pieces so commands can run.
    private func replay(
        isolation: isolated (any Actor)? = #isolation, from start: Int64, upTo end: Int64, _ onBytes: (Data) -> Void
    ) async -> AudioFailure? {
        // A loader kept from a download cut short left its reader where that replay stopped: the decoder reads with
        // pread, which never moves it.
        guard (try? reader.seek(toOffset: UInt64(start))) != nil else { return .damaged }
        var offset = start
        while offset < end {
            guard !Task.isCancelled else { return nil }
            guard let data = try? reader.read(upToCount: Int(min(Self.replayLength, end - offset))), !data.isEmpty else {
                return .damaged
            }
            onBytes(data)
            offset += Int64(data.count)
            await Task.yield()
        }
        return nil
    }

    /// Taken only if it serves the same encode, as the bytes already held must line up. A SABR address names no
    /// file, so `refresh` checks a fetch's itself.
    private func refreshed(
        isolation: isolated (any Actor)? = #isolation, again: Bool
    ) async -> AudioItem.Fresh? {
        do {
            let fresh = try await item.refresh(again)
            guard fresh.fetch != nil || Self.sameFile(url, fresh.url) else {
                Logger.audio.warning("A refreshed stream URL serves a different file")
                return nil
            }
            return fresh
        } catch {
            Logger.audio.warning("No fresh URL for a refused download")
            return nil
        }
    }

    /// The same format, of the same length, from the same encode.
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let first = parameters(a)
        let second = parameters(b)
        return first["itag"] != nil && AudioItem.fileParameters.allSatisfy { first[$0] == second[$0] }
    }

    /// The same googlevideo URL on the second server its `mn` names, numbered by `fvip`, nil without one or once there
    static func secondHost(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "https",
            let host = parts.host, host.hasSuffix(".googlevideo.com")
        else { return nil }
        let query = parameters(url)
        let names = query["mn", default: ""].split(separator: ",", omittingEmptySubsequences: false)
        guard names.count > 1, let server = query["fvip"] else { return nil }
        let name = names[1]
        // Checked, as they become the host
        guard name.hasPrefix("sn-"), name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
            !server.isEmpty, server.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        let next = "rr\(server)---\(name).googlevideo.com"
        guard next != host else { return nil }
        parts.host = next
        return parts.url
    }

    /// The wait before retrying after `drops` lost connections in a row, doubling, or nil once past `rideOut`.
    static func rideOutDelay(drops: Int, failingFor: Duration, base: Duration = StreamLoader.retryDelay) -> Duration? {
        failingFor < rideOut ? min(base * (1 << min(drops, 16)), maxRetryDelay) : nil
    }

    /// Whether the connection failed, rather than googlevideo answering with an error or bytes that don't fit:
    /// URLSession reports an answer's status through `ByteSourceError`.
    static func isConnection(_ error: any Error) -> Bool {
        (error as? URLError).map { $0.code != .cancelled } ?? false
    }

    /// Why a range failed, without the error itself: a URLError's description carries the stream URL.
    private static func reason(_ error: any Error) -> String {
        switch error {
        case let error as ByteSourceError: String(describing: error)
        case let error as URLError: "URLError \(error.code.rawValue)"
        default: "other"
        }
    }

    private static func parameters(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}

extension Logger {
    static let audio = Logger(subsystem: "Lily", category: "audio")
}
