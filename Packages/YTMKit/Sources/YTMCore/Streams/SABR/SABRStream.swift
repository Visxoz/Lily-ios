import Foundation
import os
import Synchronization

/// A SABR format read as its file's bytes: segments come by time, each naming its first byte, so a range is asked
/// for by the time of its first byte
final class SABRStream: Sendable {
    typealias Transport = @Sendable (URLRequest) -> AsyncThrowingStream<Data, any Error>
    typealias Reload = @Sendable () async throws -> (url: URL, details: SABRDetails)
    typealias Sleep = @Sendable (Duration) async throws -> Void
    /// A video's PO token, and dropping every token once googlevideo refuses them
    struct Tokens: Sendable {
        var token: @Sendable (String) async throws -> String = { try await POTokens.shared.token(for: $0) }
        var discard: @Sendable () async -> Void = { await POTokens.shared.discard() }
    }

    private static let log = Logger(subsystem: "Lily", category: "Streams")
    /// Asked this much early when guessing a byte's time, as starting a little before costs less than after
    static let lead: Int64 = 2000
    static let maxStalls = 3
    static let maxRestarts = 6
    static let maxBackoff = Duration.seconds(10)
    /// Cap on leftover bytes kept from the segment a short range stopped inside
    static let maxBuffered: Int64 = 512 << 10

    private struct Segment {
        let start: Int64
        let length: Int64
        let startMs: Int64
    }

    private struct Leftover {
        var start: Int64
        var data: Data
        var cursor = 0

        var available: Int { data.count - cursor }
        var end: Int64 { start + Int64(available) }
        var isEmpty: Bool { cursor >= data.count }

        mutating func take(from at: Int64, to end: Int64) -> Data? {
            guard at >= start, at < self.end, at < end else { return nil }
            let offset = cursor + Int(at - start)
            let count = Int(min(end, self.end) - at)
            let first = data.startIndex + offset
            let slice = count == data.count ? data : data[first..<(first + count)]
            cursor = offset + count
            start = at + Int64(count)
            return slice
        }
    }

    private struct Continuation {
        var run: SABRRequest.Run
        /// Byte offset immediately after `run`'s last segment
        var byteEnd: Int64
    }

    private struct State {
        var url: URL
        var details: SABRDetails
        var cookie: Data?
        var contexts = SABRContexts()
        var requests = 0
        /// Every segment seen, by sequence, so a seek's time comes from where the file's bytes really lie
        var segments: [Int64: Segment] = [:]
        /// Once seen, so a request past it says the file's start is held; until then it comes with every answer
        var initLength: Int64?
        var token: Data?
        /// Unread remainder of the segment a short range stopped inside
        var leftover: Leftover?
        /// Completed run kept across consecutive range calls so the first segment isn't downloaded twice
        var continuation: Continuation?
        /// Monotonic ID per `deliver` so a cancelled seek never overwrites a newer delivery's state
        var deliveryID: UInt64 = 0
    }

    private let state: Mutex<State>
    private let itag: Int
    private let length: Int64
    private let userAgent: String?
    private let transport: Transport
    private let tokens: Tokens
    private let sleep: Sleep
    private let reload: Reload

