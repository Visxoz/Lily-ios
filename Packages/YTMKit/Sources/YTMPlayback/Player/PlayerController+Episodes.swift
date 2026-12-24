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
    private var positionMap: [String: Kept] = [:]
    private var speedMap: [String: Double] = [:]
    private var listenedSet: Set<String> = []

    init() {}

    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        // Within a day, as a backup's could be too big to seek to
        positions = try file.decode([Kept].self, forKey: .positions).filter { (0...86_400).contains($0.value) }
        // Only speeds the app offers, as a backup's could be any number
        speeds = try file.decode([Kept].self, forKey: .speeds).filter { Settings.speeds.contains($0.value) }
        // Older files have none
        listened = try file.decodeIfPresent([String].self, forKey: .listened) ?? []
        rebuildIndices()
    }

    func encode(to encoder: any Encoder) throws {
        var file = encoder.container(keyedBy: CodingKeys.self)
        try file.encode(positions, forKey: .positions)
        try file.encode(speeds, forKey: .speeds)
        try file.encode(listened, forKey: .listened)
    }

    static func == (lhs: EpisodeMemory, rhs: EpisodeMemory) -> Bool {
        lhs.positions == rhs.positions && lhs.speeds == rhs.speeds && lhs.listened == rhs.listened
    }

    /// Whether it keeps its place, `length` being the player's, 0 when unknown
    static func keeps(_ track: Track, length: Double) -> Bool {
        track.isEpisode || max(length, track.seconds) >= longSeconds
    }

    /// Only ever kept for an episode or a long track
    func position(of track: Track) -> Double? {
        positionMap[track.id]?.value
    }

    func isListened(_ track: Track) -> Bool {
        track.isEpisode && listenedSet.contains(track.id)
    }

    /// How far through it was left, nil without a place or a length
    func part(of track: Track) -> Double? {
        guard track.isEpisode, let kept = positionMap[track.id],
              let length = kept.length ?? track.duration.map(Double.init), length > 0
        else { return nil }
        return min(kept.value / length, 1)
    }

    func speed(of track: Track?) -> Double? {
        Self.show(of: track).flatMap { speedMap[$0] }
    }

    /// Nil for a song, which keeps the speed in Settings
    static func show(of track: Track?) -> String? {
        track.flatMap { $0.isEpisode ? $0.showId : nil }
    }

    /// Shorter songs are never kept, `length` is 0 when unknown
    @discardableResult
    mutating func leave(_ track: Track, at position: Double, length: Double) -> (changed: Bool, positionChanged: Bool, evicted: Bool, listenedChanged: Bool) {
        guard Self.keeps(track, length: length) else { return (false, false, false, false) }
        // Never over on its first ticks, and one of 30 s or less only in its last second
        let tail = length > Self.endSeconds ? Self.endSeconds : 1
        let ended = length > 0 && position >= Self.startSeconds && position > length - tail
        var listenedChanged = false
        // An episode's end marks it listened
        if ended, track.isEpisode, listenedSet.insert(track.id).inserted {
            listened.insert(track.id, at: 0)
            if listened.count > Self.listenedLimit {
                for dropped in listened[Self.listenedLimit...] { listenedSet.remove(dropped) }
                listened.removeLast(listened.count - Self.listenedLimit)
            }
            listenedChanged = true
        }
        let kept = position < Self.startSeconds || ended ? nil : Kept(id: track.id, value: position, length: length > 0 ? length : nil)
        let positionResult = setPosition(track.id, kept)
        return (positionResult.changed || listenedChanged, positionResult.changed, positionResult.evicted, listenedChanged)
    }

    /// Either way its place is forgotten
    @discardableResult
    mutating func setListened(_ id: String, _ on: Bool) -> (changed: Bool, positionChanged: Bool, listenedChanged: Bool) {
        let positionChanged = setPosition(id, nil).changed
        let hadListened = listenedSet.contains(id)
        if on, hadListened, listened.first == id {
            return (positionChanged, positionChanged, false)
        }
        if hadListened {
            listenedSet.remove(id)
            listened.removeAll { $0 == id }
        }
        var listenedChanged = hadListened && !on
        if on {
            listened.insert(id, at: 0)
            listenedSet.insert(id)
            if listened.count > Self.listenedLimit {
                for dropped in listened[Self.listenedLimit...] { listenedSet.remove(dropped) }
                listened.removeLast(listened.count - Self.listenedLimit)
            }
            listenedChanged = true
        }
        return (positionChanged || listenedChanged, positionChanged, listenedChanged)
    }

    /// Nil follows Settings again
    @discardableResult
    mutating func setSpeed(_ speed: Double?, forShow id: String) -> Bool {
        let old = speedMap[id]
        if old == speed, speed == nil || speeds.first?.id == id { return false }
        if old != nil { speeds.removeAll { $0.id == id } }
        if let speed {
            speeds.insert(Kept(id: id, value: speed), at: 0)
            speedMap[id] = speed
            if speeds.count > Self.speedLimit {
                for dropped in speeds[Self.speedLimit...] { speedMap[dropped.id] = nil }
                speeds.removeLast(speeds.count - Self.speedLimit)
            }
        } else {
            speedMap[id] = nil
        }
        return true
    }

    /// Puts `newer`'s entries first, a removal in it not carried over
    mutating func merge(_ newer: EpisodeMemory) {
        positions = Self.mergeUnique(newer.positions, over: positions, limit: Self.positionLimit, id: \.id)
        speeds = Self.mergeUnique(newer.speeds, over: speeds, limit: Self.speedLimit, id: \.id)
        listened = Self.mergeUnique(newer.listened, over: listened, limit: Self.listenedLimit, id: \.self)
        rebuildIndices()
    }

    private mutating func setPosition(_ id: String, _ kept: Kept?) -> (changed: Bool, evicted: Bool) {
        let old = positionMap[id]
        if old == kept, kept == nil || positions.first?.id == id { return (false, false) }
        if old != nil { positions.removeAll { $0.id == id } }
        var evicted = false
        if let kept {
            positions.insert(kept, at: 0)
            positionMap[id] = kept
            if positions.count > Self.positionLimit {
                for dropped in positions[Self.positionLimit...] { positionMap[dropped.id] = nil }
                positions.removeLast(positions.count - Self.positionLimit)
                evicted = true
            }
        } else {
            positionMap[id] = nil
        }
        return (true, evicted)
    }

    private mutating func rebuildIndices() {
        positionMap.removeAll(keepingCapacity: true)
        positionMap.reserveCapacity(positions.count)
        for kept in positions where positionMap[kept.id] == nil { positionMap[kept.id] = kept }
        speedMap.removeAll(keepingCapacity: true)
        speedMap.reserveCapacity(speeds.count)
        for kept in speeds where speedMap[kept.id] == nil { speedMap[kept.id] = kept.value }
        listenedSet = Set(listened)
    }

    private static func mergeUnique<T>(_ newer: [T], over older: [T], limit: Int, id: (T) -> String) -> [T] {
        var seen = Set<String>()
        let cap = min(newer.count + older.count, limit)
        seen.reserveCapacity(cap)
        var merged: [T] = []
        merged.reserveCapacity(cap)
        for entry in newer where seen.insert(id(entry)).inserted {
            merged.append(entry)
            if merged.count == limit { return merged }
        }
        for entry in older where seen.insert(id(entry)).inserted {
            merged.append(entry)
            if merged.count == limit { return merged }
        }
        return merged
    }
}

