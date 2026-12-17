import Foundation
import os
import YTMAudio
import YTMCore

extension PlayerController {
    func handle(_ event: AudioEvent) {
        switch event {
        case .started(let id):
            if id == playback.itemID { soundStarted() }
        case .advanced(let id):
            if let queued = gapless.queued, queued.itemID == id {
                gapless.forget()
                countSleepSong()
                advanceGapless(to: queued)
            } else {
                // A song the player no longer had queued crossed over, as the queue changed or a sleep timer was set
                // at that very moment; play what it says now.
                gapless.forget()
                songEnded()
            }
        case .finished:
            songEnded()
        case .failed(let id, let message, let fromCopy):
            // The queued song failed to open: the current one ends with `finished`, and the next then loads afresh.
            if let queued = gapless.queued, id == queued.itemID {
                gapless.queuedFailed = true
                // Its stream may be kept too; the song then resolves afresh.
                prefetcher.remove(queued.trackID)
                dropCopy(of: queued.prefetched.stream, queued.trackID)
            } else if id == playback.itemID, !fileStepsAside() {
                playbackFailed(current?.title ?? "", message, fromCopy: fromCopy)
            }
        case .dropped(let id):
            // The queued song's stream is kept, unlike for `failed`, so it rides out the drop as it plays rather than
            // failing to resolve offline.
            if id == playback.itemID { connectionLost() }
        case .outputFailed(let id):
            if id == playback.itemID { outputFailed() }
        case .buffering(let stalled):
            guard playback.stalled != stalled else { return }
            // Catch changes made while paused before the last buffer starts moving again.
            if !stalled { queueWhileStalled() }
            playback.stalled = stalled
            updateBuffering()
            if !segments.isEmpty { armSegmentSkip(at: currentTime) }
            publishPlayback()
        case .nextDropped:
            gapless.unqueue(into: &prefetcher)
            queueWhileStalled()
        case .loopDropped(let span):
            // Not one set since it went
            guard span == loop else { return }
            clearLoopState()
            armSegmentSkip(at: currentTime)
        }
    }

    /// Counts as a play, unless it carries on one already recorded, as a Premium song retried on the free stream.
    private func soundStarted() {
        playback.started = true
        playback.loading = false
        // `failures` stays: once googlevideo cuts every client off, each song sounds and then fails, and those count.
        playback.resume = nil
        playback.reopen = nil
        let recorded = playback.playRecorded == playback.generation
        playback.playRecorded = nil
        if !recorded {
            recordPlay()
        } else if isPlaying {
            recorder.resumeNowPlaying()
        }
        if let requested = playback.requestedAt {
            let waited = Int(((ContinuousClock.now - requested).seconds * 1000).rounded())
            let path = playback.currentPremium ? "Premium" : "free"
            Logger.playback.info("first sound after \(waited, privacy: .public) ms (\(path, privacy: .public), \(self.stream?.badge ?? "", privacy: .public))")
            playback.requestedAt = nil
        }
        updateBuffering()
        publishPlayback()
        syncPremiumStatus()
        runAfterStart()
        runDeferredMarkers()
        prefetchNext()
        // Only for a video never warmed, and once it sounds, so the start never waits on it
        if let current { fetchSegments(for: current) }
        armSegmentSkip(at: currentTime)
    }

    /// The one place a play is recorded.
    func recordPlay() {
        guard !isPlayingStorySoundtrack, let track = queue.current else { return }
        heard.insert(track.id)
        recorder.record(track, reportToYouTube: reportsToYouTube, paused: !isPlaying, onScreen: downloads.lyrics.onScreen)
        persistSoon()
    }
}
