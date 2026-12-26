import Foundation
import os
import YTMAudio
import YTMCore

extension PlayerController {
    /// A lossless copy that failed is noted, so the song isn't asked for again while that lasts, and carries on from
    /// YouTube's stream where it got to, without a word; false when the song isn't playing one
    @discardableResult
    func losslessFailed(_ outcome: Monochrome.Outcome, fromCopy: Bool? = nil, counts: Bool = true) -> Bool {
        guard let id = queue.current?.id, let stream, stream.isLossless else { return false }
        Logger.playback.warning("\(id, privacy: .private): its lossless copy failed, playing YouTube's")
        Monochrome.note(outcome, for: id, counts: counts)
        prefetcher.remove(id)
        // The same song queued next, as on repeat one, mustn't hand the copy back as the restart unqueues it
        if let queued = gapless.queued, queued.trackID == id, queued.prefetched.stream.isLossless { gapless.queuedFailed = true }
        if fromCopy != nil { dropCopy(of: stream, id) }
        // Most likely the phone's own connection, so YouTube's stream failing to resolve too waits for it rather than skipping
        if jamGuest == nil, outcome == .cutOff || outcome == .stalled { playback.reopen = (id, 0) }
        restartCurrent()
        return true
    }

    /// The miss an engine failure of a lossless copy leaves: a link refused as it ran out, at `expiry`, a broken-off
    /// download that may go next time, a refusal before then among them as the host's own doing, anything else the file
    nonisolated static func losslessOutcome(of failure: AudioFailure?, expiry: Date?) -> Monochrome.Outcome {
        switch failure {
        case .refused: expiry.map { $0.timeIntervalSinceNow < 2 * 60 } == true ? .expired : .cutOff
        case .download, .storage: .cutOff
        case .notPublic: .notPublic
        default: .failedToPlay
        }
    }

    /// A lossless copy kept loading or stalled this long in all while wanted gives way to YouTube's stream, so a host
    /// that trickles bytes, stall after stall, can't hold it for ever
    static let losslessPatience = Duration.seconds(10)

    struct LosslessWatch {
        /// The play it was shown for, so a resolve or another song never counts against it
        let generation: UInt64
        var waited = Duration.zero
        var since: ContinuousClock.Instant?
        /// The wait began just after the listener's seek into what isn't downloaded yet, so has an allowance of its
        /// own, kept out of `waited`, and giving up on it rests nothing
        var afterSeek = false
        var seekedAt: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
    }

    /// Never paused or offline, where any stream would wait as well
    func watchLossless(seeked: Bool = false) {
        followLosslessHealth()
        guard var watch = losslessWatch else { return }
        guard watch.generation == playback.generation, stream?.isLossless == true else {
            watch.timer?.cancel()
            losslessWatch = nil
            return
        }
        let now = ContinuousClock.now
        if seeked {
            if let since = watch.since, !watch.afterSeek { watch.waited += now - since }
            watch.since = nil
            watch.timer?.cancel()
            watch.timer = nil
            watch.afterSeek = false
            watch.seekedAt = now
        }
        let waiting = isBuffering && isPlaying && downloads.online != false
        guard waiting != (watch.since != nil) else {
            losslessWatch = watch
            return
        }
        if let since = watch.since {
            if !watch.afterSeek { watch.waited += now - since }
            watch.afterSeek = false
            watch.since = nil
            watch.timer?.cancel()
            watch.timer = nil
        } else {
            watch.since = now
            // Only a wait the seek itself began, not a stall long after
            watch.afterSeek = watch.seekedAt.map { now - $0 <= .seconds(2) } ?? false
            watch.seekedAt = nil
            let (generation, afterSeek) = (watch.generation, watch.afterSeek)
            watch.timer = Task { [weak self, left = afterSeek ? Self.losslessPatience : Self.losslessPatience - watch.waited] in
                try? await Task.sleep(for: left)
                guard let self, !Task.isCancelled, losslessWatch?.generation == generation, playback.generation == generation else { return }
                guard isBuffering, isPlaying, downloads.online != false else {
                    // Offline as it fired, so the wait starts again once back
                    losslessWatch?.since = nil
                    losslessWatch?.timer = nil
                    return watchLossless()
                }
                losslessWatch = nil
                losslessFailed(afterSeek ? .cutOff : .stalled, counts: !afterSeek)
            }
        }
        losslessWatch = watch
    }

    /// One timer for 30 s of unbroken playback, which any pause or stall cancels and the next start arms afresh
    private func followLosslessHealth() {
        guard stream?.isLossless == true, isAdvancing else {
            losslessHealthy?.cancel()
            losslessHealthy = nil
            return
        }
        guard losslessHealthy == nil else { return }
        losslessHealthy = Task { [weak self, generation = playback.generation] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, playback.generation == generation, isAdvancing else { return }
            Monochrome.playedThrough()
        }
    }
}
