import Foundation
import Observation
import YTMCore

/// History is saved two seconds after the last play, searches at once as they are tiny. Load both once at launch
/// with `load()` (the player's `start()` does).
@MainActor @Observable public final class LocalHistory {
    public static let shared = LocalHistory(store: .shared)

    /// Newest first, one entry per song.
    public private(set) var history = PlayHistory()
    /// Newest first.
    public private(set) var searches = RecentSearches()

    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let saving = Debounce()
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored public private(set) var isLoaded = false
    @ObservationIgnored private var waitingToSave = false

    init(store: FileStore) {
        self.store = store
    }

    /// Reads both files off the main actor, trying again if the phone was locked.
    public func load() async {
        startLoading()
        await loading?.value
    }

    private func startLoading() {
        guard !isLoaded, loading == nil else { return }
        let store = store
        loading = Task { [weak self] in
            let (saved, searches) = await Self.read(store)
            guard let self else { return }
            loading = nil
            guard let saved else { return }
            isLoaded = true
            // Searches and songs from before the read go on top of the file's, which their saves waited for
            let early = self.searches
            if var merged = searches {
                for query in early.queries.reversed() { merged.record(query) }
                for track in early.played.reversed() { merged.recordPlay(track) }
                self.searches = merged
            }
            if !early.queries.isEmpty || !early.played.isEmpty { saveSearches() }
            // Plays made while the file was locked come first, including their heard state.
            if !saved.tracks.isEmpty {
                let recorded = Set(history.tracks.map(\.id))
                history = PlayHistory(
                    tracks: history.tracks + saved.tracks,
                    skipped: history.skipped.union(saved.skipped.subtracting(recorded))
                )
            }
            if waitingToSave { save() }
        }
    }

    /// For when signed out or with the YouTube history off; nil when nothing has played.
    public var page: Page? {
        guard !history.tracks.isEmpty else { return nil }
        return Page(
            header: PageHeader(
                label: String(localized: "Recently played"), title: String(localized: "History"),
                meta: Formatting.songs(history.tracks.count)
            ),
            sections: [.tracks(TrackSection(title: "", tracks: history.tracks, mode: .section))]
        )
    }

    public func recordSearch(_ query: String) {
        searches.record(query)
        saveSearches()
    }

    public func recordSearchPlay(_ track: Track) {
        // A song tapped again is already first, so nothing is written
        if searches.recordPlay(track) { saveSearches() }
    }

    public func removeSearch(_ query: String) {
        searches.remove(query)
        saveSearches()
    }

    /// Not before the file is read, or a search made at launch would save over the ones in it
    private func saveSearches() {
        if isLoaded { store.save(searches, to: .searches) }
    }

    /// Writes plays still waiting, as when the app leaves the foreground.
    func saveNow() {
        saving.flush { save() }
        if waitingToSave { startLoading() }
    }

    /// Only the player records plays, as each song's sound starts.
    func record(_ track: Track) {
        history.record(track)
        saveSoon()
    }

    /// Lets the play into Home's Speed dial, once it has been heard long enough to count.
    func markHeard(_ id: String) {
        guard history.skipped.contains(id) else { return }
        history.markHeard(id)
        saveSoon()
    }

    /// Returns what `putBack` takes to undo it
    public func remove(_ id: String) -> (track: Track, at: Int)? {
        let removed = history.remove(id)
        if removed != nil { saveSoon() }
        return removed
    }

    public func putBack(_ track: Track, at: Int) {
        history.putBack(track, at: at)
        saveSoon()
    }

    private func saveSoon() {
        saving.schedule { [weak self] in self?.save() }
    }

    private func save() {
        waitingToSave = !isLoaded
        if isLoaded {
            store.saveHistory(history)
        } else {
            startLoading()
        }
    }

    @concurrent
    private static func read(_ store: FileStore) async -> (PlayHistory?, RecentSearches?) {
        let history = try? (store.loadHistory() ?? PlayHistory())
        return (history, store.load(RecentSearches.self, from: .searches))
    }
}
