import AVFoundation

/// Skips blend from the sounding item once the new one is ready
extension PlaybackEngine {
    static let skipBlendSeconds = 0.4
    /// Short so a join stays whole, long enough that a lost render cycle barely clicks
    static let joinFadeInSeconds = 0.001
    /// Any longer feels slower than a cut
    private static let skipWait = DispatchTimeInterval.milliseconds(300)

    /// False off 1x, where held sound doubles a join, or while Automix's deck holds frames the decoder has passed
    /// Within jumps in the item heard, keeping the next and announcing nothing
    func blend(into item: AudioItem, from seconds: Double, within: Bool = false) -> Bool {
        guard !paused, graph.speed == 1, playerRunning, skippedFrom == nil, let from = heard, producing === from,
              from.deck == nil, fade == nil, !scheduled.isEmpty else { return false }
        // A planned fade was from the old copy
        if within { plan = nil } else { dropNext(keeping: item) }
        guard let track = open(item, at: seconds, announcingStart: !within) else {
            clear()
            return true
        }
        // The same file, so what this play found of it carries over rather than being analysed again and read differently
        if within { (track.analyses, track.unsaved, track.foundEnd) = (from.analyses, from.unsaved, from.foundEnd) }
        // Stop downloading the outgoing track straight away so it never competes over the wire, its fade renders from disk
        from.download?.cancel()
        from.download = nil
        skippedFrom = from
        hear(track, from: seconds)
        // Offline has no clock, so the caller cuts the wait
        guard !graph.engine.isInManualRenderingMode else { return true }
        let session = session
        queue.asyncAfter(deadline: .now() + Self.skipWait) { [self] in
            assumeIsolated { engine in
                if engine.session == session { engine.cutSkip() }
            }
        }
        return true
    }

    /// Blends to the new place as a skip does when the whole file is on the phone, so nothing downloads twice
    func seek(to seconds: Double, blending: Bool, session: UInt64) {
        guard session == self.session, let item = heard?.item else { return }
        if blending, item.url.isFileURL || cache.completeFile(for: item.cacheKey, length: item.contentLength) != nil,
           blend(into: item, from: max(seconds, 0), within: true) { return }
        seek(to: seconds, session: session)
    }

    func cutSkip() {
        if skippedFrom != nil { restartPlayer(dropping: true) }
    }

    /// False while the item skipped to opens, then blends or cuts
    func settleSkip() -> Bool {
        guard let from = skippedFrom, let track = producing else { return true }
        let supply: PacketDecoder.Supply = track.sampleRate == nil || !trimSilence(track) ? .waiting : track.supply()
        if track.failure == nil, supply == .waiting { return false }
        // Another rate can't share the player
        let resume = !paused && track.sampleRate == from.sampleRate && supply != .ended ? unrendered(from) : nil
        // Within what's decoded, so never waiting on the download
        let frames = resume.map { min(Int64(Self.skipBlendSeconds * $0.rate), from.position - $0.frame) } ?? 0
        if let resume, frames > 0 {
            from.seek(to: Double(resume.frame) / resume.rate)
            fade = Fade(from: from, length: frames, mixer: Automix.Mixer(frames: Int(frames), style: .crossfade, rate: resume.rate))
            // Made before the stop, so the restart is back to back
            if let (buffer, entry) = nextBuffer() {
                // At 1x nothing is held, and the reverb's tail rings on
                resetPlayer(joining: true)
                schedule(buffer, entry)
                return true
            }
        }
        fade = nil
        resetPlayer(dropping: true)
        return true
    }

    /// The frame after the last render, which the device plays regardless
    private func unrendered(_ track: Track) -> (frame: Int64, rate: Double)? {
        guard let rate = track.sampleRate, let (seconds, _, pace) = sounding(track) else { return nil }
        return (Int64(((seconds + graph.renderSeconds * pace) * rate).rounded()), rate)
    }
}
