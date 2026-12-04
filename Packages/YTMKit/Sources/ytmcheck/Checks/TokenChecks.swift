import Foundation
@testable import YTMCore

/// The token path on its own: a minted PO token, a scrambled URL carrying it that serves past the first megabyte, and
/// SABR serving that same file byte for byte, whole and from part way
enum TokenChecks {
    static func run(_ report: Report) async {
        let song = Live.songs[1]
        let tokens = TokenStreams(innerTube: Live.api.innerTube, store: Live.store)
        await report.check("token mint") { findings in
            let clock = ContinuousClock()
            let minted = try await clock.measure { _ = try await POTokens.shared.token(for: song.id) }
            var token = ""
            let again = try await clock.measure { token = try await POTokens.shared.token(for: song.id) }
            findings.expect(!token.isEmpty, "an empty token")
            findings.note("minted in \(minted), from the cache in \(again)")
        }
        await report.check("token stream \(song.name)") { findings in
            let visitor = try await Live.api.innerTube.visitorData()
            let stream = try await tokens.resolve(videoId: song.id, maxKbps: nil, itag: nil, visitorData: visitor)
            findings.audit(stream, "url", seconds: song.seconds, maxKbps: nil)
            findings.note("url: " + (try await findings.probe(stream, "url")))
            let whole = try await download(stream, &findings)

            let sabr = try await tokens.resolve(videoId: song.id, maxKbps: nil, itag: stream.itag, visitorData: visitor, sabrOnly: true)
            guard let fetch = Live.api.sabrFetch(for: sabr) else { return findings.fail("SABR: no stream") }
            let clock = ContinuousClock()
            var all = Data()
            let took = try await clock.measure { all = try await collect(fetch(0..<sabr.contentLength)) }
            findings.expect(all == whole, "SABR: \(all.count) bytes unlike the URL's \(whole.count)")
            // A session of its own, which hasn't seen the file's start
            guard let fresh = Live.api.sabrFetch(for: sabr) else { return findings.fail("SABR: no stream") }
            let middle = sabr.contentLength / 2..<sabr.contentLength / 2 + 200_000
            let part = try await collect(fresh(middle))
            findings.expect(part == whole.subdata(in: Int(middle.lowerBound)..<Int(middle.upperBound)), "SABR: the middle differs")
            findings.note("SABR: \(all.count >> 10) KB in \(took), the middle matches")
        }
    }

    /// The whole file a megabyte at a time, as the player asks, each range answered in part
    private static func download(_ stream: ResolvedStream, _ findings: inout Findings) async throws -> Data {
        var file = Data()
        while Int64(file.count) < stream.contentLength {
            var request = URLRequest(url: stream.url)
            for (name, value) in stream.headers { request.setValue(value, forHTTPHeaderField: name) }
            let end = min(Int64(file.count) + (1 << 20), stream.contentLength) - 1
            request.setValue("bytes=\(file.count)-\(end)", forHTTPHeaderField: "Range")
            let (data, response) = try await HTTP.data(for: request)
            guard response.statusCode == 206, !data.isEmpty else {
                findings.fail("url: \(response.statusCode) at byte \(file.count)")
                return file
            }
            file += data
        }
        return file
    }

    private static func collect(_ bytes: AsyncThrowingStream<Data, any Error>) async throws -> Data {
        var data = Data()
        for try await chunk in bytes { data += chunk }
        return data
    }
}
