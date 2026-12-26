import YTMAudio

extension PlayerController {
    /// Runs `listen` with the music paused and the audio session the microphone's, then puts both back, unless the
    /// music was paused for another reason since
    func whileListening<T: Sendable>(
        lost: @escaping @MainActor () -> Void, _ listen: @Sendable () async throws -> T
    ) async throws -> T {
        guard let listeningSession else { throw AudioFailure.microphone }
        defer {
            // First, as the play sets the session up after
            listeningSession.endListening()
            if resumesAfterListening {
                resumesAfterListening = false
                setPaused(false, user: false)
            }
        }
        if playsUnlessPaused {
            setPaused(true, user: false)
            resumesAfterListening = true
            try await Task.sleep(for: listenDelay)
        }
        // Played again meanwhile
        guard !isPlaying else { throw CancellationError() }
        guard await listeningSession.beginListening(lost: lost) else { throw AudioFailure.microphone }
        return try await listen()
    }
}