    init(
        stream: ResolvedStream, details: SABRDetails, transport: @escaping Transport = SABRStream.live, tokens: Tokens = Tokens(),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }, reload: @escaping Reload
    ) {
        state = Mutex(State(url: stream.url, details: details))
        itag = stream.itag
        length = stream.contentLength
        userAgent = stream.headers["User-Agent"]
        self.transport = transport
        self.tokens = tokens
        self.sleep = sleep
        self.reload = reload
    }

    /// The file's bytes in `range`, from its first byte exactly, its end clamped to the file's
    func bytes(_ range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let task = Task {
            do {
                try await deliver(range, to: continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func deliver(_ range: Range<Int64>, to output: AsyncThrowingStream<Data, any Error>.Continuation) async throws {
        var at = range.lowerBound
        let end = min(range.upperBound, length)
        guard at < end else { return }
        try Task.checkCancellation()
        // Serve any already-downloaded remainder from the previous range call first
        let (myID, carried): (UInt64, Data?) = state.withLock { state in
            state.deliveryID &+= 1
            let id = state.deliveryID
            guard var leftover = state.leftover, let slice = leftover.take(from: at, to: end) else {
                return (id, nil)
            }
            state.leftover = leftover.isEmpty ? nil : leftover
            return (id, slice)
        }
        if let carried, !carried.isEmpty {
            output.yield(carried)
            at += Int64(carried.count)
        }
        if at >= end { return }
        var (run, runByteEnd): (SABRRequest.Run?, Int64?) = state.withLock { state in
            guard state.deliveryID == myID else { return (nil, nil) }
            guard let continuation = state.continuation else {
                state.leftover = nil
                return (nil, nil)
            }
            // Resume after completed segments even if a drop landed partway into the next segment
            let continues = continuation.byteEnd == at
                || state.segments[continuation.run.last + 1].map {
                    $0.start == continuation.byteEnd && at > continuation.byteEnd && at < $0.start + $0.length
                } == true
            guard continues else {
                state.continuation = nil
                state.leftover = nil
                return (nil, nil)
            }
            return (continuation.run, continuation.byteEnd)
        }
        var playerMs = run?.endMs ?? startMs(for: at)
        var (stalls, restarts, rejections, reloads) = (0, 0, 0, 0)
        if state.withLock({ $0.token == nil }) { await takeToken() }
        while at < end {
            try Task.checkCancellation()
            let request = state.withLock { state in
                state.requests += 1
                let body = SABRRequest(
                    playerMs: playerMs, initialised: state.initLength.map { at >= $0 } ?? false, run: run, token: state.token, cookie: state.cookie,
                    contexts: state.contexts.sent, unsent: state.contexts.unsent
                ).body(itag: itag, details: state.details)
                return makeRequest(state.url, number: state.requests, body: body)
            }
            var answer = Answer()
            do {
                try await read(
                    request, deliveryID: myID, from: &at, to: end, run: &run, runByteEnd: &runByteEnd, answer: &answer, output: output
                )
            } catch SABRFailure.status(403) where reloads < 2 {
                // A lapsed address, which a fresh player answer replaces
                answer.reload = true
            } catch SABRFailure.status(let status) where HTTP.isTransient(status: status) {
                // Busy for a moment, so asked again after a pause that doubles, each a stall
                answer.backoffMs = 1000 << stalls
            }
            if at >= end { return }
            try Task.checkCancellation()
            if answer.progressed { reloads = 0 }
            if answer.reload {
                reloads += 1
                guard reloads <= 2 else { throw SABRFailure.refused }
                let (url, details) = try await reload()
                state.withLock { state in
                    state.url = url
                    state.details = details
                    state.cookie = nil
                    state.contexts = SABRContexts()
                    if state.deliveryID == myID {
                        state.continuation = nil
                        state.leftover = nil
                    }
                }
                continue
            }
            if let earlier = answer.restart {
                restarts += 1
                guard restarts <= Self.maxRestarts else { throw SABRFailure.stalled }
                playerMs = earlier
                run = nil
                runByteEnd = nil
                state.withLock { state in
                    guard state.deliveryID == myID else { return }
                    state.continuation = nil
                    state.leftover = nil
                }
                continue
            }
            if answer.rejected {
                rejections += 1
                guard rejections < 3 else {
                    await tokens.discard()
                    throw SABRFailure.refused
                }
                // A second refusal drops the run's tokens, and with no fresh one asking again is pointless
                if rejections == 2 { await tokens.discard() }
                guard await takeToken() else { throw SABRFailure.refused }
            } else if answer.pending, state.withLock({ $0.token == nil }) {
                await takeToken()
            }
            stalls = answer.progressed ? 0 : stalls + 1
            guard stalls <= Self.maxStalls else { throw SABRFailure.stalled }
            if let run { playerMs = run.endMs }
            if answer.backoffMs > 0 { try await sleep(min(.milliseconds(answer.backoffMs), Self.maxBackoff)) }
        }
    }

    /// What one answer said beside its media
    private struct Answer {
        var progressed = false
        var backoffMs: Int64 = 0
        var restart: Int64?
        var pending = false
        var rejected = false
        var reload = false
    }

    /// Passes on the bytes from `at` as they arrive, finishing the boundary segment so its remainder and `run` carry over
    private func read(
        _ request: URLRequest, deliveryID: UInt64, from at: inout Int64, to end: Int64,
        run: inout SABRRequest.Run?, runByteEnd: inout Int64?, answer: inout Answer,
        output: AsyncThrowingStream<Data, any Error>.Continuation
    ) async throws {
        var reader = UMPReader()
        var segments: [Int: (header: MediaHeader, received: Int64)] = [:]
        var leftover: Leftover?
        var finishingId: Int?
        do {
            for try await chunk in transport(request) {
                try Task.checkCancellation()
                reader.append(chunk)
                while let part = try reader.next() {
                    switch part.type {
                    case SABRPart.mediaHeader:
                        guard let header = MediaHeader(part.payload), header.itag == itag else { continue }
                        if at >= end {
                            saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
                            return
                        }
                        state.withLock { state in
                            if header.isInitialisation {
                                state.initLength = header.length
                            } else if let sequence = header.sequence {
                                state.segments[sequence] = Segment(start: header.start, length: header.length, startMs: header.startMs)
                            }
                        }
                        // Started past the byte wanted: asked again from earlier, guessed back from this segment, the rest unread
                        if !header.isInitialisation, header.start > at {
                            answer.restart = startMs(for: at)
                            return
                        }
                        segments[header.id] = (header, 0)
                    case SABRPart.media:
                        var index = part.payload.startIndex
                        guard let id = UMPReader.varint(part.payload, &index), var segment = segments[id] else { continue }
                        let media = part.payload[index...]
                        let position = segment.header.start + segment.received
                        let (nextReceived, overflow) = segment.received.addingReportingOverflow(Int64(media.count))
                        guard !overflow, nextReceived <= segment.header.length else { throw SABRFailure.malformed }
                        segment.received = nextReceived
                        segments[id] = segment
                        if at < end {
                            guard position <= at else { throw SABRFailure.malformed }
                            let skip = at - position
                            if skip < Int64(media.count) {
                                let take = min(Int64(media.count), end - position)
                                output.yield(media.dropFirst(Int(skip)).prefix(Int(take - skip)))
                                at = position + take
                                answer.progressed = true
                                if at >= end {
                                    finishingId = id
                                    if take < Int64(media.count) {
                                        let extra = media.dropFirst(Int(take))
                                        let keep = Int(min(Int64(extra.count), Self.maxBuffered))
                                        if keep > 0 { leftover = Leftover(start: end, data: Data(extra.prefix(keep))) }
                                    }
                                    if Int64(leftover?.available ?? 0) >= Self.maxBuffered {
                                        saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
                                        return
                                    }
                                }
                            }
                        } else if id == finishingId {
                            let expected = leftover?.end ?? end
                            guard position == expected, Int64(leftover?.available ?? 0) + Int64(media.count) <= Self.maxBuffered else {
                                saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
                                return
                            }
                            if leftover == nil {
                                leftover = Leftover(start: end, data: Data(media))
                            } else {
                                leftover?.data.append(contentsOf: media)
                            }
                        }
                    case SABRPart.mediaEnd:
                        var index = part.payload.startIndex
                        guard let id = UMPReader.varint(part.payload, &index), let segment = segments.removeValue(forKey: id) else { continue }
                        guard segment.received == segment.header.length else { throw SABRFailure.malformed }
                        if let sequence = segment.header.sequence {
                            let finish = segment.header.startMs + segment.header.durationMs
                            let segmentEnd = segment.header.start + segment.header.length
                            // Only a segment past the run counts, so one sent again can't hold off a stall
                            if var held = run, sequence == held.last + 1 {
                                held.last = sequence
                                held.endMs = finish
                                run = held
                                runByteEnd = segmentEnd
                                answer.progressed = true
                            } else if run.map({ sequence > $0.last }) ?? true {
                                run = SABRRequest.Run(first: sequence, last: sequence, startMs: segment.header.startMs, endMs: finish)
                                runByteEnd = segmentEnd
                                answer.progressed = true
                            }
                        }
                        if at >= end, finishingId == nil || id == finishingId {
                            saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
                            return
                        }
                    case SABRPart.nextRequestPolicy:
                        let fields = Protobuf.fields(of: ArraySlice(part.payload)) ?? []
                        answer.backoffMs = Int64(clamping: Protobuf.varint(4, in: fields) ?? 0)
                        if let cookie = Protobuf.bytes(7, in: fields) { state.withLock { $0.cookie = Data(cookie) } }
                    case SABRPart.protectionStatus:
                        let status = Protobuf.fields(of: ArraySlice(part.payload)).flatMap { Protobuf.varint(1, in: $0) }
                        answer.pending = status == 2
                        answer.rejected = status == 3
                    case SABRPart.redirect:
                        let fields = Protobuf.fields(of: ArraySlice(part.payload)) ?? []
                        guard let address = Protobuf.bytes(1, in: fields).map({ String(decoding: $0, as: UTF8.self) }),
                              let url = URL(string: address), HTTP.isAllowed(url),
                              url.host().map({ HostAllowlist.isHost($0, within: "googlevideo.com") }) == true
                        else { throw SABRFailure.malformed }
                        state.withLock { $0.url = url }
                    case SABRPart.contextUpdate:
                        state.withLock { $0.contexts.update(part.payload) }
                    case SABRPart.contextPolicy:
                        state.withLock { $0.contexts.apply(policy: part.payload) }
                    case SABRPart.reloadPlayer:
                        answer.reload = true
                    case SABRPart.error:
                        throw SABRFailure.server
                    default:
                        continue
                    }
                }
            }
        } catch {
            // Keep any completed segments or valid leftover so retries resume cleanly
            let canSave = !(error is SABRFailure)
            if canSave, (run != nil && runByteEnd != nil) || (at >= end && leftover != nil) {
                saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
            }
            if at >= end, !(error is CancellationError) {
                return
            }
            throw error
        }
        if at >= end {
            saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
            return
        }
        // An answer ending part way through a part was cut off, which the loader rides out as a lost connection
        guard reader.isAtPartBoundary else {
            if run != nil, runByteEnd != nil {
                saveContinuation(run: run, byteEnd: runByteEnd, leftover: leftover, deliveryID: deliveryID)
            }
            throw URLError(.networkConnectionLost)
        }
    }

    private func saveContinuation(run: SABRRequest.Run?, byteEnd: Int64?, leftover: Leftover?, deliveryID: UInt64) {
        guard !Task.isCancelled else { return }
        state.withLock { state in
            guard state.deliveryID == deliveryID else { return }
            state.leftover = leftover
            if let run, let byteEnd {
                state.continuation = Continuation(run: run, byteEnd: byteEnd)
            }
        }
    }

    /// The time `offset` plays at exactly when a known segment holds it, else a little before a guess at the file's
    /// average rate from the nearest segment after it
    private func startMs(for offset: Int64) -> Int64 {
        guard offset > 0 else { return 0 }
        // Only the neighbours matter, sorting a long episode here holds up every seek
        let (before, after, durationMs) = state.withLock { state in
            var before: Segment?, after: Segment?
            for segment in state.segments.values {
                if segment.start <= offset {
                    if let before, before.start > segment.start { continue }
                    before = segment
                } else {
                    if let after, after.start <= segment.start { continue }
                    after = segment
                }
            }
            return (before, after, state.details.durationMs)
        }
        if let before, offset < before.start + before.length { return before.startMs }
        func milliseconds(_ bytes: Int64) -> Int64 {
            Int64(clamping: Int128(bytes) * Int128(max(0, durationMs)) / Int128(max(1, length)))
        }
        let guess = after.map { $0.startMs - milliseconds($0.start - offset) } ?? milliseconds(offset)
        return guess > Self.lead ? guess - Self.lead : 0
    }

    /// Whether a token was had
    @discardableResult
    private func takeToken() async -> Bool {
        let videoId = state.withLock { $0.details.videoId }
        guard let token = try? await tokens.token(videoId) else {
            // A refused token is never sent again
            state.withLock { $0.token = nil }
            Self.log.info("\(videoId, privacy: .private): SABR goes on without a PO token")
            return false
        }
        state.withLock { $0.token = Data(base64URLEncoded: token) }
        return true
    }

    private func makeRequest(_ url: URL, number: Int, body: Data) -> URLRequest {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let kept = parts?.percentEncodedQueryItems?.filter { $0.name != "rn" } ?? []
        parts?.percentEncodedQueryItems = kept + [URLQueryItem(name: "rn", value: String(number))]
        var request = URLRequest(url: parts?.url ?? url)
        request.assumesHTTP3Capable = true
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.yt-ump", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// googlevideo over the session that ends a request only on silence, its connection errors left as they are so
    /// the loader rides them out
    static let live: Transport = { request in
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        guard let url = request.url, HTTP.isAllowed(url) else {
            continuation.finish(throwing: YTMError.blocked)
            return stream
        }
        let task = HTTP.clips.dataTask(with: request)
        task.delegate = ChunkDelegate(continuation: continuation)
        continuation.onTermination = { _ in task.cancel() }
        task.resume()
        return stream
    }
}

/// Passes on an answer's chunks, failing any status but 200
private final class ChunkDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    init(continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            continuation.finish(throwing: SABRFailure.status(status))
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        continuation.finish(throwing: error)
    }
}
