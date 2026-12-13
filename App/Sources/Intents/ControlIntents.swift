import AppIntents

// Run by the Control Center controls, built into the widget too, the system performs them in the app
// Hidden from Shortcuts, which already has Play, Pause and Search

nonisolated struct PlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.playPause)
        #endif
        return .result()
    }
}

nonisolated struct OpenSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "Search"
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.search(""))
        #endif
        return .result()
    }
}

nonisolated struct OpenDownloadsIntent: AppIntent {
    static let title: LocalizedStringResource = "Downloads"
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        #if !WIDGET
        try await run(.downloads)
        #endif
        return .result()
    }
}
