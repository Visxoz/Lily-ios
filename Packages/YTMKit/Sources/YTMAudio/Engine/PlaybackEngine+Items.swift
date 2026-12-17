import Foundation

extension PlaybackEngine {
    /// Carries on from any warm-up; nil once the failure is reported.
    func open(_ item: AudioItem, at seconds: Double, announcingStart: Bool, upcoming: Bool = false) -> Track? {
        let warmUp = takeWarmed(item)
        guard let loader = warmUp?.loader ?? makeLoader(item) else { return nil }
        loader.setPaced(true)
        loader.setPaused(paused)
        loader.setUpcomingCap(upcoming ? StreamLoader.upcomingLimit : nil)
        loader.setPlaybackByte(0)
        let track = Track(item: item, loader: loader, startAt: seconds, announcesStart: announcingStart)
        track.download = Task { [self] in
            if let warming = warmUp?.task {
                // The file's start is on its way, and the rest follows it.
                await withTaskCancellationHandler { await warming.value } onCancel: { warming.cancel() }
            }
            let failure = await track.loader.run(source: source, onBytes: { data in
                guard !track.isCancelled else { return }
                track.receive(data)
                progressed(track)
            }, onElsewhere: {
                if !track.isCancelled { progressed(track) }
            }, skipPayload: track.skipPayload)
            guard !track.isCancelled else { return }
            if let failure {
                track.fail(failure)
            }
            progressed(track)
        }
        return track
    }

    /// Nil once the failure is reported.
    private func makeLoader(_ item: AudioItem) -> StreamLoader? {
        do {
            return try StreamLoader(item: item, cache: cache, paced: true)
        } catch {
            // A copy that won't open is refused and streamed as one that won't play
            let fromCopy = !item.url.isFileURL && cache.hasComplete(cacheKey: item.cacheKey, contentLength: item.contentLength)
            emit(.failed(id: item.id, message: error.message, fromCopy: fromCopy))
            return nil
        }
    }

    func progressed(_ track: Track) {
        if track === next {
            prepareNext()
        } else if track === producing {
            fill()
        }
        if track === heard {
            describeHeard()
        }
    }

    func describeHeard() {
        clock.describe(duration: heard?.duration, buffered: heard?.bufferedFraction ?? 0)
    }

    /// A next that fails is dropped and reported, and the item heard then simply ends.
    func prepareNext() {
        guard let next else { return }
        if let failure = next.failure {
            emit(Self.event(next, failure))
            dropNext()
            if awaitingNext {
                awaitingNext = false
                finish()
            }
            return
        }
        guard isReady(next) else { return }
        if awaitingNext {
            startAfresh(next)
        } else {
            fill()
        }
    }

    func isReady(_ track: Track) -> Bool {
        guard let rate = track.sampleRate else { return false }
        return !trimsNextLead || track.trimLeadingSilence(limit: Self.trimFrames(rate))
    }

    /// The most silence cut at either edge
    static func trimFrames(_ rate: Double) -> Int64 {
        Int64(AudioPlayer.silenceTrimSeconds * rate)
    }

    /// A blend brings in music rather than silence, and skipping silence trims a gapless next too
    var trimsNextLead: Bool { nextTransition != .gapless || skipSilence }

    /// With skipping silence on, cuts it before the first sound and after the last, false while the start waits on the file
    func trimSilence(_ track: Track) -> Bool {
        guard skipSilence, let rate = track.sampleRate else {
            track.stopAt = nil
            return true
        }
        let limit = Self.trimFrames(rate)
        // Lead before it sounds, so turning this on mid song never cuts inside it, tail after, so nothing ends unheard
        guard track.hasSounded else {
            guard track.trimLeadingSilence(limit: limit) else { return false }
            if track === heard { clock.pin(Double(track.position) / rate, since: nil) }
            return true
        }
        track.stopAt = track.soundEnd(limit: limit)
        return true
    }

    /// Keeps what it downloaded. Reports nothing: the controller asked for it.
    func dropNext(keeping incoming: AudioItem? = nil) {
        if let switched = producing, let heard, switched !== heard {
            keepWarm(switched, keeping: incoming)
            producing = heard
            fade = nil
            heard.resetRate()
            let position = clock.position()
            heard.seek(to: position)
            clock.pin(position, since: nil)
            restartPlayer(dropping: true)
        }
        if let next { keepWarm(next, keeping: incoming) }
        next = nil
        plan = nil
    }

    /// Next keeps its download, often skipped to, and a played out item keeps its tail
    func clear(keeping incoming: AudioItem? = nil) {
        let dropping = heard != nil
        for track in [heard, fade?.from].compactMap(\.self) {
            track.cancel()
        }
        if let producing, producing !== heard { keepWarm(producing, keeping: incoming) }
        if let next { keepWarm(next, keeping: incoming) }
        heard = nil
        producing = nil
        next = nil
        plan = nil
        fade = nil
        awaitingNext = false
        loop = nil
        bufferPool.removeAll()
        resetPlayer(dropping: dropping)
    }
}
