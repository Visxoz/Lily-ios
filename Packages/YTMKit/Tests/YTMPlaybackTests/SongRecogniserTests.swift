import Foundation
import Synchronization
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@Suite struct SongRecogniserTests {
    private let song = RecognisedSong(title: "Song", artist: "Band", album: "", artwork: nil)

    /// The song after `answers`, one a lookup, and how many were asked
    private func outcome(_ answers: [Result<RecognisedSong?, YTMError>]) async throws -> (song: RecognisedSong?, asked: Int) {
        let (signatures, sink) = AsyncStream.makeStream(of: AudioSignature.self)
        for _ in answers { sink.yield(AudioSignature(data: Data(), milliseconds: 0)) }
        sink.finish()
        let asked = Mutex(0)
        let song = try await SongRecogniser.song(heardIn: signatures) { _ in
            try answers[asked.withLock { asked in
                defer { asked += 1 }
                return asked
            }].get()
        }
        return (song, asked.withLock { $0 })
    }

    @Test func stopsAtTheFirstMatch() async throws {
        let heard = try await outcome([.success(nil), .failure(.offline), .success(song), .success(nil)])
        #expect(heard.song == song && heard.asked == 3)
    }

    @Test func anInputThatStopsBeforeASignatureIsAFailure() async {
        await #expect(throws: AudioFailure.microphone) { try await outcome([]) }
    }

    @Test func failsOnlyIfTheLastLookupDid() async throws {
        #expect(try await outcome([.failure(.offline), .success(nil)]).song == nil)
        await #expect(throws: YTMError.offline) { try await outcome([.success(nil), .failure(.offline)]) }
    }
}
