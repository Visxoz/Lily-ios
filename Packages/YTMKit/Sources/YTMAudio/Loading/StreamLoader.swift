import Foundation
import os
import Synchronization

/// Asks in ranges, as googlevideo throttles large ones, and on a refusal carries on from the same byte at a fresh URL
/// for the same file. The ranges follow `readPosition`, so a seek ahead is fetched next and the gaps after.
final class StreamLoader {
    static let rangeLength: Int64 = 1 << 20
    /// A paused start holds less than a playing one, both stay inside the first megabyte
    static let initialRangeLength: Int64 = 256 << 10
    static let secondRangeLength: Int64 = 512 << 10
    /// Playback byte past which read-ahead leaves the 512 KiB start cap and refills in bursts
    static let startThreshold: Int64 = 256 << 10
    /// Low-water read-ahead cushion that triggers the next burst refill
    static let playCushion: Int64 = 1_536 << 10
    /// Refills end on multiples of this, so a settled song wakes the radio once or twice rather than every MiB
    static let refillLength: Int64 = 4 << 20
    static let pauseCushion = initialRangeLength
    /// Bytes pre-fetched for a queued next track until it starts decoding or playing
    static let upcomingLimit: Int64 = 1 << 20
    /// A pinned host isn't throttled, so its ranges run long to spare a round trip each megabyte
    static let pinnedRangeLength: Int64 = 8 << 20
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
    private var waitingForStart: AudioTransfers.File?
    /// Where the reader wants bytes from, which the download fetches first: 0, or a seek point past the bytes held.
    var readPosition: Int64 = 0 {
        didSet {
            pace.setReadPosition(readPosition)
            if oldValue != readPosition { waitingForStart?.wake(reader) }
        }
    }
    private var held: HeldBlocks
    private(set) var isComplete: Bool
    private var item: AudioItem
    private let cache: AudioCache
    /// Kept so a cached 302 edge URL that drops or refuses can fall back once before refreshing
    private var originalURL: URL
    private var url: URL
    private var redirected = false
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
        originalURL = item.url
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
        pace = Pace(paced: paced, eager: item.pinned != nil, total: held.total)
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
        setOrigin(fresh.url)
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
        saving: Bool = false,
        onBytes: (Data) -> Void = { _ in },
        onElsewhere: () -> Void = {},
        skipPayload: ((Int64) -> Int64)? = nil
    ) async -> AudioFailure? {
        if isComplete {
            return await replay(from: 0, upTo: total, onBytes, skipPayload: skipPayload)
        }
        let (transfers, key) = (item.transfers, item.cacheKey)
        let shared = transfers?.join(item)
        var waitUntil: ContinuousClock.Instant?
        var wakeUp: Task<Void, Never>?
        defer {
            wakeUp?.cancel()
            if shared != nil { transfers?.leave(key) }
        }
        // The start `warm` fetched, and any blocks a run cut short left, are on disk already.
        var delivered = available
        var lastPublished = delivered
        if delivered > 0 { shared?.publish(reader, through: delivered) }
        if delivered > 0, let failure = await replay(from: 0, upTo: delivered, onBytes) {
            return failure
        }
        if total <= 0 || available < total, let failure = await unreachable() { return failure }
        var retries = 0
        // Kept apart, so a stray error once a lost connection is back gets its own tries.
        var drops = 0
        var refreshes = 0
        // From the first failure in a row, not the last byte: a phone back from a dead zone fails at once.
        var failingSince: ContinuousClock.Instant?
        // The range after the one arriving, asked for already so it follows with no round trip.
        var ahead: Pending?
        // Give the first range and any retries a head start before asking for more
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
            let isFetch = fetch != nil
            var end = Self.rangeEnd(from: start, total: total, allowed: allowed)
            // A fetch isn't throttled, so it asks for the whole gap up to the pacing ceiling
            if isFetch, total > 0 {
                end = min(held.gapEnd(from: start), max(allowed, end))
            } else {
                end = pinnedEnd(end, from: start, allowed: allowed)
            }
            let fillingGap = saving && (ahead?.start ?? start) > start
            if fillingGap, let ahead { end = min(ahead.start, end) }
            let opening = !isFetch && start < Self.secondRangeLength ? shared : nil
            // A queued track can already be fetching the second half of its first block
            let plannedEnd = end == Self.secondRangeLength && end < allowed ? min(Self.rangeLength, total) : end
            if let opening, let pending = opening.waitForStart(reader, planned: start..<plannedEnd, until: waitUntil) {
                // Save can fetch the rest of this block while Play's first slice is on its way
                if saving, ahead == nil, pending.end <= Self.secondRangeLength, Self.secondRangeLength < total {
                    ahead = nextAhead(from: start, upTo: Self.secondRangeLength, keeping: nil, source: source)
                }
                // One timer for the whole start, so even a trickle of bytes can't hold up a play
                if waitUntil == nil {
                    let deadline = ContinuousClock.now + (saving ? .seconds(1) : .milliseconds(200))
                    waitUntil = deadline
                    wakeUp = Task { [reader] in
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        opening.wake(reader)
                    }
                }
                waitingForStart = opening
                var next = pending.event.makeAsyncIterator()
                _ = await next.next()
                waitingForStart = nil
                continue
            }
            if !(ahead?.start == start), !isFetch, let piece = shared?.read(from: start, upTo: end) {
                // Borrow bytes already on disk from a sibling transfer without opening a stream
                defer { opening?.endOpening(reader) }
                var chunk = piece
                if allowed < .max, start <= Self.initialRangeLength, start + Int64(chunk.count) > Self.initialRangeLength,
                   pace.shouldWait(for: Self.initialRangeLength) {
                    let keep = Int(Self.initialRangeLength - start)
                    if keep <= 0 { continue }
                    chunk = chunk.prefix(keep)
                }
                do {
                    try write(chunk, at: start)
                } catch {
                    return error
                }
                if available > lastPublished {
                    shared?.publish(reader, through: available)
                    lastPublished = available
                }
                cold = false
                if start == delivered {
                    onBytes(chunk)
                    delivered += Int64(chunk.count)
                } else {
                    onElsewhere()
                }
                if available > delivered {
                    if let failure = await replay(from: delivered, upTo: available, onBytes) {
                        return failure
                    }
                    delivered = available
                }
                retries = 0
                drops = 0
                refreshes = 0
                failingSince = nil
                if !fillingGap { ahead = nil }
                await Task.yield()
                continue
            }
            let bytes: AsyncThrowingStream<Data, any Error>
            let redirect: RedirectBox?
            // A pinned range is long enough that asking the next ahead, held unread in memory, isn't worth it
            let canPrefetch = !isFetch && item.pinned == nil && !fillingGap && end < total && end < allowed
            if let ahead, ahead.start == start {
                bytes = ahead.bytes
                redirect = ahead.redirect
            } else {
                let opened = request(start..<end, from: source)
                bytes = opened.bytes
                redirect = opened.redirect
            }
            var deferAhead = canPrefetch && (cold || (allowed < .max && start < Self.initialRangeLength))
            if !fillingGap {
                ahead = canPrefetch && !deferAhead ? nextAhead(from: start, upTo: end, keeping: ahead, source: source) : nil
            }
            do {
                defer { opening?.endOpening(reader) }
                var at = start
                var adoptedRedirect = false
                for try await data in bytes {
                    guard !Task.isCancelled else { return nil }
                    if at < end {
                        // A pause while the first bytes were on their way can still stop at the smaller cushion
                        if !isFetch, allowed < .max, at <= Self.initialRangeLength, end > Self.initialRangeLength,
                           Int64(data.count) >= Self.initialRangeLength - at, pace.shouldWait(for: Self.initialRangeLength) {
                            end = Self.initialRangeLength
                            if at == end { break }
                        }
                        // Never past the range, as the block after it may be held already.
                        let piece = Int64(data.count) > end - at ? data.prefix(Int(end - at)) : data
                        try write(piece, at: at)
                        if available > lastPublished {
                            shared?.publish(reader, through: available)
                            lastPublished = available
                        }
                        if !piece.isEmpty {
                            cold = false
                            if !adoptedRedirect {
                                adoptedRedirect = true
                                adoptRedirect(from: redirect)
                            }
                        }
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
                        // A pause stops a long pinned range where it is, rather than up to 8 MiB on
                        if item.pinned != nil, pace.shouldWait(for: at) {
                            end = at
                            break
                        }
                        // A seek out of the range is fetched now, not once the range ends, the block keeps what it has.
                        // A fetch's gap counts as a megabyte on from where it is
                        if total > 0 {
                            let sameBlock = !isFetch && Int(max(readPosition, 0) / HeldBlocks.length) == Int(start / HeldBlocks.length)
                            if !sameBlock {
                                // A seek over a megabyte ahead in a long range is fetched now, not read up to
                                let range = !isFetch && item.pinned == nil ? start..<end : at..<(at + min(end - at, Self.rangeLength))
                                if held.nextRange(readingAt: readPosition).map({ !range.contains($0) }) ?? true {
                                    break
                                }
                            }
                        }
                        if deferAhead, at - start >= Self.aheadAfter {
                            deferAhead = false
                            ahead = nextAhead(from: at, upTo: end, keeping: nil, source: source)
                        }
                    }
                }
                guard !Task.isCancelled else { return nil }
                // A pause cut the range to nothing before its first byte, so the pace wait takes over
                if end == start { continue }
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
                cold = true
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
                let sourceError = error as? ByteSourceError
                // Not the file the caller checked, which no retry can make it
                if sourceError == .notTheFile { return .damaged }
                if sourceError == .notPublic { return .notPublic }
                // A cached 302 edge URL may expire, drop or fail before its origin URL does, fall back once first
                if !arrived, fetch == nil, redirected {
                    resetRedirect(to: originalURL)
                    continue
                }
                if sourceError == .refused {
                    guard refreshes < Self.maxRefreshes, let fresh = await refreshed(again: refreshes > 0) else { return .refused }
                    refreshes += 1
                    setOrigin(fresh.url)
                    headers = fresh.headers
                    fetch = fresh.fetch
                    continue
                }
                // The system refusing a cheap-only item on mobile data won't pass, so recovery moves it at once
                if item.cheapOnly, (error as? URLError)?.networkUnavailableReason != nil {
                    Logger.audio.warning("A download isn't allowed on this network")
                    return .dropped
                }
                if Self.isConnection(error) {
                    // A vetted host that won't answer while the phone is online isn't ridden out, as its song has another stream
                    if item.pinned != nil, (error as? URLError)?.code != .notConnectedToInternet { return .dropped }
                    let since = failingSince ?? .now
                    failingSince = since
                    // A host that won't answer at all is left at once for the second one YouTube names, as its web player does
                    if !arrived, fetch == nil, let second = Self.secondHost(url) {
                        Logger.audio.warning("A stream host is unreachable, trying its second one: \(Self.reason(error), privacy: .public)")
                        resetRedirect(to: second)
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
                // Asking again won't fix an ignored or out of bounds range
                guard retries < Self.maxRetries, sourceError != .notPartial, sourceError != .status(416), fetch == nil else {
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
            if saving {
                guard cache.commit(part, as: item.cacheKey) else { return .storage }
                shared?.publish(reader, through: available, saved: true)
            } else {
                let record = item.record?()
                func finish(saved: Bool) {
                    if saved {
                        cache.discard(part)
                    } else {
                        cache.commit(part, as: key, record: record)
                    }
                }
                if let shared { shared.finishPlayback(finish) } else { finish(saved: false) }
            }
        }
        isComplete = true
        return nil
    }

    /// Take the start cushion in one go, then stay on megabyte boundaries as a cut-off URL only serves the first
    static func rangeEnd(from start: Int64, total: Int64, allowed: Int64 = .max) -> Int64 {
        guard total > 0 else { return .max }
        if start < secondRangeLength, allowed < .max {
            if start < initialRangeLength, allowed < secondRangeLength { return min(initialRangeLength, total) }
            return min(secondRangeLength, total)
        }
        return start + min(total - start, rangeLength - start % rangeLength)
    }

    /// Only a head start for `run`, so it never retries.
    func warm(isolation: isolated (any Actor)? = #isolation, source: any ByteSource) async {
        guard !Task.isCancelled, available == 0, total > 0 else { return }
        let isFetch = fetch != nil
        let end = min(Self.warmLength, total)
        do {
            if !isFetch, let active = item.transfers?.activeFile(for: item) {
                if let bytes = active.read(from: 0, upTo: end) { try write(bytes, at: 0) }
                return
            }
            guard await unreachable() == nil else { return }
            let opened = request(0..<end, from: source)
            var adoptedRedirect = false
            for try await data in opened.bytes {
                guard !Task.isCancelled else { return }
                let room = end - available
                if room > 0 {
                    let piece = Int64(data.count) > room ? data.prefix(Int(room)) : data
                    try write(piece, at: available)
                    if !adoptedRedirect, !piece.isEmpty {
                        adoptedRedirect = true
                        adoptRedirect(from: opened.redirect)
                    }
                }
                // A whole file answered in place of the range is too much for a warm-up, while a fetch finishes its segment
                if !isFetch, available >= end { return }
            }
        } catch {
            // A pinned warm-up that failed may have been refused its address after its bytes, so none is trusted
            if item.pinned != nil { held = HeldBlocks(total: held.total) }
            Logger.audio.debug("Could not warm a stream")
        }
    }

    /// Checked as each download opens, not each range: a pinned host re-pointed after the probe is left at once
    private func unreachable(isolation: isolated (any Actor)? = #isolation) async -> AudioFailure? {
        switch await item.pinned?.reachable() {
        case false?: .notPublic
        case nil where item.pinned != nil: .dropped
        default: nil
        }
    }

    private struct Pending {
        let start: Int64
        let bytes: AsyncThrowingStream<Data, any Error>
        let redirect: RedirectBox?
    }

    private func nextAhead(from at: Int64, upTo end: Int64, keeping pending: Pending?, source: any ByteSource) -> Pending? {
        guard !Task.isCancelled, let next = held.nextRange(readingAt: readPosition, afterFilling: at..<end) else { return nil }
        let (allowed, wait) = pace.decision(for: next)
        guard !wait, end < allowed else { return nil }
        // On a short reply we're just filling the gap before this request, it can carry on
        if let pending, pending.start == next { return pending }
        let limit = Self.rangeEnd(from: next, total: total, allowed: allowed)
        let opened = request(next..<limit, from: source)
        return Pending(start: next, bytes: opened.bytes, redirect: opened.redirect)
    }

    /// A pinned range runs on to the next bytes held, the pace's ceiling or `pinnedRangeLength`
    private func pinnedEnd(_ end: Int64, from start: Int64, allowed: Int64) -> Int64 {
        guard item.pinned != nil, total > 0 else { return end }
        return min(held.gapEnd(from: start), max(end, min(allowed, start + Self.pinnedRangeLength)))
    }

    /// Per-request slot so a failed warm-up or abandoned prefetch never poisons `url`
    private final class RedirectBox: Sendable {
        let target = Mutex<URL?>(nil)
    }

    private func setOrigin(_ fresh: URL) {
        originalURL = fresh
        resetRedirect(to: fresh)
    }

    private func resetRedirect(to target: URL) {
        url = target
        redirected = false
    }

    private func adoptRedirect(from box: RedirectBox?) {
        guard let box, let target = box.target.withLock({ $0 }), target != url else { return }
        url = target
        redirected = true
    }

    private func request(_ range: Range<Int64>, from source: any ByteSource) -> (bytes: AsyncThrowingStream<Data, any Error>, redirect: RedirectBox?) {
        if let fetch { return (fetch(range), nil) }
        let redirect = RedirectBox()
        let bytes = source.bytes(of: url, headers: headers, range: range, cheapOnly: item.cheapOnly, pinned: item.pinned) { target in
            redirect.target.withLock { $0 = target }
        }
        return (bytes, redirect)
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
    static func bytes(in reader: FileHandle, at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count >= 0 else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { readBytes(in: reader, at: offset, count: count, into: $0) }
        return ok ? data : nil
    }

    /// Reads straight into a caller-owned buffer so seek runs avoid allocating and zeroing per pull
    func readBytes(at offset: Int64, count: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        Self.readBytes(in: reader, at: offset, count: count, into: buffer)
    }

    private static func readBytes(in reader: FileHandle, at offset: Int64, count: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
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
        isolation: isolated (any Actor)? = #isolation, from start: Int64, upTo end: Int64,
        _ onBytes: (Data) -> Void, skipPayload: ((Int64) -> Int64)? = nil
    ) async -> AudioFailure? {
        guard end > start else { return nil }
        // A small first read often reaches mdat and lets the next one go straight to the index
        var size = skipPayload == nil ? Self.replayLength : Self.warmLength
        var piece = Data(count: Int(min(size, end - start)))
        var offset = start
        while offset < end {
            guard !Task.isCancelled else { return nil }
            let count = Int(min(size, end - offset))
            // Data makes a copy if the reader kept the previous piece
            if count != piece.count { piece.count = count }
            let read = piece.withUnsafeMutableBytes { readBytes(at: offset, count: count, into: $0) }
            guard read else { return .damaged }
            onBytes(piece)
            offset += Int64(count)
            size = Self.replayLength
            // Still read the last byte so a truncated file fails even when its last box is skipped
            if let skipPayload, offset < end {
                let skipped = skipPayload(end - offset - 1)
                guard skipped >= 0, skipped < end - offset else { return .damaged }
                offset += skipped
            }
            if offset < end { await Task.yield() }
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
            guard fresh.fetch != nil || Self.sameFile(originalURL, fresh.url) else {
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
    static func sameFile(_ a: URL, _ b: URL, length: Int64? = nil) -> Bool {
        let first = parameters(a)
        let second = parameters(b)
        if let length {
            guard first["clen"] == String(length), let stamp = first["lmt"].flatMap(UInt64.init), stamp > 0 else { return false }
        }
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
