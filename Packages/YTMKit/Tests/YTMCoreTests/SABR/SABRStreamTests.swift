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

    init(coolsOff: Bool = false, script: @escaping Script = { _, _ in nil }) {
        self.coolsOff = coolsOff
        self.script = script
    }

    var asked: [Asked] { state.withLock(\.asked) }
    var minted: Int { state.withLock(\.minted) }
    var discards: Int { state.withLock(\.discards) }
    var reloads: Int { state.withLock(\.reloads) }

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
    private static func segment(sequence: Int?) -> [UInt8] {
        let start = sequence.map { initLength + $0 * segmentLength } ?? 0
        let bytes = [UInt8](file[start..<start + (sequence == nil ? initLength : segmentLength)])
        let half = bytes.count / 2
        let tag = W.varint(id(sequence))
        return header(sequence: sequence) + W.part(SABRPart.media, tag + bytes[..<half]) + W.part(SABRPart.media, tag + bytes[half...])
            + W.part(SABRPart.mediaEnd, tag)
    }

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
        return SABRStream(stream: resolved, details: details, transport: { [self] in answer($0) }, tokens: tokens) { [self] in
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

    private static func read(_ request: URLRequest) -> Asked {
        let body = P.fields(of: ArraySlice(request.httpBody ?? Data())) ?? []
        let run = P.message(3, in: body)
        let context = P.message(19, in: body)
        let sent = context.filter { $0.number == 5 }.compactMap { entry -> UInt64? in
            guard case .bytes(let bytes) = entry.value else { return nil }
            return P.fields(of: bytes).flatMap { P.varint(1, in: $0) }
        }
        return Asked(
            host: request.url?.host(), playerMs: P.varint(28, in: P.message(1, in: body)).map { Int64(bitPattern: $0) } ?? -1,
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

    @Test func reloadsOnceForALapsedAddress() async throws {
        let fake = FakeGooglevideo { number, _ in number == 0 ? .failure(.status(403)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file)
        #expect(fake.reloads == 1)
        #expect(fake.asked.map(\.host).prefix(2) == ["rr1.googlevideo.com", "rr9.googlevideo.com"], "the fresh address asked")
        let twice = FakeGooglevideo { number, _ in number < 2 ? .failure(.status(403)) : nil }
        let (_, again) = try await read(twice, 0..<total)
        #expect(again as? SABRFailure == .status(403) && twice.reloads == 1, "a fresh address refused too fails")
    }

    @Test func ridesOutABusyServer() async throws {
        let fake = FakeGooglevideo { number, _ in number == 0 ? .failure(.status(503)) : nil }
        let (data, error) = try await read(fake, 0..<total)
        #expect(error == nil && data == file && fake.reloads == 0, "asked again after a pause")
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
}
