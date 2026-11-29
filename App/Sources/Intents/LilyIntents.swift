import AppIntents

// Nonisolated, as the protocols' static requirements are, with only `perform` on the main actor where the model is

nonisolated struct PlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.play)
        return .result()
    }
}

nonisolated struct PauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.pause)
        return .result()
    }
}

nonisolated struct NextSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next song"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.next)
        return .result()
    }
}

nonisolated struct PreviousSongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous song"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.previous)
        return .result()
    }
}

// Its parameter, a mutable stored property, can't be nonisolated, so only the statics and init are
struct SearchIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "Search Lily"
    nonisolated static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Search for") var phrase: String

    nonisolated init() {}

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.search(phrase))
        return .result()
    }
}

nonisolated struct LilyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayIntent(), phrases: ["Play \(.applicationName)", "Resume \(.applicationName)"],
            shortTitle: "Play", systemImageName: "play.fill"
        )
        AppShortcut(intent: PauseIntent(), phrases: ["Pause \(.applicationName)"], shortTitle: "Pause", systemImageName: "pause.fill")
        AppShortcut(
            intent: NextSongIntent(), phrases: ["Next song in \(.applicationName)", "Skip this song in \(.applicationName)"],
            shortTitle: "Next song", systemImageName: "forward.fill"
        )
        AppShortcut(
            intent: PreviousSongIntent(), phrases: ["Previous song in \(.applicationName)"],
            shortTitle: "Previous song", systemImageName: "backward.fill"
        )
        AppShortcut(
            intent: SearchIntent(), phrases: ["Search \(.applicationName)", "Search in \(.applicationName)"],
            shortTitle: "Search", systemImageName: "magnifyingglass"
        )
    }
}

/// Spoken by Siri, or shown by Shortcuts, in place of acting
nonisolated private struct Refusal: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

private func run(_ action: AppAction) async throws {
    if let refusal = await AppModel.shared.perform(action) { throw Refusal(message: refusal) }
}
