import Foundation
import Synchronization
import Testing
@testable import YTMCore

private final class AutoEqServer: URLProtocol {
    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    static let replies = Mutex<[Reply]>([])
    static let seenRequests = Mutex<[URLRequest]>([])

    static func reset(_ replies: [Reply]) {
        self.replies.withLock { $0 = replies }
        seenRequests.withLock { $0 = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.seenRequests.withLock { $0.append(request) }
        let reply = Self.replies.withLock { $0.isEmpty ? Reply(status: 500, headers: [:], body: Data()) : $0.removeFirst() }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct AutoEqTests {
    /// Cut from `results/README.md` of November 2026
    private static let list = """
        # Recommended Results
        [Headphone Ranking](./RANKING.md).

        - [1MORE Aero (ANC Off)](./HypetheSonics/GRAS%20RA0045%20in-ear/1MORE%20Aero%20(ANC%20Off))
        - [Apple AirPods Pro 2 (51dB + ANC)](./crinacle/711%20in-ear/Apple%20AirPods%20Pro%202%20(51dB%20+%20ANC))
        - [Gaudio Tödi](./ToneDeafMonk/in-ear/Gaudio%20T%C3%B6di)
        - [Broken](./has space/Broken)
        - [Elsewhere](./crinacle/%2E%2E/%2E%2E)
        - [Deeper](./crinacle/in-ear%2Fmore/Deeper)
        - [Asking](./crinacle/in-ear/Asking?x=1)
        - [Marked](./crinacle/in-ear/Marked#top)
        """

    /// Sennheiser HD 650's, by oratory1990
    private static let fixedBand = """
        Preamp: -7.4 dB
        Filter 1: ON PK Fc 31 Hz Gain 7.0 dB Q 1.41
        Filter 2: ON PK Fc 62 Hz Gain 2.6 dB Q 1.41
        Filter 3: ON PK Fc 125 Hz Gain -1.2 dB Q 1.41
        Filter 4: ON PK Fc 250 Hz Gain -2.2 dB Q 1.41
        Filter 5: ON PK Fc 500 Hz Gain 0.5 dB Q 1.41
        Filter 6: ON PK Fc 1000 Hz Gain -1.0 dB Q 1.41
        Filter 7: ON PK Fc 2000 Hz Gain 0.7 dB Q 1.41
        Filter 8: ON PK Fc 4000 Hz Gain -1.2 dB Q 1.41
        Filter 9: ON PK Fc 8000 Hz Gain 5.1 dB Q 1.41
        Filter 10: ON PK Fc 16000 Hz Gain -3.6 dB Q 1.41
        """

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AutoEqServer.self]
        return URLSession(configuration: config)
    }()

    @Test func readsTheModelsAndTheirPaths() {
        let models = AutoEq.models(in: Data(Self.list.utf8))
        #expect(models.map(\.name) == ["1MORE Aero (ANC Off)", "Apple AirPods Pro 2 (51dB + ANC)", "Gaudio Tödi"])
        #expect(models.first?.path == "HypetheSonics/GRAS%20RA0045%20in-ear/1MORE%20Aero%20(ANC%20Off)", "its own brackets kept")
    }

    @Test func searchesWhateverTheCaseAndAccents() async {
        let models = AutoEq.models(in: Data(Self.list.utf8))
        #expect(await AutoEq.search("airpods", in: models).map(\.name) == ["Apple AirPods Pro 2 (51dB + ANC)"])
        #expect(await AutoEq.search("todi", in: models).map(\.name) == ["Gaudio Tödi"])
        #expect(await AutoEq.search("  ", in: models).isEmpty)
    }

    @Test func readsTheTenBandsGainsLeavingThePreamp() {
        #expect(AutoEq.gains(in: Self.fixedBand) == [7, 2.6, -1.2, -2.2, 0.5, -1, 0.7, -1.2, 5.1, -3.6])
        let elsewhere = Self.fixedBand.replacingOccurrences(of: "Fc 62 Hz", with: "Fc 64 Hz")
        let narrower = Self.fixedBand.replacingOccurrences(of: "Q 1.41\nFilter 2", with: "Q 2.00\nFilter 2")
        let short = Self.fixedBand.components(separatedBy: "\n").dropLast().joined(separator: "\n")
        #expect(AutoEq.gains(in: elsewhere) == nil && AutoEq.gains(in: narrower) == nil && AutoEq.gains(in: short) == nil, "never mapped loosely")
        let unsound = Self.fixedBand.replacingOccurrences(of: "Gain 7.0", with: "Gain nan")
        #expect(AutoEq.gains(in: unsound) == nil)
    }

    @Test func neverFetchesOutsideTheResults() async {
        await #expect(throws: YTMError.blocked) { try await AutoEq.gains(of: AutoEq.Model(name: "Out", path: "../../../x")) }
    }

    @Test func revalidatesModelsWithETagAndCachesGainsInMemory() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-autoeq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "autoeq.md", directoryHint: .notDirectory)
        let fullList = (0..<AutoEq.minModels).map { "- [Model \($0)](./src/rig/Model%20\($0))\n" }.joined()

        AutoEqServer.reset([
            .init(status: 200, headers: ["ETag": "\"ae-1\""], body: Data(fullList.utf8)),
            .init(status: 304, headers: ["ETag": "\"ae-1\""], body: Data()),
        ])
        let first = try await AutoEq.models(file: file, session: session)
        #expect(first.count == AutoEq.minModels)
        #expect(ETagStore.load(for: file) == "\"ae-1\"")

        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-8 * 86_400)], ofItemAtPath: file.path)
        let second = try await AutoEq.models(file: file, session: session)
        #expect(second.count == AutoEq.minModels)

        let listRequests = AutoEqServer.seenRequests.withLock(\.self)
        try #require(listRequests.count == 2)
        #expect(listRequests[1].value(forHTTPHeaderField: "If-None-Match") == "\"ae-1\"")
        #expect(!listRequests[1].allowsConstrainedNetworkAccess)

        // Repeated gains lookups hit the in-memory LRU without another network call
        AutoEqServer.reset([
            .init(status: 200, headers: [:], body: Data(Self.fixedBand.utf8)),
        ])
        let unique = AutoEq.Model(name: "HD 650", path: "oratory1990/rig/HD%20650-\(UUID().uuidString)")
        let gains1 = try await AutoEq.gains(of: unique, session: session)
        let gains2 = try await AutoEq.gains(of: unique, session: session)
        #expect(gains1 == gains2)
        #expect(AutoEqServer.seenRequests.withLock(\.self).count == 1)
    }
}
