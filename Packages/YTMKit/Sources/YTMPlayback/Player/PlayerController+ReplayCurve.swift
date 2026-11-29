import Foundation
import os
import YTMCore

extension PlayerController {
    static let replayCurveLimit = 32

    /// Called only while the scrubber is on screen, so songs nobody looks at are never asked about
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
            if case .success(let found) = result {
                if replayCurves.count >= Self.replayCurveLimit { replayCurves.removeAll() }
                // `.some`, as assigning nil through the subscript would remove the entry
                replayCurves[id] = .some(found)
            }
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
