import Foundation
import Synchronization
import Testing
@testable import YTMCore

private typealias P = Protobuf
private typealias W = UMPWriter

/// googlevideo for a synthetic file, an initialisation segment then numbered segments a second each, three an answer
/// from the time asked or on from the run held
private final class FakeGooglevideo: Sendable {
    static let itag = 251
    static let initLength = 100
    /// Four bytes a millisecond, so a mix-up of bytes and time shows
    static let segmentLength = 4_000
    static let segments = 10
    static let file = Data((0..<(initLength + segments * segmentLength)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    /// Past this a stream that never gives up fails rather than hangs
    static let maxRequests = 50

    /// What one request asked for, read back from its body
    struct Asked {
        let host: String?
        let assumesHTTP3Capable: Bool
        let playerMs: Int64
        let initialised: Bool
        let run: [UInt64]
        let token: [UInt8]?
        let sent: [UInt64]
        let unsent: [UInt64]
    }

    /// An answer for request `number` from 0, nil for the usual one
    typealias Script = @Sendable (_ number: Int, _ asked: Asked) -> Result<[UInt8], SABRFailure>?

    private struct State {
        var asked: [Asked] = []
        var minted = 0
        var token: Int?
        var discards = 0
        var reloads = 0
    }

    private let script: Script
    /// Mints nothing once tokens were discarded, as POTokens while it cools off
    private let coolsOff: Bool
    private let state = Mutex(State())
    private let backoffDurations = Mutex<[Duration]>([])

    init(coolsOff: Bool = false, script: @escaping Script = { _, _ in nil }) {
        self.coolsOff = coolsOff
        self.script = script
    }

    var asked: [Asked] { state.withLock(\.asked) }
    var minted: Int { state.withLock(\.minted) }
    var discards: Int { state.withLock(\.discards) }
    var reloads: Int { state.withLock(\.reloads) }
    var backoffs: [Duration] { backoffDurations.withLock(\.self) }

    /// The usual answer, the initialisation segment unless held then segments from the time asked or past the run
    static func answer(to asked: Asked) -> [UInt8] {
        let first = asked.run.last.map { Int($0) + 1 } ?? Int(asked.playerMs) / 1000
        return segments(from: first, withInit: !asked.initialised)
    }

    static func segments(from first: Int, withInit: Bool) -> [UInt8] {
        let first = min(first, segments)
        let numbered = (first..<min(first + 3, segments)).flatMap { segment(sequence: $0) }
        return (withInit ? segment(sequence: nil) : []) + numbered
    }

    /// Ids past 127, so they take UMP's two-byte varint
    private static func id(_ sequence: Int?) -> Int { 200 + (sequence ?? -1) + 1 }

    static func header(sequence: Int?) -> [UInt8] {
        let start = sequence.map { initLength + $0 * segmentLength } ?? 0
        var header = P.field(1, Int64(id(sequence))) + P.field(3, Int64(itag)) + P.field(6, Int64(start))
            + P.field(14, Int64(sequence == nil ? initLength : segmentLength))
        if let sequence {
            header += P.field(9, Int64(sequence)) + P.field(11, Int64(sequence * 1000)) + P.field(12, 1000)
        } else {
            header += P.field(8, 1)
        }
        return W.part(SABRPart.mediaHeader, header)
    }

    /// A segment's header, its bytes in two media parts and its end
    static func segment(sequence: Int?) -> [UInt8] {
        let start = sequence.map { initLength + $0 * segmentLength } ?? 0
        let bytes = [UInt8](file[start..<start + (sequence == nil ? initLength : segmentLength)])
        let half = bytes.count / 2
        let tag = W.varint(id(sequence))
        return header(sequence: sequence) + W.part(SABRPart.media, tag + bytes[..<half]) + W.part(SABRPart.media, tag + bytes[half...])
            + W.part(SABRPart.mediaEnd, tag)
    }

    static func tag(sequence: Int?) -> [UInt8] { W.varint(id(sequence)) }

    func stream() throws -> SABRStream {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251"))
        let reloaded = try #require(URL(string: "https://rr9.googlevideo.com/videoplayback?itag=251"))
        let details = SABRDetails(
            videoId: "vid", lastModified: 1, xtags: nil, config: Data([1]), durationMs: Int64(Self.segments * 1000)
        )
        let resolved = ResolvedStream(
            url: url, headers: [:], itag: Self.itag, codec: .opus, contentLength: Int64(Self.file.count), bitrate: 1,
            duration: nil, loudnessDb: nil
        )
        // Kept until discarded as POTokens keeps them, each its own number so a request shows which it carried
        let tokens = SABRStream.Tokens(
            token: { [self] _ in
                let token = try state.withLock { state in
                    if coolsOff, state.discards > 0 { throw BotGuardFailure.refused }
                    if state.token == nil {
                        state.minted += 1
                        state.token = state.minted
                    }
                    return state.token ?? 0
                }
                return Data([UInt8(token)]).base64EncodedString()
            },
            discard: { [self] in
                state.withLock { state in
                    state.token = nil
                    state.discards += 1
                }
            }
        )
        return SABRStream(
            stream: resolved, details: details, transport: { [self] in answer($0) }, tokens: tokens,
            sleep: { [self] duration in
                // Keep cancellation behaviour intact while avoiding real wall-clock waits in tests
                try Task.checkCancellation()
                backoffDurations.withLock { $0.append(duration) }
            }
        ) { [self] in
            state.withLock { $0.reloads += 1 }
            return (reloaded, details)
        }
    }

    private func answer(_ request: URLRequest) -> AsyncThrowingStream<Data, any Error> {
        let asked = Self.read(request)
        let number = state.withLock { state in
            state.asked.append(asked)
            return state.asked.count - 1
        }
        let reply: Result<[UInt8], SABRFailure> = number >= Self.maxRequests
            ? .failure(.server) : script(number, asked) ?? .success(Self.answer(to: asked))
        return AsyncThrowingStream { continuation in
            switch reply {
            case .success(let bytes):
                // In chunks that end part way through parts, as the network splits them
                for start in stride(from: 0, to: bytes.count, by: 700) {
                    continuation.yield(Data(bytes[start..<min(start + 700, bytes.count)]))
                }
                continuation.finish()
            case .failure(let failure):
                continuation.finish(throwing: failure)
            }
        }
    }

    static func read(_ request: URLRequest) -> Asked {
        let body = P.fields(of: ArraySlice(request.httpBody ?? Data())) ?? []
        let run = P.message(3, in: body)
        let context = P.message(19, in: body)
        let sent = context.filter { $0.number == 5 }.compactMap { entry -> UInt64? in
            guard case .bytes(let bytes) = entry.value else { return nil }
            return P.fields(of: bytes).flatMap { P.varint(1, in: $0) }
        }
        return Asked(
            host: request.url?.host(), assumesHTTP3Capable: request.assumesHTTP3Capable,
            playerMs: P.varint(28, in: P.message(1, in: body)).map { Int64(bitPattern: $0) } ?? -1,
            initialised: P.bytes(2, in: body) != nil, run: P.varints(4, in: run) + P.varints(5, in: run),
            token: P.bytes(2, in: context).map(Array.init), sent: sent, unsent: P.varints(6, in: context)
        )
    }
}

@Suite(.timeLimit(.minutes(1))) struct SABRStreamTests {
    private let file = FakeGooglevideo.file
    private var total: Int64 { Int64(file.count) }
    private static let refused = W.part(SABRPart.protectionStatus, P.field(1, 3))

    /// The bytes passed on, and the error that ended them
    private func read(_ stream: SABRStream, _ range: Range<Int64>) async -> (Data, (any Error)?) {
        var data = Data()
        do {
            for try await chunk in stream.bytes(range) { data += chunk }
        } catch {
            return (data, error)
        }
        return (data, nil)
    }

    private func read(_ fake: FakeGooglevideo, _ range: Range<Int64>) async throws -> (Data, (any Error)?) {
        await read(try fake.stream(), range)
    }

    @Test func readsTheWholeFileByteForByte() async throws {
        let fake = FakeGooglevideo()
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        let asked = fake.asked
        #expect(asked.count == 4)
        let allHTTP3 = asked.allSatisfy(\.assumesHTTP3Capable)
        #expect(allHTTP3, "every SABR POST hints HTTP/3")
        #expect(!asked[0].initialised && asked.dropFirst().allSatisfy(\.initialised), "the start held once its segment came")
        #expect(asked.map(\.run) == [[], [0, 2], [0, 5], [0, 8]], "one run growing")
        #expect(asked.allSatisfy { $0.token == [1] } && fake.minted == 1)
    }

    @Test func startsAMidFileRangeAtItsFirstByteOnAFreshSession() async throws {
        let fake = FakeGooglevideo()
        let (data, error) = try await read(fake, 30_150..<34_000)
        #expect(error == nil && data == file[30_150..<34_000])
        let asked = fake.asked
        // The file's 40,100 bytes over 10,000 ms
        #expect(asked.map(\.playerMs) == [30_150 * 10_000 / 40_100 - SABRStream.lead, 8_000], "a guess from the file's rate, then the run's end")
        #expect(asked.map(\.initialised) == [false, true], "the first answer brings the start, which isn't passed on")
    }

    @Test func saysTheStartIsHeldOnlyOncePastIt() async throws {
        let fake = FakeGooglevideo { number, _ in number == 0 ? .success(FakeGooglevideo.header(sequence: nil)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        #expect(fake.asked.prefix(2).map(\.initialised) == [false, false], "its header seen but none of its bytes")
    }

    @Test func asksTimesFromTheSegmentsAlreadySeen() async throws {
        let fake = FakeGooglevideo()
        let stream = try fake.stream()
        let (start, _) = await read(stream, 0..<12_100)
        let (data, error) = await read(stream, 5_000..<6_000)
        #expect(start == file.prefix(12_100) && error == nil && data == file[5_000..<6_000])
        let asked = fake.asked
        #expect(asked.count == 2)
        #expect(asked.last?.playerMs == 1_000 && asked.last?.initialised == true, "segment 1's time exactly, with no lead")
    }

    @Test func asksFromEarlierWhenASegmentStartsPastTheByte() async throws {
        let fake = FakeGooglevideo { number, _ in number == 1 ? .success(FakeGooglevideo.segments(from: 7, withInit: false)) : nil }
        let (data, error) = try await read(fake, 10_150..<total)
        #expect(error == nil && data == file[10_150...])
        let asked = fake.asked
        #expect(asked.count > 2)
        let (held, restarted) = (try #require(asked.dropFirst().first), try #require(asked.dropFirst(2).first))
        #expect(held.run == [0, 2])
        // Segment 7 starts at byte 28,100 and 7,000 ms, so byte 12,100 is guessed earlier at the file's rate, less the lead
        #expect(restarted.playerMs == 7_000 - (28_100 - 12_100) * 10_000 / 40_100 - SABRStream.lead && restarted.run.isEmpty)
    }

    @Test func takesAFreshTokenOnASecondRefusal() async throws {
        let fake = FakeGooglevideo { number, _ in number < 2 ? .success(Self.refused) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        #expect(fake.minted == 2 && fake.discards == 1)
        #expect(fake.asked.prefix(3).map(\.token) == [[1], [1], [2]], "the same token once more, then a fresh one")
    }

    @Test func givesUpOnTheThirdRefusal() async throws {
        let fake = FakeGooglevideo { _, _ in .success(Self.refused) }
        let (data, error) = try await read(fake, 0..<total)
        #expect(data.isEmpty && error as? SABRFailure == .refused)
        #expect(fake.asked.count == 3 && fake.discards == 2)
    }

    @Test func givesUpWhenARefusalLeavesNoFreshToken() async throws {
        let fake = FakeGooglevideo(coolsOff: true) { _, _ in .success(Self.refused) }
        let (data, error) = try await read(fake, 0..<total)
        #expect(data.isEmpty && error as? SABRFailure == .refused)
        #expect(fake.asked.count == 2 && fake.discards == 1, "no request without a token")
    }

    @Test func reloadsUpToTwiceForALapsedAddressAndResetsAfterProgress() async throws {
        let fake = FakeGooglevideo { number, _ in number == 0 ? .failure(.status(403)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        #expect(fake.reloads == 1)
        #expect(fake.asked.map(\.host).prefix(2) == ["rr1.googlevideo.com", "rr9.googlevideo.com"], "the fresh address asked")

        let thrice = FakeGooglevideo { number, _ in number < 3 ? .failure(.status(403)) : nil }
        let (_, again) = try await read(thrice, 0..<total)
        #expect(again as? SABRFailure == .status(403) && thrice.reloads == 2, "gives up after two consecutive reloads")

        // After two reloads and progress, a later 403 resets its budget and reloads cleanly
        let afterProgress = FakeGooglevideo { number, _ in
            if number == 0 || number == 1 || number == 3 { return .failure(.status(403)) }
            return nil
        }
        let (progressed, progressedError) = try await read(afterProgress, 0..<total)
        #expect(progressedError == nil && progressed == file && afterProgress.reloads == 3)
    }

    @Test func ridesOutABusyServer() async throws {
        let fake = FakeGooglevideo { number, _ in number == 0 ? .failure(.status(503)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file && fake.reloads == 0, "asked again after a pause")
        #expect(fake.backoffs == [.milliseconds(1000)])
    }

    @Test func stallsOnSegmentsAlreadyHeld() async throws {
        let fake = FakeGooglevideo { number, _ in number > 0 ? .success(FakeGooglevideo.segments(from: 0, withInit: false)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error as? SABRFailure == .stalled)
        #expect(data == file.prefix(12_100), "the first answer's segments")
        #expect(fake.asked.count == 2 + SABRStream.maxStalls)
    }

    @Test func dropsAContextThePolicyDrops() async throws {
        let held = P.field(1, 7) + P.field(3, Data([9]))
        let (active, inactive) = (W.part(SABRPart.contextUpdate, held + P.field(4, 1)), W.part(SABRPart.contextUpdate, held))
        let drop = W.part(SABRPart.contextPolicy, P.field(3, 7))
        let fake = FakeGooglevideo { number, asked in
            let usual = FakeGooglevideo.answer(to: asked)
            return switch number {
            case 0: .success(usual + active)
            case 1: .success(usual + drop)
            case 2: .success(usual + inactive)
            default: nil
            }
        }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        let asked = fake.asked
        #expect(asked.map(\.sent) == [[], [7], [], []])
        #expect(asked.map(\.unsent) == [[], [], [], [7]], "held again but no longer active")
    }

    @Test func warmFollowedByRunServesSegmentRemainderWithoutRedownloadingSegmentZero() async throws {
        let fake = FakeGooglevideo()
        let stream = try fake.stream()
        // Warm stops part way through segment 0 (init 100 + seg0 4,000 = 4,100)
        let (warmed, warmError) = await read(stream, 0..<2_000)
        #expect(warmError == nil && warmed == file.prefix(2_000))
        #expect(fake.asked.count == 1)

        // Continuing from 2_000 serves 2_000..<4_100 from memory and resumes from segment 1 via saved run
        let (rest, restError) = await read(stream, 2_000..<total)
        #expect(restError == nil && warmed + rest == file)
        let asked = fake.asked
        #expect(asked.count == 4, "no extra request to re-download segment 0")
        #expect(asked[0].run == [] && !asked[0].initialised)
        #expect(asked[1].run == [0, 0] && asked[1].initialised && asked[1].playerMs == 1_000, "resumes straight at segment 1")
        #expect(asked.map(\.run) == [[], [0, 0], [0, 3], [0, 6]])
    }

    @Test func consecutiveReadsInsideBufferedSegmentMakeNoExtraRequest() async throws {
        let fake = FakeGooglevideo()
        let stream = try fake.stream()
        let (first, e1) = await read(stream, 0..<1_000)
        let (second, e2) = await read(stream, 1_000..<2_500)
        let (third, e3) = await read(stream, 2_500..<4_100)
        #expect(e1 == nil && e2 == nil && e3 == nil)
        #expect(first + second + third == file.prefix(4_100))
        #expect(fake.asked.count == 1, "all three reads served from the single initial segment response")
    }

    @Test func emptyAndOutOfBoundsRangesReturnEmptyWithoutCorruptingLeftover() async throws {
        let fake = FakeGooglevideo()
        let stream = try fake.stream()
        let (warmed, warmError) = await read(stream, 0..<2_000)
        #expect(warmError == nil && warmed == file.prefix(2_000))
        #expect(fake.asked.count == 1)

        // Empty range inside buffered leftover and ranges at or past EOF neither trap nor drop leftover
        let (empty, e1) = await read(stream, 2_500..<2_500)
        let (atEOF, e2) = await read(stream, total..<(total + 500))
        let (pastEOF, e3) = await read(stream, (total + 100)..<(total + 200))
        #expect(e1 == nil && empty.isEmpty)
        #expect(e2 == nil && atEOF.isEmpty)
        #expect(e3 == nil && pastEOF.isEmpty)
        #expect(fake.asked.count == 1)

        // Buffered remainder is still intact after empty and out-of-bounds calls
        let (rest, restError) = await read(stream, 2_000..<4_100)
        #expect(restError == nil && rest == file[2_000..<4_100])
        #expect(fake.asked.count == 1)
    }

    @Test func leftoverCursorServesForwardSkipsAndMultipleSlicesWithoutReallocation() async throws {
        let fake = FakeGooglevideo()
        let stream = try fake.stream()
        let (part1, e1) = await read(stream, 0..<500)
        let (part2, e2) = await read(stream, 500..<1_200)
        // Skip forward inside the same buffered segment
        let (part3, e3) = await read(stream, 1_800..<2_500)
        let (part4, e4) = await read(stream, 2_500..<4_100)
        #expect(e1 == nil && part1 == file[0..<500])
        #expect(e2 == nil && part2 == file[500..<1_200])
        #expect(e3 == nil && part3 == file[1_800..<2_500])
        #expect(e4 == nil && part4 == file[2_500..<4_100])
        #expect(fake.asked.count == 1)
    }

    @Test func supersededDeliveryNeverOverwritesNewerDeliverysLeftoverOrContinuation() async throws {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251"))
        let details = SABRDetails(
            videoId: "vid", lastModified: 1, xtags: nil, config: Data([1]), durationMs: Int64(FakeGooglevideo.segments * 1000)
        )
        let resolved = ResolvedStream(
            url: url, headers: [:], itag: FakeGooglevideo.itag, codec: .opus, contentLength: Int64(file.count), bitrate: 1,
            duration: nil, loudnessDb: nil
        )
        let tokens = SABRStream.Tokens(token: { _ in Data([1]).base64EncodedString() }, discard: {})
        let calls = Mutex(0)
        let (firstFilled, markFirstFilled) = AsyncStream.makeStream(of: Void.self)
        let (releaseFirst, doReleaseFirst) = AsyncStream.makeStream(of: Void.self)

        // Split inside segment 0's second media part (~2,500 B in), delivery 1 yields 0..<2_000 then pauses before mediaEnd
        let firstAnswer = FakeGooglevideo.segments(from: 0, withInit: true)
        let splitPoint = 2_500
        let stream = SABRStream(stream: resolved, details: details, transport: { _ in
            let index = calls.withLock { count -> Int in
                let current = count
                count += 1
                return current
            }
            return AsyncThrowingStream { continuation in
                if index == 0 {
                    let task = Task {
                        continuation.yield(Data(firstAnswer[..<splitPoint]))
                        for await _ in releaseFirst { break }
                        continuation.yield(Data(firstAnswer[splitPoint...]))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                } else {
                    continuation.yield(Data(FakeGooglevideo.segments(from: 3, withInit: false)))
                    continuation.finish()
                }
            }
        }, tokens: tokens) { (url, details) }

        let firstTask = Task { () -> (Data, (any Error)?) in
            var received = Data()
            var signalled = false
            do {
                for try await chunk in stream.bytes(0..<2_000) {
                    received += chunk
                    if !signalled, received.count >= 2_000 {
                        signalled = true
                        markFirstFilled.yield()
                    }
                }
            } catch {
                return (received, error)
            }
            return (received, nil)
        }
        for await _ in firstFilled { break }

        // Seek to segment 3 (bytes 12_100..<16_100), bumping deliveryID and populating delivery 2's leftover 13_000..<16_100
        let (seeked, seekError) = await read(stream, 12_100..<13_000)
        #expect(seekError == nil && seeked == file[12_100..<13_000])
        #expect(calls.withLock(\.self) == 2)

        // Let delivery 1 finish segment 0 and reach saveContinuation, deliveryID must block it from clobbering delivery 2
        doReleaseFirst.yield()
        let (firstData, firstError) = await firstTask.value
        #expect(firstError == nil && firstData == file[0..<2_000])

        // Delivery 2's leftover must still serve 13_000..<16_100 with zero extra requests
        let (afterSeek, afterError) = await read(stream, 13_000..<16_100)
        #expect(afterError == nil && afterSeek == file[13_000..<16_100])
        #expect(calls.withLock(\.self) == 2, "superseded delivery 1 did not overwrite delivery 2's leftover")
    }

    @Test func unrelatedMediaHeaderAndEarlierMediaEndDoNotCutOffBoundaryDrain() async throws {
        // Build a response where init and segment 0 interleave an unrelated video itag header and init's mediaEnd
        // after segment 0 crosses byte 2_000 (end), before segment 0's second half and mediaEnd arrive
        let initTag = W.varint(200)
        let seg0Tag = W.varint(201)
        let initBytes = [UInt8](file[0..<FakeGooglevideo.initLength])
        let seg0Bytes = [UInt8](file[FakeGooglevideo.initLength..<(FakeGooglevideo.initLength + FakeGooglevideo.segmentLength)])
        let half = seg0Bytes.count / 2 // 2,000 B -> crosses end = 2_000 at byte 2_100
        let otherItagHeader = W.part(
            SABRPart.mediaHeader,
            P.field(1, 999) + P.field(3, 248) + P.field(6, 0) + P.field(14, 1_000) + P.field(9, 0) + P.field(11, 0) + P.field(12, 1_000)
        )
        let interleaved: [UInt8] =
            FakeGooglevideo.header(sequence: nil)
            + W.part(SABRPart.media, initTag + initBytes)
            + FakeGooglevideo.header(sequence: 0)
            + W.part(SABRPart.media, seg0Tag + seg0Bytes[..<half])
            // Both arrive while at >= end (2_000) and finishingId == 201: neither should return early
            + otherItagHeader
            + W.part(SABRPart.mediaEnd, initTag)
            + W.part(SABRPart.media, seg0Tag + seg0Bytes[half...])
            + W.part(SABRPart.mediaEnd, seg0Tag)

        let fake = FakeGooglevideo { number, _ in
            number == 0 ? .success(interleaved) : nil
        }
        let stream = try fake.stream()
        let (first, e1) = await read(stream, 0..<2_000)
        #expect(e1 == nil && first == file.prefix(2_000))
        #expect(fake.asked.count == 1)

        // All of 2_000..<4_100 must be served from buffered leftover and continuation resumes at segment 1
        let (rest, e2) = await read(stream, 2_000..<total)
        #expect(e2 == nil && first + rest == file)
        #expect(fake.asked.count == 4)
        #expect(fake.asked[1].run == [0, 0] && fake.asked[1].playerMs == 1_000)
    }

    private func customStream(transport: @escaping SABRStream.Transport) throws -> SABRStream {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251"))
        let details = SABRDetails(
            videoId: "vid", lastModified: 1, xtags: nil, config: Data([1]), durationMs: Int64(FakeGooglevideo.segments * 1000)
        )
        let resolved = ResolvedStream(
            url: url, headers: [:], itag: FakeGooglevideo.itag, codec: .opus, contentLength: Int64(file.count), bitrate: 1,
            duration: nil, loudnessDb: nil
        )
        let tokens = SABRStream.Tokens(token: { _ in Data([1]).base64EncodedString() }, discard: {})
        return SABRStream(stream: resolved, details: details, transport: transport, tokens: tokens) { (url, details) }
    }

    @Test func savesContinuationOnMidRequestDropSoRetryResumesAfterCompletedSegments() async throws {
        // Init + seg 0 + seg 1 complete, then seg 2 delivers half its bytes before the connection drops
        let seg2Start = FakeGooglevideo.initLength + 2 * FakeGooglevideo.segmentLength
        let seg2Half = [UInt8](file[seg2Start..<(seg2Start + FakeGooglevideo.segmentLength / 2)])
        let partialFirst: [UInt8] =
            FakeGooglevideo.segment(sequence: nil)
            + FakeGooglevideo.segment(sequence: 0)
            + FakeGooglevideo.segment(sequence: 1)
            + FakeGooglevideo.header(sequence: 2)
            + W.part(SABRPart.media, FakeGooglevideo.tag(sequence: 2) + seg2Half)

        let askedRuns = Mutex<[FakeGooglevideo.Asked]>([])
        let stream = try customStream { request in
            let asked = FakeGooglevideo.read(request)
            let call = askedRuns.withLock { state -> Int in
                state.append(asked)
                return state.count - 1
            }
            return AsyncThrowingStream { continuation in
                if call == 0 {
                    continuation.yield(Data(partialFirst))
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                } else {
                    let first = asked.run.last.map { Int($0) + 1 } ?? Int(asked.playerMs) / 1000
                    continuation.yield(Data(FakeGooglevideo.segments(from: first, withInit: false)))
                    continuation.finish()
                }
            }
        }

        let (beforeDrop, dropError) = await read(stream, 0..<total)
        let droppedAt = Int64(seg2Start + FakeGooglevideo.segmentLength / 2)
        #expect(beforeDrop == file.prefix(Int(droppedAt)))
        #expect((dropError as? URLError)?.code == .networkConnectionLost)

        let (afterDrop, retryError) = await read(stream, droppedAt..<total)
        #expect(retryError == nil && beforeDrop + afterDrop == file)
        let second = try #require(askedRuns.withLock(\.self).dropFirst().first)
        #expect(second.run == [0, 1] && second.playerMs == 2_000, "resumes straight at segment 2 instead of guessing 2 s early")
    }

    @Test func errorAfterRangeDeliveredSucceedsAndKeepsValidLeftoverOnly() async throws {
        // Init (100 B) + first 2_400 B of seg 0 delivers 0..<2_000 plus 500 B leftover, then drops before mediaEnd
        let seg0Prefix = [UInt8](file[FakeGooglevideo.initLength..<(FakeGooglevideo.initLength + 2_400)])
        let partial: [UInt8] =
            FakeGooglevideo.segment(sequence: nil)
            + FakeGooglevideo.header(sequence: 0)
            + W.part(SABRPart.media, FakeGooglevideo.tag(sequence: 0) + seg0Prefix)

        let calls = Mutex(0)
        let droppedStream = try customStream { _ in
            calls.withLock { $0 += 1 }
            return AsyncThrowingStream { continuation in
                continuation.yield(Data(partial))
                continuation.finish(throwing: URLError(.networkConnectionLost))
            }
        }

        let (first, firstError) = await read(droppedStream, 0..<2_000)
        #expect(firstError == nil && first == file[0..<2_000], "tail drop after at >= end never fails the range")
        let (fromLeftover, leftoverError) = await read(droppedStream, 2_000..<2_500)
        #expect(leftoverError == nil && fromLeftover == file[2_000..<2_500])
        let callCount = calls.withLock(\.self)
        #expect(callCount == 1, "valid leftover survived the tail network drop")

        // A SABR server error after at >= end still succeeds for the delivered range without saving leftover
        let serverErrorStream = try customStream { _ in
            AsyncThrowingStream { continuation in
                continuation.yield(Data(partial + W.part(SABRPart.error, [])))
                continuation.finish()
            }
        }
        let (delivered, sabrError) = await read(serverErrorStream, 0..<2_000)
        #expect(sabrError == nil && delivered == file[0..<2_000])
    }

    @Test func oversizedMediaPartFailsMalformedBeforeYielding() async throws {
        let oversized = [UInt8](repeating: 0xAA, count: FakeGooglevideo.initLength + 20)
        let badAnswer: [UInt8] =
            FakeGooglevideo.header(sequence: nil)
            + W.part(SABRPart.media, FakeGooglevideo.tag(sequence: nil) + oversized)
        let fake = FakeGooglevideo { number, _ in number == 0 ? .success(badAnswer) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error as? SABRFailure == .malformed)
        #expect(data.isEmpty, "rejects oversized media part before yielding any bytes")
    }
}
