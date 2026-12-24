import Foundation
import Observation
import YTMCore

/// The phone's own playlists and saved albums, small enough to save whole at each edit
@MainActor @Observable public final class LocalLibraryStore {
    public static let shared = LocalLibraryStore(store: .shared)

    public private(set) var library = LocalLibrary()

    @ObservationIgnored private let store: FileStore
    /// Until the file is read edits are refused, so they never write over it
    @ObservationIgnored private let loader = LockedFileLoader()

    init(store: FileStore) {
        self.store = store
    }

    /// Reads once, again if the file was locked before first unlock
    public func load() async {
        let store = store
        await loader.load {
            await Self.read(store)
        } apply: { [weak self] read in
            self?.library = read
        }
    }

    /// Nil while the file is unread
    @discardableResult
    public func edit<R>(_ change: (inout LocalLibrary) -> R) -> R? {
        guard loader.loaded else { return nil }
        let result = change(&library)
        store.save(library, to: .locals)
        return result
    }

    /// Nil while the file is locked
    func backup() async -> LocalLibrary? {
        await load()
        return loader.loaded ? library : nil
    }

    /// A backup's in place of the phone's, saved at once
    func restore(_ backup: LocalLibrary) {
        loader.markLoaded()
        library = backup
        store.save(library, to: .locals)
    }

    /// Nil while the file is locked, empty for none or one set aside
    @concurrent
    private static func read(_ store: FileStore) async -> LocalLibrary? {
        // Set aside rather than saved over, it may come from a newer build
        store.loadUnlessLocked(LocalLibrary.self, from: .locals, or: LocalLibrary(), settingAside: true)
    }
}
