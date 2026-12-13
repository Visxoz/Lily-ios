import YTMCore

/// Where episodes were left and each show's speed, newest first
struct EpisodeMemory: Codable, Equatable, Sendable {
    static let positionLimit = 200
    static let speedLimit = 100
    /// Well past a long show's back catalogue so Hide listened keeps it hidden
    static let listenedLimit = 2000
    /// Left nearer the start than this, or nearer the end than `endSeconds`, an episode starts over
    static let startSeconds = 10.0
    static let endSeconds = 30.0
    /// Tracks this long keep their place as episodes do
    static let longSeconds = 20.0 * 60

    private struct Kept: Codable, Equatable, Sendable {
        let id: String
        let value: Double
        /// A position's episode length when known, for its bar on rows
        var length: Double?
    }

    private enum CodingKeys: String, CodingKey {
        case positions, speeds, listened
    }

    private var positions: [Kept] = []
    private var speeds: [Kept] = []
    /// Heard to the end or marked, kept until marked not listened
    private(set) var listened: [String] = []

    init() {}

    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        positions = try file.decode([Kept].self, forKey: .positions)
        speeds = try file.decode([Kept].self, forKey: .speeds)
        // Older files have none
        listened = try file.decodeIfPresent([String].self, forKey: .listened) ?? []
    }

    /// Whether it keeps its place, `length` being the player's, 0 when unknown
    static func keeps(_ track: Track, length: Double) -> Bool {
        track.isEpisode || max(length, track.seconds) >= longSeconds
    }

    /// Only ever kept for an episode or a long track
    func position(of track: Track) -> Double? {
        positions.first { $0.id == track.id }?.value
    }

    func isListened(_ track: Track) -> Bool {
        track.isEpisode && listened.contains(track.id)
    }

    /// How far through it was left, nil without a place or a length
    func part(of track: Track) -> Double? {
        guard track.isEpisode, let kept = positions.first(where: { $0.id == track.id }),
              let length = kept.length ?? track.duration.map(Double.init), length > 0
        else { return nil }
        return min(kept.value / length, 1)
    }

    func speed(of track: Track?) -> Double? {
        Self.show(of: track).flatMap { show in speeds.first { $0.id == show }?.value }
    }

    /// Nil for a song, which keeps the speed in Settings
    static func show(of track: Track?) -> String? {
        track.flatMap { $0.isEpisode ? $0.showId : nil }
    }

    /// Shorter songs are never kept, `length` is 0 when unknown
    mutating func leave(_ track: Track, at position: Double, length: Double) {
        guard Self.keeps(track, length: length) else { return }
        // Never over on its first ticks, and one of 30 s or less only in its last second
        let tail = length > Self.endSeconds ? Self.endSeconds : 1
        let ended = length > 0 && position >= Self.startSeconds && position > length - tail
        // An episode's end marks it listened
        if ended, track.isEpisode, !listened.contains(track.id) { listened.putFirst(track.id, limit: Self.listenedLimit) }
        let kept = position < Self.startSeconds || ended ? nil : Kept(id: track.id, value: position, length: length > 0 ? length : nil)
        Self.set(&positions, track.id, kept, limit: Self.positionLimit)
    }

    /// Either way its place is forgotten
    mutating func setListened(_ id: String, _ on: Bool) {
        Self.set(&positions, id, nil, limit: Self.positionLimit)
        listened.removeAll { $0 == id }
        if on { listened.putFirst(id, limit: Self.listenedLimit) }
    }

    /// Nil follows Settings again
    mutating func setSpeed(_ speed: Double?, forShow id: String) {
        Self.set(&speeds, id, speed.map { Kept(id: id, value: $0) }, limit: Self.speedLimit)
    }

    /// Puts `newer`'s entries first, a removal in it not carried over
    mutating func merge(_ newer: EpisodeMemory) {
        for kept in newer.positions.reversed() { Self.set(&positions, kept.id, kept, limit: Self.positionLimit) }
        for kept in newer.speeds.reversed() { Self.set(&speeds, kept.id, kept, limit: Self.speedLimit) }
        for id in newer.listened.reversed() {
            listened.removeAll { $0 == id }
            listened.putFirst(id, limit: Self.listenedLimit)
        }
    }

    private static func set(_ list: inout [Kept], _ id: String, _ kept: Kept?, limit: Int) {
        list.removeAll { $0.id == id }
        if let kept { list.putFirst(kept, limit: limit) }
    }
}

private extension Array {
    /// Moves it first, the oldest going past `limit`
    mutating func putFirst(_ element: Element, limit: Int) {
        insert(element, at: 0)
        if count > limit { removeLast(count - limit) }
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
        guard let current, EpisodeMemory.keeps(current, length: playback.duration),
              playback.started || playback.resume?.id == current.id else { return }
        leave(current, at: sessionPosition, length: playback.duration)
    }

    /// On a gapless advance, as a trimmed tail can move on before the last 30 s
    func endPlace() {
        guard let current else { return }
        let length = max(playback.duration, current.seconds)
        leave(current, at: length, length: length)
    }

    private func leave(_ track: Track, at position: Double, length: Double) {
        var kept = episodes
        kept.leave(track, at: position, length: length)
        guard kept != episodes else { return }
        episodes = kept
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

    public func isListened(_ track: Track) -> Bool {
        episodes.isListened(track)
    }

    /// How far through an episode was left, for its bar
    public func listenedPart(of track: Track) -> Double? {
        episodes.part(of: track)
    }

    /// An episode left part way, known even without a length
    public func hasPlace(_ track: Track) -> Bool {
        track.isEpisode && episodes.position(of: track) != nil
    }

    /// For Hide listened, newest first
    public var listenedEpisodes: [String] { episodes.listened }

    public func setListened(_ track: Track, _ listened: Bool) {
        guard track.isEpisode else { return }
        var marked = episodes
        marked.setListened(track.id, listened)
        guard marked != episodes else { return }
        episodes = marked
        saveEpisodesSoon()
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
