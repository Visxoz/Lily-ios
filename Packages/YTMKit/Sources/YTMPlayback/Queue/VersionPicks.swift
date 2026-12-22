import Foundation
import YTMCore

/// Versions picked by hand by the original's video ID, the least recently picked dropped past the limit
struct VersionPicks: Codable, Sendable {
    static let limit = 500

    private struct Pick: Codable, Sendable {
        /// Kept so a sheet opened on the version offers the way back
        let original: Track
        let version: Track
        let picked: Date
    }

    private var picks: [String: Pick] = [:]

    init() {}

    /// One by one, so a pick that won't read loses only itself
    init(from decoder: any Decoder) throws {
        picks = try decoder.singleValueContainer().decode([String: Readable<Pick>].self).compactMapValues(\.value)
    }

    func encode(to encoder: any Encoder) throws {
        try picks.encode(to: encoder)
    }

    func version(of id: String) -> Track? {
        picks[id]?.version
    }

    /// The song `id` plays in place of, nil for one not picked, the newest pick when two share it
    func original(of id: String) -> Track? {
        picks.values.lazy.filter { $0.version.id == id }.max { $0.picked < $1.picked }?.original
    }

    /// The original itself takes the pick back, and a version loses its own pick so none ever leads to another
    mutating func pick(_ version: Track, for original: Track, now: Date = .now) {
        guard version.id != original.id else {
            picks[original.id] = nil
            return
        }
        picks[version.id] = nil
        if picks[original.id] == nil, picks.count >= Self.limit, let oldest = picks.min(by: { $0.value.picked < $1.value.picked })?.key {
            picks[oldest] = nil
        }
        picks[original.id] = Pick(original: original.unrated, version: version.unrated, picked: now)
    }
}

extension PlayerController {
    /// The song `track` plays in place of and the version playing for it, `track` for both when none is picked
    public func versionPick(for track: Track) -> (original: Track, version: Track) {
        let original = versionPicks?.original(of: track.id) ?? track
        return (original, versionPicks?.version(of: original.id) ?? original)
    }

    /// Plays `version` wherever `original` would from now on, at once should it be playing, the original taking the
    /// pick back, never remembered while the file is locked
    public func pickVersion(_ version: Track, for original: Track) {
        guard canReplaceQueue else { return }
        let old = versionPick(for: original).version
        guard version.id != old.id else { return }
        versionPicks?.pick(version, for: original)
        if let versionPicks { store.save(versionPicks, to: .versions) }
        let playing = queue.current?.id == old.id
        _ = queue.replace(where: { $0.id == old.id }, with: version)
        guard playing else { return queueEdited() }
        forgetCurrentRefusal()
        playback.failures = 0
        startCurrent(blending: true)
    }

    /// Puts the version picked for `track` in its place across the queue, offline only should it be on the phone
    /// while the original is
    func withPickedVersion(_ track: Track) -> Track {
        guard jamGuest == nil, let version = versionPicks?.version(of: track.id) else { return track }
        if isJamSelection(track.id), !version.seedsRadio || settings.blocked.has(version) || settings.value.blockAI { return track }
        if downloads.online == false, localStream(version.id) == nil, localStream(track.id) != nil { return track }
        _ = queue.replace(where: { $0.id == track.id }, with: version)
        return version
    }

    /// A version picked by hand, which the automatic song version swap leaves be
    func isPickedVersion(_ id: String) -> Bool {
        versionPicks?.original(of: id) != nil
    }

    /// Read again on return should the file have been locked at launch, nothing picked meanwhile as none is kept
    public func loadVersionPicks() async {
        guard versionPicks == nil, let read = await Self.readVersionPicks(store), versionPicks == nil else { return }
        versionPicks = read
    }

    /// Nil while the file is locked, so nothing saves over it
    @concurrent
    static func readVersionPicks(_ store: FileStore) async -> VersionPicks? {
        store.loadUnlessLocked(VersionPicks.self, from: .versions, or: VersionPicks())
    }
}
