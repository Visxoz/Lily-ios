import AVFoundation

final class Track {
    let item: AudioItem
    let loudnessGain: Float
    /// The normalisation gain its last buffer ended on, so a setting change ramps from there
    var gain: Float?
    let loader: StreamLoader
    /// `play` started it, so its first sound is announced as `started`
    let announcesStart: Bool
    var download: Task<Void, Never>?
    private(set) var isCancelled = false
    private(set) var source: (any PacketSource)?
    private(set) var decoder: PacketDecoder?
    /// Stereo, at its own rate
    private(set) var bufferFormat: AVAudioFormat?
    private(set) var failure: AudioFailure?
    /// Its last frame has been decoded, or it failed
    private(set) var finished = false
    /// A buffer of it is scheduled and, unless paused, the output has started
    var hasSounded = false
    private(set) var leadTrimmed: Bool
    /// Where its trailing silence is cut, nil plays to its last frame
    var stopAt: Int64?
    /// Automix's deck, read in place of the decoder's frames from the blend's start until drained
    private(set) var deck: Stretch.Reader?
    /// Automix's analyses, kept as each decodes seconds of the file
    var analyses: AutomixAnalyses
    /// Those kept for this play alone, so the next tries again
    var unsaved: Set<AutomixAnalyses.Window> = []
    /// The windows the beat model is looking at, and its asks, stopped with the track
    var beatAsks: [AutomixAnalyses.Window: BeatAsk] = [:]
    var beatTasks: [Task<Void, Never>] = []
    /// Crossfade's sound end, found once
    var foundEnd: Int64?
    private var startAt: Double
    /// The file's first bytes, until there are enough to tell its container
    private var head = Data()
    private var parsed: Int64 = 0
    /// Lists packets from a seek point past those listed from the file's start, so a seek ahead plays once its own
    /// bytes arrive rather than every byte before them
    private var seekRun: (source: any PacketSource, start: Int64, parsed: Int64)?
    /// A seek run failed to parse, so later seeks wait for the bytes from the start
    private var runsFail = false
    private static let pullLength = 256 << 10

    /// `modelling` with a beat model, so analyses kept from before it are made afresh
    init(item: AudioItem, loader: StreamLoader, startAt: Double, announcesStart: Bool, modelling: Bool) {
        self.item = item
        loudnessGain = item.loudnessGain
        self.loader = loader
        self.startAt = startAt
        self.announcesStart = announcesStart
        analyses = item.analyses?.fresh(modelling: modelling) ?? AutomixAnalyses()
        // Opened past its start, so it has no lead to trim
        leadTrimmed = startAt != 0
        // A warmed or kept loader may have followed another track's seek
        loader.readPosition = 0
    }

    var sampleRate: Double? { decoder?.sampleRate }
    /// In song frames, through any deck
    var position: Int64 { deck?.position ?? decoder?.position ?? 0 }

    /// The item's length in frames, once its file is complete
    var length: Int64? { decoder?.length(of: state) }

    /// Its length in seconds, exact once its file is complete, else as its container states
    var duration: Double? {
        guard let rate = sampleRate, let length else { return source?.format?.duration }
        return Double(length) / rate
    }

    /// Where the bytes held from the read position run to, as a fraction of the file
    var bufferedFraction: Double {
        loader.isComplete ? 1 : loader.total > 0 ? Double(loader.runEnd(from: loader.readPosition)) / Double(loader.total) : 0
    }

    func cancel() {
        isCancelled = true
        download?.cancel()
        download = nil
        for task in beatTasks { task.cancel() }
    }

    /// With no decoder yet nothing more can play, with one it plays what it has and ends
    func fail(_ failure: AudioFailure) {
        if self.failure == nil {
            self.failure = failure
        }
        if decoder == nil {
            finished = true
        }
    }