extension PlayerController {
    /// Replaces episode state from launch or a backup restore, refreshing podcast row observers
    func restoreEpisodes(_ restored: EpisodeMemory) {
        episodesStorage = restored
        episodesLoaded = true
        episodePositionsRevision &+= 1
        episodeListenedRevision &+= 1
    }

    /// Set only on a change, as it is observed
    func updateShowSpeed() {
        let own = episodesStorage.speed(of: current)
        if showSpeed != own { showSpeed = own }
    }

    /// For every episode of the playing one's show, nil following Settings again
    public func setShowSpeed(_ speed: Double?) {
        guard let show = EpisodeMemory.show(of: current), episodesStorage.setSpeed(speed, forShow: show) else { return }
        applySpeed()
        saveEpisodesSoon()
    }

    func speed(for track: Track?) -> Double {
        syncingJam && track?.isEpisode != true ? 1 : episodesStorage.speed(of: track) ?? settings.value.speed
    }

    func applySpeed() {
        updateShowSpeed()
        let wanted = speed(for: current)
        guard audio.speed != wanted else { return }
        audio.speed = wanted
        playbackSpeed = wanted
        nowPlaying?.speed = wanted
        if playback.started { publishPlayback() }
    }

    /// On a skip, pause, stop or session save, and each minute playing
    func keepEpisodePosition() {
        episodeTicks = 0
        // Stopped, it was kept then
        guard let current, EpisodeMemory.keeps(current, length: playback.duration),
              playback.started || playback.resume?.id == current.id else { return }
        leave(current, at: sessionPosition, length: playback.duration)
    }

