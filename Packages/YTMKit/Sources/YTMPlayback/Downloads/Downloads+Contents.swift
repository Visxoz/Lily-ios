import Foundation
import YTMCore

extension Downloads {
    /// A song that failed reads as not downloaded, so its menu offers to try again.
    public func state(of videoId: String) -> DownloadState {
        songSlots.observe(videoId)
        return currentState(of: videoId)
    }

    private func currentState(of videoId: String) -> DownloadState {
        if indexStorage.songs[videoId] != nil { return .downloaded }
        if let box = progressStorage[videoId] { return .downloading(box.fraction) }
        guard wantedIDs.contains(videoId), failedStorage[videoId] == nil else { return .none }
        return files.holds(videoId) ? .downloaded : .waiting
    }

    /// Why a wanted song couldn't download, nil unless it failed
    public func failure(of videoId: String) -> String? {
        songSlots.observe(videoId)
        return wantedIDs.contains(videoId) ? failedStorage[videoId] : nil
    }

    /// A song an album or playlist holds is removed with it, not on its own.
    public func canRemove(_ videoId: String) -> Bool {
        songSlots.observe(videoId)
        return wantedIDs.contains(videoId) && !collected.contains(videoId)
    }

    /// Not downloaded, on its way or played from the user's file, so failed songs are offered again
    public func offersDownload(_ videoId: String) -> Bool {
        songSlots.observe(videoId)
        // The map first, so a download's steps never redraw the caller
        return progressStorage[videoId] == nil && currentState(of: videoId) == .none && !files.holds(videoId)
    }

    /// Nothing downloaded or on its way, nor a set-aside index's songs, so Remove all can still free them
    public var isEmpty: Bool {
        _ = revision
        return wanted.isEmpty && indexStorage.songs.isEmpty && !(indexRead && !indexWhole)
    }

    /// Songs on the phone, nil until the index is read so an unread one never reads as none
    public var downloadedTracks: [Track]? {
        _ = revision
        guard indexRead else { return nil }
        return listing == nil ? indexStorage.songs.values.map(\.track) : latestDownloads.tracks
    }

    /// A network change or failed song redraws the page without reordering every downloaded song
    var latestDownloads: DownloadListing {
        listing?.includeArrivals(indexStorage.songs, wanted: wanted)
        if let listing { return listing }
        let ordered = DownloadListing(indexStorage.songs, wanted: wanted)
        listing = ordered
        return ordered
    }

    /// Those held as the user's files too, as the page lists them
    public var songCount: Int {
        _ = revision
        return indexStorage.songs.count + (files.files.isEmpty ? 0 : heldAsFiles.count)
    }

    public var bytes: Int64 {
        _ = revision
        return files.files.isEmpty ? downloadedBytes : bytes(with: heldAsFiles)
    }

    /// Wanted, not downloaded, and had as the user's files
    var heldAsFiles: LazyFilterSequence<[Track]> {
        wanted.lazy.filter { self.indexStorage.songs[$0.id] == nil && self.files.holds($0.id) }
    }

    private var downloadedBytes: Int64 {
        listing?.bytes ?? indexStorage.songs.values.reduce(0) { $0 + $1.stream.contentLength }
    }

    func bytes(with held: some Sequence<Track>) -> Int64 {
        downloadedBytes + held.reduce(0) { $0 + (files.files[$1.id]?.bytes ?? 0) }
    }
}
