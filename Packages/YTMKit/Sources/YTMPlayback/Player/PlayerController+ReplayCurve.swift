import Foundation
import os
import YTMCore

extension PlayerController {
    private static let replayCurveLimit = 32

    /// Only while the scrubber shows, so unseen songs are never asked about
    public func loadReplayCurve() {
        guard let id = current?.id, replayCurveFor != id else { return }
        replayCurveFor = id
        replayCurveLoad?.cancel()
        if let cached = replayCurves[id] {
            replayCurve = cached
            return
        }
        let music = music
        replayCurveLoad = Task { [weak self] in
            let result = await Result { try await music.replayCurve(videoId: id) }
            guard let self else { return }
            // Kept even if the song changed meanwhile, for when it plays again
            if case .success(let found) = result { replayCurves.keep(found, for: id, limit: Self.replayCurveLimit) }
            guard !Task.isCancelled, replayCurveFor == id else { return }
            switch result {
            case .success(let found): replayCurve = found
            case .failure(let error):
                // Asked again when next shown
                replayCurveFor = nil
                Logger.playback.debug("could not load the song's replays: \(sentence(for: error), privacy: .public)")
            }
        }
    }
}

extension Dictionary {
    mutating func keep<T>(_ value: T?, for key: Key, limit: Int) where Value == T? {
        if count >= limit { removeAll() }
        // `.some`, as nil through the subscript removes the entry
        self[key] = .some(value)
    }
}
