import Foundation
import os
import YTMCore

extension PlayerController {
    /// Only while the scrubber or chapters show, skipping uploads, local files and Low Data Mode, and deferring
    /// songs until sound starts plus `markersDelay` so rapid skipping fetches nothing
    public func loadMarkers(force: Bool = false) {
        guard let track = current, markersFor != track.id else { return }
        let id = track.id
        let retrying = force || markersError != nil
        markersError = nil
        markersLoad?.cancel()
        markersLoad = nil
        if track.isUpload || files.holds(id) {
            deferredMarkers = nil
            markersFor = id
            markers = .empty
            return
        }
        if let cached = markersCache.value(for: id) {
            deferredMarkers = nil
            markersFor = id
            markers = cached
            return
        }
        guard mayLoadMarkers else {
            deferredMarkers = id
            if markers == nil { markers = .empty }
            return
        }
        if !retrying, !track.isEpisode, markersDelay > .zero, !playback.started {
            deferredMarkers = id
            return
        }
        deferredMarkers = nil
        let delay: Duration = retrying || (track.isEpisode && (isStopped || !isPlaying)) ? .zero : markersDelay
        startMarkersLoad(for: track, delay: delay)
    }

    var mayLoadMarkers: Bool { !downloads.constrained && downloads.online != false }

    /// Runs a markers request deferred before first sound, while offline, or during Low Data Mode once conditions clear
    func runDeferredMarkers() {
        guard let id = deferredMarkers, let track = current, track.id == id else { return }
        guard markersFor != id, mayLoadMarkers else { return }
        if !track.isEpisode, markersDelay > .zero, !playback.started { return }
        deferredMarkers = nil
        let delay: Duration = track.isEpisode && (isStopped || !isPlaying) ? .zero : markersDelay
        startMarkersLoad(for: track, delay: delay)
    }

    private func startMarkersLoad(for track: Track, delay: Duration) {
        let id = track.id
        markersFor = id
        if markers == .empty { markers = nil }
        let includeChapters = track.isEpisode
        let music = music
        markersLoad = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled, markersFor == id else { return }
            guard mayLoadMarkers else {
                markersFor = nil
                markersLoad = nil
                deferredMarkers = id
                if markers == nil { markers = .empty }
                return
            }
            let result = await Result { try await music.markers(videoId: id, includeChapters: includeChapters) }
            guard !Task.isCancelled else { return }
            // Kept even if the song changed meanwhile, for when it plays again
            if case .success(let found) = result { markersCache.set(found, for: id) }
            guard markersFor == id else { return }
            markersLoad = nil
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
