import AVFoundation

/// Skips blend from the sounding item once the new one is ready
extension PlaybackEngine {
    static let skipBlendSeconds = 0.4
    /// Beats a skip's echo out lasts, the first the outgoing's own, as the most Automix echoes a hard ending over
    static let skipEchoBeats = 4
    /// Short so a join stays whole, long enough that a lost render cycle barely clicks
    static let joinFadeInSeconds = 0.001
    /// Any longer feels slower than a cut
    private static let skipWait = DispatchTimeInterval.milliseconds(300)

    /// False off 1x, where held sound doubles a join, or while Automix's deck holds frames the decoder has passed
    /// Within jumps in the item heard, keeping the next and announcing nothing, `echoing` rings the outgoing out as an echo
    func blend(into item: AudioItem, from seconds: Double, within: Bool = false, echoing: Bool = false) -> Bool {
        guard !paused, graph.speed == 1, playerRunning, skippedFrom == nil, let from = heard, producing === from,
              from.deck == nil, fade?.from.finished != false, !scheduled.isEmpty else { return false }
        // An echo still ringing on after its item isn't worth a cut
        fade = nil
        // A planned fade was from the old copy
        if within { plan = nil } else { dropNext(keeping: item) }
        guard let track = open(item, at: seconds, announcingStart: !within) else {
            clear()
            failOpen()
            return true
        }
        // Stop downloading and scanning the outgoing track first so partial model results carry over on seeks.
        from.download?.cancel()
        from.download = nil
        from.resetBeats()
        // The same file, so what this play found of it carries over rather than being analysed again and read differently
        if within { (track.analyses, track.foundEnd) = (from.analyses, from.foundEnd) }
        skippedFrom = from
        skipEchoes = echoing
        skipToken &+= 1
        let token = skipToken
        hear(track, from: seconds)
        // Offline has no clock, so the caller cuts the wait
        guard !graph.engine.isInManualRenderingMode else { return true }
        let session = session
        queue.asyncAfter(deadline: .now() + Self.skipWait) { [weak self] in
            self?.assumeIsolated { engine in
                if engine.session == session, engine.skipToken == token { engine.cutSkip() }
            }
        }
        return true
    }

    /// Blends to the new place as a skip does when the whole file is on the phone, so nothing downloads twice
    func seek(to seconds: Double, blending: Bool, session: UInt64) {
        guard session == self.session, let item = heard?.item else { return }
        if blending, item.url.isFileURL || cache.hasComplete(cacheKey: item.cacheKey, contentLength: item.contentLength),
           blend(into: item, from: max(seconds, 0), within: true) { return }
        seek(to: seconds, session: session)
    }

    func cutSkip() {
        guard skippedFrom != nil else { return }
        if paused {
            resetPlayer(dropping: true)
        } else {
            restartPlayer(dropping: true)
        }
    }

    /// False while the item skipped to opens, then blends or cuts
    func settleSkip() -> Bool {
        guard let from = skippedFrom, let track = producing else { return true }
        let supply: PacketDecoder.Supply = track.sampleRate == nil || !trimSilence(track) ? .waiting : track.supply()
        if track.failure == nil, supply == .waiting { return false }
        // Another rate can't share the player
        let resume = !paused && track.sampleRate == from.sampleRate && supply != .ended ? unrendered(from) : nil
        // Within what's decoded, so never waiting on the download
        let decoded = resume.map { from.position - $0.frame } ?? 0
        if let resume, decoded > 0 {
            from.seek(to: Double(resume.frame) / resume.rate)
            var (frames, style) = (min(Int64(Self.skipBlendSeconds * resume.rate), decoded), Automix.Style.crossfade)
            if skipEchoes {
                let beat = Self.echoBeat(of: from, rate: resume.rate)
                // The echo takes a beat and its seam into the first repeat, then rings on with the outgoing ended
                let sent = Int64(beat + Int(Automix.edgeSeconds * resume.rate))
                // No longer than the incoming lasts, and nothing heard for less, as skipping on and on would echo every song passed
                let ring = min(Double(Self.skipEchoBeats * beat), (track.duration ?? .infinity) * resume.rate - Double(track.position))
                if sent <= decoded, Double(sent) < ring, Double(resume.frame) - from.startAt * resume.rate >= ring {
                    from.stopAt = resume.frame + sent
                    (frames, style) = (Int64(ring), .skip(beat: beat))
                }
            }
            fade = Fade(from: from, length: frames, mixer: Automix.Mixer(frames: Int(frames), style: style, rate: resume.rate))
            if joinPlayer() { return true }
        }
        fade = nil
        resetPlayer(dropping: true)
        return true
    }

    /// A skip's echo beat in output frames, the item's own from what Automix read of it, an octave either way so it
    /// lies near half a second, else that
    private static func echoBeat(of track: Track, rate: Double) -> Int {
        let half = 0.5 * rate
        guard let native = track.nativeRate, let period = (track.analyses.tail?.analysis.beats ?? track.analyses.intro?.beats)?.period,
              Automix.sanePeriod(rate: native).contains(period) else { return Int(half) }
        return Int(Automix.fold(period * rate / native, to: half).rounded())
    }

    /// The frame after the last render, which the device plays regardless
    func unrendered(_ track: Track) -> (frame: Int64, rate: Double)? {
        guard let rate = track.sampleRate, let (seconds, _, pace) = sounding(track) else { return nil }
        return (Int64(((seconds + graph.renderSeconds * pace) * rate).rounded()), rate)
    }
}