    /// On a gapless advance, as a trimmed tail can move on before the last 30 s; `position` lets the end test decide instead
    func endPlace(at position: Double? = nil) {
        guard let current else { return }
        let length = max(playback.duration, current.seconds)
        leave(current, at: position ?? length, length: length)
    }

    private func leave(_ track: Track, at position: Double, length: Double) {
        // Neither a Jam guest's song nor Replay's soundtrack touches a place
        guard jamGuest == nil, !isPlayingStorySoundtrack else { return }
        let result = episodesStorage.leave(track, at: position, length: length)
        guard result.changed else { return }
        if (track.isEpisode && result.positionChanged) || result.evicted { episodePositionsRevision &+= 1 }
        if result.listenedChanged { episodeListenedRevision &+= 1 }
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
        guard jamGuest == nil, !isPlayingStorySoundtrack, playback.resume?.id != track.id, let position = episodesStorage.position(of: track) else { return }
        playback.resume = (track.id, position)
    }

    public func isListened(_ track: Track) -> Bool {
        _ = episodeListenedRevision
        return episodesStorage.isListened(track)
    }

    /// How far through an episode was left, for its bar
    public func listenedPart(of track: Track) -> Double? {
        _ = episodePositionsRevision
        return episodesStorage.part(of: track)
    }

    /// An episode left part way, known even without a length
    public func hasPlace(_ track: Track) -> Bool {
        _ = episodePositionsRevision
        return track.isEpisode && episodesStorage.position(of: track) != nil
    }

    /// For Hide listened, newest first
    public var listenedEpisodes: [String] {
        _ = episodeListenedRevision
        return episodesStorage.listened
    }

    public func setListened(_ track: Track, _ listened: Bool) {
        guard track.isEpisode else { return }
        let result = episodesStorage.setListened(track.id, listened)
        guard result.changed else { return }
        if result.positionChanged { episodePositionsRevision &+= 1 }
        if result.listenedChanged { episodeListenedRevision &+= 1 }
        saveEpisodesSoon()
    }

    func saveEpisodesSoon() {
        episodeSaving.schedule { [weak self] in self?.saveEpisodes() }
    }

    func saveEpisodes() {
        guard episodesLoaded else { return }
        // A write now makes a waiting one needless
        episodeSaving.cancel()
        store.save(episodesStorage, to: .episodes)
    }

    /// Read again on return should the file have been locked at launch
    public func loadEpisodes() async {
        guard !episodesLoaded, let read = await Self.readEpisodes(store), !episodesLoaded else { return }
        // Keeps what was set while locked, never yet written
        var merged = read
        merged.merge(episodesStorage)
        let changed = merged != episodesStorage
        episodesStorage = merged
        episodesLoaded = true
        if changed {
            episodePositionsRevision &+= 1
            episodeListenedRevision &+= 1
        }
        applySpeed()
        if merged != read { saveEpisodesSoon() }
    }

    @concurrent
    static func readEpisodes(_ store: FileStore) async -> EpisodeMemory? {
        // Locked before first unlock it reads as none, and a save would lose it
        store.loadUnlessLocked(EpisodeMemory.self, from: .episodes, or: EpisodeMemory())
    }
}
