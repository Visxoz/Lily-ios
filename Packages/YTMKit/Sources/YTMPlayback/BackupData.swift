import YTMCore

/// What a settings backup can carry besides the settings
public enum BackupSection: CaseIterable, Sendable {
    case locals, replay, lyrics, versions, episodes
}

/// The ticked sections as `SettingsBackup` carries them, each nil when left out, kept in the files' own shapes
public struct BackupData: Codable, Sendable {
    var locals: LocalLibrary?
    var replay: ReplayStats?
    var lyrics: LyricsPicks?
    var versions: VersionPicks?
    var episodes: EpisodeMemory?

    /// As the phone has them now, a section whose file is still locked left out so restoring can't wipe it
    @MainActor
    public init(_ sections: Set<BackupSection>, player: PlayerController, locals store: LocalLibraryStore) async {
        async let localsRead: LocalLibrary? = sections.contains(.locals) ? store.backup() : nil
        async let replayRead: ReplayStats? = sections.contains(.replay) ? player.replay.backup() : nil
        locals = await localsRead
        replay = await replayRead
        if sections.contains(.lyrics), player.lyricsPicksLoaded { lyrics = player.lyricsPicks }
        if sections.contains(.versions) { versions = player.versionPicks }
        if sections.contains(.episodes), player.episodesLoaded { episodes = player.episodes }
    }

    /// In the file, for the restore to name
    public var sections: [BackupSection] {
        BackupSection.allCases.filter {
            switch $0 {
            case .locals: locals != nil
            case .replay: replay != nil
            case .lyrics: lyrics != nil
            case .versions: versions != nil
            case .episodes: episodes != nil
            }
        }
    }

    /// Puts each section in place of the phone's, saved whole at once
    @MainActor
    public func restore(player: PlayerController, locals store: LocalLibraryStore) {
        if let locals { store.restore(locals) }
        if let lyrics {
            // Kept copies don't say which pick they came from, so those whose pick changes go
            let kept = player.downloads.lyrics
            kept.remove(Array(kept.saved.union(kept.asked).filter { player.lyricsPicks[$0].untimed != lyrics[$0].untimed }))
            player.lyricsPicks = lyrics
            player.lyricsPicksLoaded = true
            player.saveLyricsPicks()
        }
        if let versions {
            player.versionPicks = versions
            player.store.save(versions, to: .versions)
        }
        if let episodes {
            player.episodes = episodes
            player.episodesLoaded = true
            player.episodePositionsRevision &+= 1
            player.episodeListenedRevision &+= 1
            player.saveEpisodes()
            player.applySpeed()
        }
        // Last, so small writes commit ahead of its megabyte encode
        if let replay { player.replay.restore(replay) }
    }
}
