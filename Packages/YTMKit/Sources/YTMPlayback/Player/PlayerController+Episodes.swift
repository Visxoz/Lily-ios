import YTMCore

/// Where episodes were left and each show's speed, newest first
struct EpisodeMemory: Codable, Equatable, Sendable {
    static let positionLimit = 200
    static let speedLimit = 100
    /// Left nearer the start than this, or nearer the end than `endSeconds`, an episode starts over
    static let startSeconds = 10.0
    static let endSeconds = 30.0

    private struct Kept: Codable, Equatable, Sendable {
        let id: String
        let value: Double
    }

    private var positions: [Kept] = []
    private var speeds: [Kept] = []

    func position(of track: Track) -> Double? {
        track.isEpisode ? positions.first { $0.id == track.id }?.value : nil
    }

    func speed(of track: Track?) -> Double? {
        Self.show(of: track).flatMap { show in speeds.first { $0.id == show }?.value }
    }

    /// Nil for a song, which keeps the speed in Settings
    static func show(of track: Track?) -> String? {
        track.flatMap { $0.isEpisode ? $0.showId : nil }
    }

    /// Songs are never kept, `length` is 0 when unknown
    mutating func leave(_ track: Track, at position: Double, length: Double) {
        guard track.isEpisode else { return }
        let ended = length > 0 && position > length - Self.endSeconds
        Self.set(&positions, track.id, position < Self.startSeconds || ended ? nil : position, limit: Self.positionLimit)
    }

    /// Nil follows Settings again
    mutating func setSpeed(_ speed: Double?, forShow id: String) {
        Self.set(&speeds, id, speed, limit: Self.speedLimit)
    }

    /// Puts `newer`'s entries first, a removal in it not carried over
    mutating func merge(_ newer: EpisodeMemory) {
        for kept in newer.positions.reversed() { Self.set(&positions, kept.id, kept.value, limit: Self.positionLimit) }
        for kept in newer.speeds.reversed() { Self.set(&speeds, kept.id, kept.value, limit: Self.speedLimit) }
    }

    /// Moves it first, the oldest going past `limit`
    private static func set(_ list: inout [Kept], _ id: String, _ value: Double?, limit: Int) {
        list.removeAll { $0.id == id }
        guard let value else { return }
        list.insert(Kept(id: id, value: value), at: 0)
        if list.count > limit { list.removeLast(list.count - limit) }
    }
}

extension PlayerController {
    /// Set only on a change, as it is observed
    func updateShowSpeed() {
        let own = episodes.speed(of: current)
        if showSpeed != own { showSpeed = own }
    }

    /// For every episode of the playing one's show, nil following Settings again
    public func setShowSpeed(_ speed: Double?) {
        guard let show = EpisodeMemory.show(of: current) else { return }
        episodes.setSpeed(speed, forShow: show)
        applySpeed()
        saveEpisodesSoon()
    }

    func speed(for track: Track?) -> Double {
        episodes.speed(of: track) ?? settings.value.speed
    }

    func applySpeed() {
        updateShowSpeed()
        // Speech is never shifted, set before the speed guard returns early
        let pitch = current?.isEpisode == true ? 0 : settings.value.pitch
        if audio.pitch != pitch { audio.pitch = pitch }
        let wanted = showSpeed ?? settings.value.speed
        guard audio.speed != wanted else { return }
        audio.speed = wanted
        playbackSpeed = wanted
        nowPlaying?.speed = wanted
        publishPlayback()
    }

    /// On a skip, pause, stop or session save, and each minute playing
    func keepEpisodePosition() {
        episodeTicks = 0
        // Stopped, it was kept then
        guard let current, current.isEpisode, playback.started || playback.resume?.id == current.id else { return }
        let before = episodes
        episodes.leave(current, at: sessionPosition, length: playback.duration)
        guard episodes != before else { return }
        // Off screen iOS may suspend the app before a waiting write
        if downloads.lyrics.onScreen { saveEpisodesSoon() } else { saveEpisodes() }
    }

    /// From the tick, so a crash or iOS ending the app loses a minute at most
    func keepEpisodeEachMinute() {
        episodeTicks += 1
        if episodeTicks >= 60 { keepEpisodePosition() }
    }

    /// Where it was left, unless told where to start
    func resumeEpisode(_ track: Track) {
        guard playback.resume?.id != track.id, let position = episodes.position(of: track) else { return }
        playback.resume = (track.id, position)
    }

    func saveEpisodesSoon() {
        episodeSaving.schedule { [weak self] in self?.saveEpisodes() }
    }

    func saveEpisodes() {
        guard episodesLoaded else { return }
        // A write now makes a waiting one needless
        episodeSaving.cancel()
        store.save(episodes, to: .episodes)
    }

    /// Read again on return should the file have been locked at launch
    public func loadEpisodes() async {
        guard !episodesLoaded, let read = await Self.readEpisodes(store), !episodesLoaded else { return }
        // Keeps what was set while locked, never yet written
        var merged = read
        merged.merge(episodes)
        episodes = merged
        episodesLoaded = true
        applySpeed()
        if merged != read { saveEpisodesSoon() }
    }

    @concurrent
    static func readEpisodes(_ store: FileStore) async -> EpisodeMemory? {
        // Locked before first unlock it reads as none, and a save would lose it
        store.loadUnlessLocked(EpisodeMemory.self, from: .episodes, or: EpisodeMemory())
    }
}
