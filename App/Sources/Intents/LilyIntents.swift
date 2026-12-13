import AppIntents

// A mutable stored parameter can't be nonisolated, so only statics and init are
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

struct SleepTimerIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "Sleep timer"

    @Parameter(title: "Minutes", controlStyle: .field, inclusiveRange: (1, 720), requestValueDialog: "For how many minutes?")
    var minutes: Int

    nonisolated init() {}

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.sleepTimer(minutes: minutes))
        return .result()
    }
}

nonisolated struct PlayLikedSongsIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play liked songs"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.likedSongs)
        return .result()
    }
}

nonisolated struct ShuffleDownloadsIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Shuffle downloads"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.shuffleDownloads)
        return .result()
    }
}

nonisolated struct LikeSongIntent: AppIntent {
    static let title: LocalizedStringResource = "Like this song"

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.likeCurrent)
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
        AppShortcut(
            intent: PlayLikedSongsIntent(), phrases: ["Play my liked songs in \(.applicationName)", "Play liked songs in \(.applicationName)"],
            shortTitle: "Liked music", systemImageName: "hand.thumbsup.fill"
        )
        AppShortcut(
            intent: ShuffleDownloadsIntent(), phrases: ["Shuffle my downloads in \(.applicationName)", "Shuffle downloads in \(.applicationName)"],
            shortTitle: "Shuffle downloads", systemImageName: "shuffle"
        )
        AppShortcut(
            intent: LikeSongIntent(), phrases: ["Like this song in \(.applicationName)", "Like the song in \(.applicationName)"],
            shortTitle: "Like", systemImageName: "hand.thumbsup"
        )
    }
}

/// Spoken by Siri, or shown by Shortcuts, in place of acting
nonisolated private struct Refusal: Error, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource
}

func run(_ action: AppAction) async throws {
    if let refusal = await AppModel.shared.perform(action) { throw Refusal(localizedStringResource: refusal) }
}
