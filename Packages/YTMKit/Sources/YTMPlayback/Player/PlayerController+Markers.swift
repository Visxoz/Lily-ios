import Foundation
import os
import YTMCore

extension PlayerController {
    private static let markersLimit = 32

    /// Only while the scrubber or chapters show, so unseen songs are never asked about
    public func loadMarkers() {
        guard let id = current?.id, markersFor != id else { return }
        markersFor = id
        markersError = nil
        markersLoad?.cancel()
        if let cached = markersCache[id] {
            markers = cached
            return
        }
        let music = music
        markersLoad = Task { [weak self] in
            let result = await Result { try await music.markers(videoId: id) }
            guard let self else { return }
            // Kept even if the song changed meanwhile, for when it plays again
            if case .success(let found) = result { markersCache.keep(found, for: id, limit: Self.markersLimit) }
            guard !Task.isCancelled, markersFor == id else { return }
            switch result {
            case .success(let found): markers = found
            case .failure(let error):
                // Asked again when next shown
                markersFor = nil
                let message = sentence(for: error)
                markersError = message
                Logger.playback.debug("could not load the song's markers: \(message, privacy: .public)")
            }
        }
    }
}

extension Dictionary {
    mutating func keep(_ value: Value, for key: Key, limit: Int) {
        if count >= limit, index(forKey: key) == nil { removeAll() }
        // Not the subscript, where a nil value removes the entry
        updateValue(value, forKey: key)
    }
}
