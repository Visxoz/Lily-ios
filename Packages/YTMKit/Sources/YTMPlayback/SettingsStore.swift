import Foundation
import Observation
import YTMCore

/// Saved as settings.json two seconds after the last change. Call `load()` once at launch, before anything changes
/// it; the player's `start()` does.
@MainActor @Observable public final class SettingsStore {
    public static let shared = SettingsStore(store: .shared)

    public var value = Settings() {
        didSet {
            guard isLoaded, value != oldValue else { return }
            saving.schedule { [weak self] in self?.write() }
        }
    }

    /// The saved settings have been read, so changes are saved from now on.
    public private(set) var isLoaded = false

    /// The AI artists list while wanted, never saved, unobserved as no view shows it
    @ObservationIgnored var listed: ListedArtists?

    /// Video IDs YouTube labels AI, asked only while blocking AI is on, never saved, unobserved as no view shows it
    @ObservationIgnored var tagged: Set<String> = []

    /// Ratings set or read this session by video ID, never saved, cleared as the account changes
    public internal(set) var ratings: [String: Rating] = [:]

    /// This session's rating of `track`, else what its list said
    public func rating(of track: Track) -> Rating {
        ratings[track.id] ?? track.rating
    }

    /// What every queue, radio, shuffle and smart download leaves out
    var blocked: Blocked {
        Blocked(
            artists: value.blockedArtists, listed: listed, explicit: value.explicitFilter != .off, songs: value.blockedSongIDs,
            disliked: value.skipDisliked ? ratings : nil, spared: value.sparedArtists, tagged: tagged
        )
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
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once; later calls wait for the first, or read again if the file was locked. A missing file leaves the
    /// defaults, and an undecodable one is set aside first.
    public func load() async {
        if loading == nil {
            let store = store
            loading = Task { [weak self] in
                let saved = await Self.read(store)
                guard let self else { return }
                // Stays unloaded, so nothing saves defaults over the locked file
                guard let saved else {
                    loading = nil
                    return
                }
                if let saved { value = saved }
                isLoaded = true
            }
        }
        await loading?.value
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
        store.loadSettingAside(Settings?.self, from: .settings, or: nil)
    }
}
