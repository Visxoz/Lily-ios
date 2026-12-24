import Foundation
import Observation
import YTMCore

/// Saved as settings.json two seconds after the last change. Call `load()` once at launch, before anything changes
/// it, as the player's `start()` does.
@MainActor @Observable public final class SettingsStore {
    public static let shared = SettingsStore(store: .shared)

    public var value = Settings() {
        didSet {
            cachedBlocked = nil
            guard isLoaded, value != oldValue else { return }
            saving.schedule { [weak self] in self?.write() }
        }
    }

    /// The saved settings have been read, so changes are saved from now on.
    public private(set) var isLoaded = false

    /// The AI artists list while wanted, never saved, unobserved as no view shows it
    @ObservationIgnored var listed: ListedArtists? {
        didSet { cachedBlocked = nil }
    }

    /// Video IDs YouTube labels AI, asked only while blocking AI is on, never saved, unobserved as no view shows it
    @ObservationIgnored var tagged: Set<String> = [] {
        didSet { cachedBlocked = nil }
    }

    /// Ratings set or read this session by video ID, never saved, cleared as the account changes
    @ObservationIgnored private var ratingStorage: [String: Rating] = [:]
    @ObservationIgnored private let ratingSlots = StripedObservation()
    @ObservationIgnored private var cachedBlocked: Blocked?

    public internal(set) var ratings: [String: Rating] {
        get { ratingStorage }
        set {
            let old = ratingStorage
            ratingStorage = newValue
            if newValue.isEmpty {
                if !old.isEmpty {
                    ratingSlots.notify(old.keys)
                    if value.skipDisliked { cachedBlocked = nil }
                }
                return
            }
            var changed: [String] = []
            for (id, rating) in newValue where old[id] != rating { changed.append(id) }
            for id in old.keys where newValue[id] == nil { changed.append(id) }
            guard !changed.isEmpty else { return }
            ratingSlots.notify(changed)
            if value.skipDisliked { cachedBlocked = nil }
        }
    }

    /// O(1) single-song rating update, redrawing only views observing that song's bucket
    func setRating(_ rating: Rating, for id: String) {
        guard ratingStorage[id] != rating else { return }
        ratingStorage[id] = rating
        ratingSlots.notify(id)
        if value.skipDisliked { cachedBlocked = nil }
    }

    /// This session's rating of `track`, else what its list said
    public func rating(of track: Track) -> Rating {
        ratingSlots.observe(track.id)
        return ratingStorage[track.id] ?? track.rating
    }

    /// What every queue, radio, shuffle and smart download leaves out
    var blocked: Blocked {
        if let cachedBlocked { return cachedBlocked }
        let built = Blocked(
            artists: value.blockedArtists, listed: listed, explicit: value.explicitFilter != .off, songs: value.blockedSongIDs,
            disliked: value.skipDisliked ? ratingStorage : nil, spared: value.sparedArtists, tagged: tagged
        )
        cachedBlocked = built
        return built
    }

    /// Whether the AI list, loaded only while blocking it is on, names `artist`
    public func isAIListed(_ artist: ArtistRef) -> Bool {
        listed?.has(artist.name) == true
    }

    /// Whether YouTube labels `track` AI, known only for songs asked about while blocking it is on
    public func isAITagged(_ track: Track) -> Bool {
        tagged.contains(track.id)
    }

    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let saving = Debounce()
    @ObservationIgnored private let loader = LockedFileLoader()

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once, later calls wait for the first or read again if the file was locked. A missing file leaves the
    /// defaults, and an undecodable one is set aside first.
    public func load() async {
        let store = store
        await loader.load {
            await Self.read(store)
        } apply: { [weak self] saved in
            guard let self else { return }
            if let saved { value = saved }
            isLoaded = true
        }
    }

    /// Writes a change still waiting, as when the app leaves the foreground.
    func saveNow() {
        saving.flush(write)
    }

    private func write() {
        store.save(value, to: .settings)
    }

    @concurrent
    private static func read(_ store: FileStore) async -> Settings?? {
        // Nil while locked, `.some(nil)` with no file or one set aside, so what's set already stays
        store.loadUnlessLocked(Settings?.self, from: .settings, or: nil, settingAside: true)
    }
}
