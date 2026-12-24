import Foundation
import Testing
@testable import YTMCore

@Suite struct SABRMessagesTests {
    private typealias P = Protobuf

    private func string(_ number: UInt64, in fields: P.Fields) -> String? {
        P.bytes(number, in: fields).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Media headers

    @Test func readsANumberedSegmentsHeader() throws {
        let payload = P.field(1, 3) + P.field(3, 251) + P.field(6, 40_000) + P.field(9, 12) + P.field(11, 50_000)
            + P.field(12, 10_000) + P.field(14, 8_000)
        let header = try #require(MediaHeader(payload))
        #expect(header.id == 3 && header.itag == 251 && !header.isInitialisation && header.sequence == 12)
        #expect(header.start == 40_000 && header.length == 8_000)
        #expect(header.startMs == 50_000 && header.durationMs == 10_000)
    }

    @Test func readsTheInitialisationSegmentsHeader() throws {
        let header = try #require(MediaHeader(P.field(1, 0) + P.field(3, 251) + P.field(8, 1) + P.field(14, 600)))
        #expect(header.isInitialisation && header.sequence == nil)
        #expect(header.start == 0 && header.length == 600)
    }

    @Test func refusesHeadersItCannotPlace() {
        let numbered = P.field(1, 3) + P.field(3, 251) + P.field(9, 12)
        let start = P.field(6, 40_000)
        let length = P.field(14, 8_000)
        #expect(MediaHeader(numbered + start + length) != nil, "each case below is this with one thing wrong")
        #expect(MediaHeader(numbered + start) == nil, "no length")
        #expect(MediaHeader(numbered + length) == nil, "no start")
        #expect(MediaHeader(P.field(1, 3) + P.field(3, 251) + start + length) == nil, "neither numbered nor the start")
        #expect(MediaHeader(P.field(3, 251) + P.field(9, 12) + start + length) == nil, "no id")
        #expect(MediaHeader(P.field(1, 3) + P.field(9, 12) + start + length) == nil, "no itag")
        #expect(MediaHeader(numbered + start + P.field(14, 0)) == nil, "empty")
        #expect(MediaHeader(numbered + length + P.field(6, -1)) == nil, "before the file")
        #expect(MediaHeader(numbered + start + length + Data([0x0A, 0x7F])) == nil, "malformed")
    }

    // MARK: Requests

    private let details = SABRDetails(
        videoId: "vid", lastModified: 1_700_000_000_000_000, xtags: "lang=en", config: Data([9, 8, 7]), durationMs: 200_000
    )

    @Test func laysOutAFullRequest() throws {
        let request = SABRRequest(
            playerMs: 30_000, initialised: true, run: .init(first: 4, last: 6, startMs: 20_000, endMs: 60_000),
            token: Data([1, 2]), cookie: Data([3]), contexts: [(type: 2, value: Data([5])), (type: 9, value: Data([6]))],
            unsent: [4, 7]
        )
        let body = try P.required(request.body(itag: 251, details: details))
        #expect(body.map(\.number) == [1, 2, 3, 5, 16, 19])

        let state = P.message(1, in: body)
        #expect(P.varints(28, in: state) == [30_000] && P.varints(40, in: state) == [1], "audio alone")

        let format = P.message(16, in: body)
        #expect(P.varints(1, in: format) == [251])
        #expect(P.varint(2, in: format) == details.lastModified)
        #expect(string(3, in: format) == "lang=en")
        #expect(P.bytes(2, in: body) == P.bytes(16, in: body), "the format held")

        let run = P.message(3, in: body)
        #expect(P.bytes(1, in: run) == P.bytes(16, in: body))
        #expect(P.varints(2, in: run) == [20_000] && P.varints(3, in: run) == [40_000])
        #expect(P.varints(4, in: run) == [4] && P.varints(5, in: run) == [6])
        let time = P.message(6, in: run)
        #expect(P.varints(1, in: time) == [20_000] && P.varints(2, in: time) == [40_000] && P.varints(3, in: time) == [1000])

        #expect(P.bytes(5, in: body).map { Array($0) } == [9, 8, 7])

        let context = P.message(19, in: body)
        let client = P.message(1, in: context)
        #expect(string(1, in: client) == InnerTube.english)
        #expect(P.varints(16, in: client) == [67], "YouTube Music's web client")
        #expect(string(17, in: client) == ClientProfile.webRemix.version)
        #expect(P.bytes(2, in: context).map { Array($0) } == [1, 2])
        #expect(P.bytes(3, in: context).map { Array($0) } == [3])
        let pairs = try context.filter { $0.number == 5 }.map { entry -> [UInt64] in
            guard case .bytes(let bytes) = entry.value else { return [] }
            let inner = try P.required(bytes)
            return P.varints(1, in: inner) + (P.bytes(2, in: inner).map { $0.map(UInt64.init) } ?? [])
        }
        #expect(pairs == [[2, 5], [9, 6]], "each context's type and value")
        #expect(P.varints(6, in: context) == [4, 7])
    }

    @Test func leavesOutWhatItDoesNotHold() throws {
        let plain = SABRDetails(videoId: "vid", lastModified: 1, xtags: nil, config: Data([1]), durationMs: 1)
        let body = try P.required(SABRRequest(playerMs: 0, initialised: false).body(itag: 140, details: plain))
        #expect(body.map(\.number) == [1, 5, 16, 19], "no format held and no run")
        #expect(string(3, in: P.message(16, in: body)) == nil)
        #expect(P.message(19, in: body).map(\.number) == [1], "no token, cookie or contexts")
    }

    // MARK: Contexts

    private func update(_ type: Int64, _ value: UInt8, active: Bool = false, keep: Bool = false) -> Data {
        var payload = P.field(1, type) + P.field(3, Data([value]))
        if active { payload += P.field(4, 1) }
        if keep { payload += P.field(5, 2) }
        return payload
    }

    private func sent(_ contexts: SABRContexts) -> [Int64: [UInt8]] {
        Dictionary(uniqueKeysWithValues: contexts.sent.map { ($0.type, Array($0.value)) })
    }

    @Test func sendsBackOnlyActiveContexts() {
        var contexts = SABRContexts()
        contexts.update(update(9, 1, active: true))
        contexts.update(update(3, 2))
        contexts.update(update(2, 3, active: true))
        #expect(contexts.sent.map(\.type) == [2, 9], "in type order")
        #expect(sent(contexts) == [2: [3], 9: [1]])
        #expect(contexts.unsent == [3])
    }

    @Test func keepsAHeldValueOnlyWhenAsked() {
        var contexts = SABRContexts()
        contexts.update(update(5, 1, active: true))
        contexts.update(update(5, 2, keep: true))
        #expect(sent(contexts) == [5: [1]])
        contexts.update(update(5, 3))
        #expect(sent(contexts) == [5: [3]], "replaced, still active")
        contexts.update(update(6, 4, keep: true))
        contexts.apply(policy: P.field(1, 6))
        #expect(sent(contexts) == [5: [3], 6: [4]], "kept as nothing was held before")
    }

    @Test func followsThePolicy() {
        var contexts = SABRContexts()
        for type: Int64 in [1, 2, 3] { contexts.update(update(type, UInt8(type))) }
        contexts.apply(policy: P.field(1, 1) + P.field(1, 2))
        #expect(contexts.sent.map(\.type) == [1, 2] && contexts.unsent == [3])
        contexts.apply(policy: P.field(2, 1) + P.field(3, 2) + P.field(3, 9))
        #expect(contexts.sent.isEmpty && contexts.unsent == [1, 3], "one stopped, one dropped")
        contexts.apply(policy: P.field(1, Data([1, 3])))
        #expect(contexts.sent.map(\.type) == [1, 3], "packed")
    }

    @Test func ignoresUpdatesItCannotRead() {
        var contexts = SABRContexts()
        contexts.update(P.field(1, 4) + P.field(4, 1))
        contexts.update(P.field(3, Data([1])))
        contexts.update(Data([0xFF]))
        #expect(contexts.sent.isEmpty && contexts.unsent.isEmpty)
    }
}
