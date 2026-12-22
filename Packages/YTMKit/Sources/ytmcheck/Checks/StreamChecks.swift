import Foundation
@testable import YTMCore

/// Each plain-URL client is checked on its own, so a client YouTube has broken shows even while the next one covers
/// for it.
enum StreamChecks {
    static func run(_ report: Report) async {
        await report.check("signed-out Jam queue lookup") { findings in
            let ids = (Live.songs + [Live.musicVideo]).map(\.id)
            let tracks = try await Live.api.jamTracks(videoIds: ids)
            findings.expect(Set(tracks.map(\.id)) == Set(ids), "Wrong or missing queue entries")
            findings.expect(tracks.allSatisfy { !$0.artists.isEmpty && $0.thumbnail != nil }, "Missing artist or artwork")
        }
        for song in Live.songs + [Live.musicVideo] {
            await report.check("stream \(song.name)") { findings in
                var bitrates: [Int] = []
                for quality in AudioQuality.allCases {
                    let stream = try await Live.api.stream(videoId: song.id, quality: quality)
                    let label = "\(quality)"
                    findings.audit(stream, label, seconds: song.seconds, maxKbps: quality.maxKbps)
                    findings.note("\(label): " + (try await findings.probe(stream, label)))
                    bitrates.append(stream.bitrate)
                }
                findings.expect(bitrates == bitrates.sorted(), "bitrates fall as quality rises: \(bitrates)")
            }
        }

        let resolver = StreamResolver(innerTube: Live.api.innerTube)
        for client in ClientProfile.plainStreamClients {
            await report.check("stream client \(client.name)") { findings in
                for song in Live.songs.prefix(2) {
                    let stream = try await resolver.resolve(videoId: song.id, as: client, maxKbps: nil)
                    findings.audit(stream, song.title, seconds: song.seconds, maxKbps: nil)
                    findings.expect(stream.headers["User-Agent"] == client.userAgent, "\(song.title): not downloaded as \(client.name)")
                    findings.note("\(song.title): " + (try await findings.probe(stream, song.title)))
                }
            }
        }

        // A Cast receiver fetches the URL itself with its own User-Agent, none of our headers, and ranges of its choosing
        await report.check("stream as a Cast receiver") { findings in
            for song in Live.songs.prefix(2) {
                let stream = try await Live.api.stream(videoId: song.id, quality: .high)
                guard stream.sabr == nil else { findings.fail("\(song.title): no plain URL to cast"); continue }
                for range in ["bytes=0-", "bytes=\(stream.contentLength / 2)-"] {
                    var request = URLRequest(url: stream.url)
                    request.setValue(castReceiverAgent, forHTTPHeaderField: "User-Agent")
                    request.setValue(range, forHTTPHeaderField: "Range")
                    let (data, response) = try await HTTP.data(for: request)
                    findings.expect(response.statusCode == 206, "\(song.title): \(response.statusCode) for \(range)")
                    findings.note("\(song.title): \(response.statusCode), \(data.count >> 10) KB for \(range)")
                }
            }
        }
    }

    private static let castReceiverAgent =
        "Mozilla/5.0 (X11; Linux aarch64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 CrKey/1.56.500000"
}
