import AVFoundation

extension PlaybackEngine {
    func readyForAutomix(_ track: Track) -> Bool {
        guard let next, track.analyses.tail != nil, next.analyses.intro != nil else { return false }
        if modelBudget(track) == .none { return true }
        let detail = musicDetail
        return track.models(for: .tail, tracker: beatTracker != nil, reader: detail) == (false, false)
            && next.models(for: .intro, tracker: beatTracker != nil, reader: detail) == (false, false)
    }

    func decodedBuffer(_ track: Track, frames limit: Int) -> (AVAudioPCMBuffer, Scheduled)? {
        guard case .frames = track.supply(), let (buffer, out) = acquireBuffer(track, frames: limit) else { return nil }
        let first = track.position
        let filled = decode(track, into: out, from: 0, to: limit)
        guard filled > 0 else {
            recycleBuffer(buffer)
            return nil
        }
        if let tail = loopTail, tail.jumped, let held = tail.buffer.floatChannelData {
            let length = frames(Self.fadeInSeconds)
            let count = min(filled, length - tail.faded)
            Crossfade.fadeUnder(
                (UnsafePointer(held[0]), UnsafePointer(held[1])), frames: Int(tail.buffer.frameLength), into: out, count: count, over: length, at: tail.faded
            )
            loopTail?.faded += count
            if tail.faded + count >= length { loopTail = nil }
        }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, buffer: buffer, first: first, frames: filled, song: track.position - first))
    }

    /// Copies frames at the track's gain into `out` from frame `start` until `limit` or a pause in its supply,
    /// returning where it got to
    private func decode(_ track: Track, into out: UnsafePointer<UnsafeMutablePointer<Float>>, from start: Int, to limit: Int) -> Int {
        let gain = gainRamp(track, frames: limit)
        var filled = start
        while filled < limit, case .frames(let count) = track.supply(), let channels = track.channels {
            let taken = min(count, limit - filled)
            Crossfade.copy(channels, gain: gain, count: taken, into: out, at: filled)
            track.consume(taken)
            filled += taken
        }
        track.gain = gain.at(filled)
        return filled
    }

    /// The fade's length of what follows the loop's end, so the jump back fades it out rather than clicking, false
    /// while it waits on the file, silence once the item's ended
    func decodeTail(_ track: Track) -> Bool {
        let length = frames(Self.fadeInSeconds)
        if loopTail == nil {
            // Without room for one, it jumps unfaded
            guard let (buffer, _) = Self.makeBuffer(track, frames: length) else { return true }
            loopTail = LoopTail(buffer: buffer)
        }
        guard let tail = loopTail?.buffer, let out = tail.floatChannelData else { return true }
        let filled = decode(track, into: UnsafePointer(out), from: Int(tail.frameLength), to: length)
        tail.frameLength = AVAudioFrameCount(filled)
        return filled == length || track.finished
    }

    /// Counts as the incoming item's buffer: the switch is heard as the fade starts.
    func mixedBuffer(_ track: Track, under fade: Fade) -> (AVAudioPCMBuffer, Scheduled)? {
        // A skip joins on its first buffer, so an echo's is no longer than a crossfade's and joins as soon
        let count = min(frames(skippedFrom == nil ? Self.bufferSeconds : Self.skipBlendSeconds), Int(fade.remaining))
        guard track.supply() != .waiting, let (buffer, out) = acquireBuffer(track, frames: count) else { return nil }
        let first = track.position
        let gains = (incoming: gainRamp(track, frames: count), outgoing: gainRamp(fade.from, frames: count))
        var filled = 0
        while filled < count {
            let incoming = track.supply()
            if incoming == .waiting {
                break
            }
            let outgoing = fade.from.supply()
            // The outgoing item has fallen behind its download, so the fade waits for it too.
            if outgoing == .waiting {
                break
            }
            // Either side may have ended, and is silence from there.
            let taken = min(Self.frames(in: incoming), Self.frames(in: outgoing), count - filled)
            fade.mixer.mix(
                incoming: incoming == .ended ? nil : track.channels,
                outgoing: outgoing == .ended ? nil : fade.from.channels,
                gains: gains,
                count: taken,
                at: Int(fade.mixed) + filled,
                into: out,
                offset: filled
            )
            if incoming != .ended {
                track.consume(taken)
            }
            if outgoing != .ended {
                fade.from.consume(taken)
            }
            filled += taken
        }
        track.gain = gains.incoming.at(filled)
        fade.from.gain = gains.outgoing.at(filled)
        self.fade?.mixed += Int64(filled)
        if let fade = self.fade, fade.remaining <= 0 {
            self.fade = nil
            track.leaveDeck()
        }
        guard filled > 0 else {
            recycleBuffer(buffer)
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, buffer: buffer, first: first, frames: filled, song: track.position - first))
    }

    /// The most a quiet track is turned up, +6 dB, as its peaks are unknown and quiet tracks are often the
    /// dynamic ones, the sound unit's lookahead limiter catches the rest
    static let maxBoost: Float = 1.995_262_3

    /// The gain played for a track whose loudness correction is `gain`. The cap comes after the level, so Quiet
    /// turns up as far as Normal does.
    static func normalised(_ gain: Float, by level: Float?) -> Float {
        level.map { min(gain * $0, maxBoost) } ?? 1
    }

    /// Ramps from where the last buffer ended, so a change of normalisation reaches the item playing without a click.
    private func gainRamp(_ track: Track, frames: Int) -> Crossfade.Ramp {
        let gain = Self.normalised(track.loudnessGain, by: normalise)
        return Crossfade.Ramp(from: track.gain ?? gain, to: gain, length: frames)
    }

    private static func frames(in supply: PacketDecoder.Supply) -> Int {
        if case .frames(let count) = supply { count } else { .max }
    }

    private func acquireBuffer(_ track: Track, frames: Int) -> (AVAudioPCMBuffer, UnsafePointer<UnsafeMutablePointer<Float>>)? {
        guard let format = track.bufferFormat else { return nil }
        if let last = bufferPool.last, last.format != format {
            bufferPool.removeAll()
        }
        if let index = bufferPool.indices.reversed().first(where: { Int(bufferPool[$0].frameCapacity) >= frames }) {
            let reused = bufferPool.remove(at: index)
            if let out = reused.floatChannelData {
                return (reused, UnsafePointer(out))
            }
        }
        return Self.makeBuffer(track, frames: frames)
    }

    func recycleBuffer(_ buffer: AVAudioPCMBuffer) {
        guard bufferPool.count < Self.maxPooledBuffers,
              let format = graph.playerFormat, buffer.format == format,
              Int(buffer.frameCapacity) >= Int(Self.bufferSeconds * format.sampleRate) else { return }
        bufferPool.append(buffer)
    }

    private static func makeBuffer(_ track: Track, frames: Int) -> (AVAudioPCMBuffer, UnsafePointer<UnsafeMutablePointer<Float>>)? {
        guard frames > 0, let format = track.bufferFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData else { return nil }
        return (buffer, UnsafePointer(out))
    }
}
