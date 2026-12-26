import AVFAudio
import Observation
import YTMAudio
import YTMCore

/// Names the song playing around the phone and finds it on YouTube Music
@MainActor @Observable public final class SongRecogniser {
    public enum State: Equatable {
        case idle, listening
        /// Without a track when YouTube Music has no sure match
        case matched(RecognisedSong, Track?)
        case noMatch
        /// Only Settings can allow it now
        case microphoneDenied
        /// A sentence to show
        case failed(String)
    }

    public private(set) var state = State.idle
    @ObservationIgnored private let player: PlayerController
    @ObservationIgnored private let allowed: @Sendable () async -> Bool
    @ObservationIgnored private let hear: @Sendable () async throws -> RecognisedSong?
    @ObservationIgnored private let find: @Sendable (RecognisedSong) async -> Track?
    @ObservationIgnored private var listening: Task<Void, Never>?

    public convenience init(player: PlayerController, api: YTMusic) {
        self.init(
            player: player, allowed: { await AVAudioApplication.requestRecordPermission() },
            hear: { try await Microphone.listen { try await SongRecogniser.song(heardIn: $0) } }, find: { await api.track(for: $0) }
        )
    }

    /// So tests need no microphone or network
    init(
        player: PlayerController, allowed: @escaping @Sendable () async -> Bool,
        hear: @escaping @Sendable () async throws -> RecognisedSong?, find: @escaping @Sendable (RecognisedSong) async -> Track?
    ) {
        self.player = player
        self.allowed = allowed
        self.hear = hear
        self.find = find
    }

    public func start() {
        guard state != .listening else { return }
        state = .listening
        let last = listening
        listening = Task { [weak self] in
            // One just cancelled gives the microphone back first
            await last?.value
            guard !Task.isCancelled, let outcome = await self?.recognise(), !Task.isCancelled else { return }
            self?.state = outcome
        }
    }

    /// Back to idle, whatever it was at
    public func cancel() {
        listening?.cancel()
        state = .idle
    }

    private func recognise() async -> State {
        guard await allowed() else { return .microphoneDenied }
        guard !Task.isCancelled else { return .idle }
        do {
            // Found before the music comes back, as the screen still says it's listening
            let match = try await player.whileListening(lost: { [weak self] in self?.cancel() }) { [hear, find] () -> (RecognisedSong, Track?)? in
                guard let song = try await hear() else { return nil }
                return (song, await find(song))
            }
            guard let match else { return .noMatch }
            return .matched(match.0, match.1)
        } catch is CancellationError {
            return .idle
        } catch {
            return .failed((error as? AudioFailure)?.message ?? sentence(for: error))
        }
    }

    /// The first signature Shazam knows. A lookup that fails is made up for by the next, and only the last's failure counts
    nonisolated static func song(
        heardIn signatures: AsyncStream<AudioSignature>,
        lookup: @Sendable (AudioSignature) async throws -> RecognisedSong? = {
            try await Shazam.song(signature: $0.data, milliseconds: $0.milliseconds)
        }
    ) async throws -> RecognisedSong? {
        // Until one comes, as the input can stop before it has heard enough
        var failure: (any Error)? = AudioFailure.microphone
        for await signature in signatures {
            do {
                if let song = try await lookup(signature) { return song }
                failure = nil
            } catch {
                failure = error
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        return nil
    }
}
