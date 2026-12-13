import Foundation
import YTMCore

/// The caches Settings' Storage lists beside the audio cache, each fetched again when wanted
public enum CacheKind: CaseIterable, Sendable {
    case artwork, lyrics, motion, pages
}

extension PlayerController {
    /// Off the main actor
    public func cacheBytes(_ kind: CacheKind) async -> Int64 {
        switch kind {
        case .artwork: await ImagePipeline.shared.diskCacheBytes()
        case .lyrics: await lyricsDiskCache.bytes()
        case .motion: await MotionArtwork.shared.clipBytes()
        case .pages: await PageStore.shared.bytes()
        }
    }

    public func clearCache(_ kind: CacheKind) async {
        switch kind {
        case .artwork: await ImagePipeline.shared.clearDiskCache()
        case .lyrics:
            // Else songs played lately would still show the cleared lyrics
            lyricsCache.removeAll()
            await lyricsDiskCache.clear()
        case .motion: await MotionArtwork.shared.clearClips()
        case .pages: PageStore.shared.removeAll()
        }
    }
}
