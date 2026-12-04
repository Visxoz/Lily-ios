import AppIntents

// Nonisolated like the protocols' statics, `perform` alone on the main actor
// Also built into the widget for its buttons, the system performs them in the app

nonisolated struct PlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play"

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.play)
        #endif
        return .result()
    }
}

nonisolated struct PauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause"

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.pause)
        #endif
        return .result()
    }
}

nonisolated struct NextSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next song"

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.next)
        #endif
        return .result()
    }
}

nonisolated struct PreviousSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous song"

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.previous)
        #endif
        return .result()
    }
}
