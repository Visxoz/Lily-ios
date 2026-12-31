import AppIntents
import YTMCore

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

/// One of the account's playlists by its YouTube ID, or one kept on the phone by its own
nonisolated struct PlaylistEntity: AppEntity, Equatable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static let defaultQuery = PlaylistQuery()

    let id: String
    let title: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    /// Liked music has a shortcut of its own
    init?(_ card: Card) {
        guard card.kind == .playlist, card.route != .likedSongs else { return nil }
        self.init(id: card.id, title: card.title)
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

nonisolated struct PlaylistQuery: EntityStringQuery {
    /// One not listed, as offline, keeps its ID so a saved shortcut still plays it
    @MainActor func entities(for ids: [String]) async throws -> [PlaylistEntity] {
        // Only the account's own may need YouTube
        let local = await AppModel.shared.localPlaylistEntities()
        let listed = ids.allSatisfy { id in local.contains { $0.id == id } } ? local : await AppModel.shared.playlistEntities()
        return ids.map { id in listed.first { $0.id == id } ?? PlaylistEntity(id: id, title: String(localized: "Playlist")) }
    }

    @MainActor func entities(matching text: String) async throws -> [PlaylistEntity] {
        let listed = await AppModel.shared.playlistEntities()
        return await offMain {
            guard let typed = RowQuery(text) else { return listed }
            return listed.filter { typed.matches(RowQuery.key($0.title)) }
        }
    }

    @MainActor func suggestedEntities() async throws -> [PlaylistEntity] {
        await AppModel.shared.playlistEntities()
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    nonisolated static let title: LocalizedStringResource = "Play playlist"

    @Parameter(title: "Playlist") var playlist: PlaylistEntity

    nonisolated init() {}

    @MainActor func perform() async throws -> some IntentResult {
        try await run(.playlist(playlist))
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
            intent: PlayPlaylistIntent(),
            phrases: ["Play \(\.$playlist) in \(.applicationName)", "Play my \(\.$playlist) playlist in \(.applicationName)"],
            shortTitle: "Play playlist", systemImageName: "music.note.list"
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
