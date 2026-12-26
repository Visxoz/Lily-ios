import Foundation
@testable import YTMAudio
@testable import YTMCore

/// A song's own sound through the signature and Shazam, then back to YouTube Music.
enum RecognitionChecks {
    static func run(_ report: Report) async {
        await report.check("recognition") { findings in
            let song = Live.songs[1]
            let json = try await StreamResolver(innerTube: Live.api.innerTube).player(videoId: song.id, as: .visionOS)
            let stream = try StreamResolver.stream(in: json, userAgent: ClientProfile.visionOS.userAgent, maxKbps: nil, itag: 140)
            let file = try await Live.download(stream.url, headers: stream.headers, length: stream.contentLength)
            let sound = try signature(of: file, from: 60, seconds: 6)
            findings.note("\(sound.data.count) bytes for \(sound.milliseconds) ms")
            guard let heard = try await Shazam.song(signature: sound.data, milliseconds: sound.milliseconds) else {
                return findings.fail("\(song.title): Shazam doesn't know it")
            }
            findings.expect(LyricsMatch.sameName(song.track, title: heard.title, artist: heard.artist), "heard \(heard.title), \(heard.artist)")
            findings.expect(heard.artwork.flatMap(URL.init(string:)).map { HTTP.isAllowed($0) } == true, "artwork at \(heard.artwork ?? "nowhere")")
            let track = await Live.api.track(for: heard)
            findings.expect(track != nil, "\(heard.query): not found on YouTube Music")
            findings.note("\(heard.title), \(heard.artist), \(heard.album), \(track?.id ?? "no track")")
        }
    }

    private static func signature(of file: Data, from start: Double, seconds: Double) throws -> AudioSignature {
        let url = Live.directory.appending(path: "recognition")
        try FileManager.default.createDirectory(at: Live.directory, withIntermediateDirectories: true)
        try file.write(to: url)
        let source = try file.withUnsafeBytes { bytes in
            let source = try PacketSources.make(sniffing: bytes)
            try source.parse(bytes)
            return source
        }
        guard let format = source.format else { throw AudioFailure.unsupported }
        let decoder = try PacketDecoder(source: format, file: FileHandle(forReadingFrom: url))
        guard let resampler = Resampler(from: decoder.sampleRate, to: SignatureMaker.rate), let maker = SignatureMaker() else {
            throw AudioFailure.unsupported
        }
        let state = PacketDecoder.SourceState(
            packets: source.packets, available: Int64(file.count), complete: true, trailingFrames: source.trailingFrames
        )
        decoder.seek(to: Int64(start * decoder.sampleRate))
        while maker.seconds < seconds, case .frames(let count) = try decoder.supply(state) {
            resampler.add(decoder.samples(0), count: count, maker.add)
            decoder.consume(count)
        }
        return maker.signature
    }
}