    func receive(_ data: Data) {
        guard failure == nil else { return }
        do {
            var bytes = data
            if source == nil {
                head.append(data)
                guard head.count >= PacketSources.sniffLength else { return }
                source = try head.withUnsafeBytes(PacketSources.make)
                bytes = head
                head = Data()
            }
            try bytes.withUnsafeBytes { try source?.parse($0) }
            parsed += Int64(bytes.count)
            // Left here rather than at the next supply, so a fade planned before it sees one timeline
            if let run = seekRun, parsed >= run.parsed {
                leaveRun()
            }
            if decoder == nil, let format = source?.format {
                let decoder = try PacketDecoder(source: format, file: loader.reader)
                decoder.seek(to: Int64((startAt * format.sampleRate).rounded()))
                bufferFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2)
                self.decoder = decoder
            }
        } catch {
            fail(error as? AudioFailure ?? .damaged)
        }
    }

    /// Starts again at `seconds`, or there once the decoder opens
    func seek(to seconds: Double) {
        finished = false
        deck = nil
        if seconds != 0 { leadTrimmed = true }
        guard let decoder else {
            startAt = seconds
            return
        }
        decoder.seek(to: Int64((seconds * decoder.sampleRate).rounded()))
    }

    /// Through any deck, fed until it has its look-ahead, then dropped once drained or played out
    func supply() -> PacketDecoder.Supply {
        guard let deck, let decoder else { return decoded() }
        // Handed back, it renders 0 only once drained, so nothing is appended after
        while deck.render() == 0 {
            if deck.drained || deck.inputEnded {
                assert(!deck.drained || decoder.position == deck.position, "handed back off the decoder's next frame")
                self.deck = nil
                return decoded()
            }
            switch decoded() {
            case .frames(let count):
                deck.append(decoder.stereo, count: count)
                decoder.consume(count)
            case .waiting:
                return .waiting
            case .ended:
                deck.endInput()
            }
        }
        return .frames(deck.available)
    }

    func consume(_ count: Int) {
        if let deck { deck.consume(count) } else { decoder?.consume(count) }
    }

    /// Plays on from here through `deck`
    func startDeck(_ deck: Stretch.Reader) {
        self.deck = deck
    }

    /// Carries on as it is from the deck's held frames, then the decoder, never seeking it, at speed 1 as a deck
    /// played out short of the blend's end is already gone
    func leaveDeck() {
        deck?.handBack()
    }

    /// A failed download ends the item where its bytes ran out
    private func decoded() -> PacketDecoder.Supply {
        guard let decoder, !finished else { return .ended }
        aim()
        do {
            var supply = try decoder.supply(decodingState)
            if let stopAt, case .frames(let count) = supply {
                supply = decoder.position < stopAt ? .frames(min(count, Int(stopAt - decoder.position))) : .ended
            }
            if supply == .ended || (supply == .waiting && failure != nil) {
                finished = true
                return .ended
            }
            return supply
        } catch {
            fail(error as? AudioFailure ?? .damaged)
            finished = true
            return .ended
        }
    }

    var channels: Crossfade.Channels? {
        deck?.channels ?? decoder?.stereo
    }

    /// Cut so a blend brings in music rather than silence, false while waiting on the file
    func trimLeadingSilence(limit: Int64) -> Bool {
        guard !leadTrimmed else { return true }
        guard let decoder else { return false }
        scan: while decoder.position < limit {
            switch decoded() {
            case .waiting:
                return false
            case .ended:
                // All silence, so it plays whole rather than not at all, a failure ends at once
                if failure == nil { seek(to: 0) }
                break scan
            case .frames(let count):
                let window = min(count, Int(limit - decoder.position))
                let silent = Crossfade.leadingSilence(decoder.stereo, count: window)
                decoder.consume(silent)
                if silent < window {
                    break scan
                }
            }
        }
        leadTrimmed = true
        return true
    }

    /// Decodes from `frame` on a decoder of its own, so playback's stays put, handing `body` each run of frames and
    /// the frame it starts on until it returns false, false if that decoder can't open or waits on bytes
    func scan(from frame: Int64, _ body: (Crossfade.Channels, Int, Int64) -> Bool) -> Bool {
        guard let format = source?.format, let scanner = try? PacketDecoder(source: format, file: loader.reader) else { return false }
        scanner.seek(to: frame)
        while true {
            switch (try? scanner.supply(state)) ?? .ended {
            case .frames(let count):
                guard body(scanner.stereo, count, scanner.position) else { return true }
                scanner.consume(count)
            case .waiting:
                return false
            case .ended:
                return true
            }
        }
    }

    /// Starts a seek run when the decoder seeks past the packets listed from the start and the file's index has a point before it
    /// and reads what has arrived of the run, `receive` ends it once the bytes from the start catch up, so length, padding and sound end still wait for every byte
    private func aim() {
        guard let source, let decoder else { return }
        if let from = decoder.seekingFrom {
            // The first point is the first packet's, which the bytes from the start reach first anyway
            if from >= source.packets.frames, !runsFail, !loader.isComplete,
               let point = source.seekPoints.dropFirst().last(where: { $0.frame <= from }), point.offset > parsed,
               point.offset < loader.total {
                if seekRun?.start != point.offset {
                    seekRun = (source.resumed(at: point), point.offset, point.offset)
                    loader.readPosition = point.offset
                }
            } else {
                leaveRun()
            }
        }
        guard let run = seekRun else { return }
        let end = loader.runEnd(from: run.parsed)
        var at = run.parsed
        do {
            while at < end {
                guard let bytes = loader.bytes(at: at, count: Int(min(end - at, Int64(Self.pullLength)))) else {
                    throw AudioFailure.damaged
                }
                try bytes.withUnsafeBytes { try run.source.parse($0) }
                at += Int64(bytes.count)
            }
            seekRun?.parsed = at
        } catch {
            runsFail = true
            leaveRun()
        }
    }

    /// Hands the decoder back to the packets listed from the start
    private func leaveRun() {
        guard let run = seekRun else { return }
        seekRun = nil
        loader.readPosition = 0
        if let source {
            decoder?.follow(source.packets, from: run.source.packets)
        }
    }

    /// A seek run's packets lie in the bytes held from its start, and its padding is never known
    private var decodingState: PacketDecoder.SourceState {
        guard let run = seekRun else { return state }
        return PacketDecoder.SourceState(
            packets: run.source.packets, available: loader.runEnd(from: run.start), complete: false, trailingFrames: 0
        )
    }

    /// Complete once every byte has been both downloaded and read by the container
    var state: PacketDecoder.SourceState {
        PacketDecoder.SourceState(
            packets: source?.packets ?? PacketIndex(),
            available: loader.available,
            complete: loader.isComplete && parsed >= loader.total,
            trailingFrames: source?.trailingFrames ?? 0
        )
    }
}

private extension PacketDecoder {
    var stereo: Crossfade.Channels { (samples(0), samples(1)) }
}
