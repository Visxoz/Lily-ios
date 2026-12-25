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
    /// Stereo, at the playback rate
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
    /// Resamples decoded frames when sharing a player of another rate
    private var resampler: StereoResampler?
    /// A rate `matchRate` failed to open a converter for, so planning stops retrying it
    private var failedRate: Double?
    /// Automix's analyses, kept as each decodes seconds of the file
    var analyses: AutomixAnalyses
    /// The windows the beat model is looking at, and its asks, stopped with the track
    var beatAsks: [AutomixAnalyses.Window: BeatAsk] = [:]
    var beatTasks: [Task<Void, Never>] = []
    var musicTask: Task<Void, Never>?
    var scanned: Set<AutomixAnalyses.Window> = []
    var attemptedMusic: [AutomixAnalyses.Window: MusicCues.Detail] = [:]
    var deferredMusic: AutomixAnalyses.Window?
    /// Crossfade's sound end, found once
    var foundEnd: Int64?
    private(set) var startAt: Double
    /// The file's first bytes, until there are enough to tell its container
    private var head = Data()
    private var parsed: Int64 = 0
    /// Lists packets from a seek point past those listed from the file's start, reusing its scratch buffer across pulls
    private final class SeekRun {
        let source: any PacketSource
        let start: Int64
        var parsed: Int64
        private var scratch = UnsafeMutableRawBufferPointer(start: nil, count: 0)

        init(source: any PacketSource, start: Int64) {
            self.source = source
            self.start = start
            parsed = start
        }

        deinit {
            scratch.deallocate()
        }

        func buffer(capacity: Int) -> UnsafeMutableRawBufferPointer {
            if scratch.count < capacity {
                scratch.deallocate()
                scratch = .allocate(byteCount: capacity, alignment: 16)
            }
            return scratch
        }
    }

    private var seekRun: SeekRun?
    /// A seek run failed to parse, so later seeks wait for the bytes from the start
    private var runsFail = false
    /// Cached packet cursor so playback byte lookups stay O(1) while playing forward
    private var byteCursor: (firstFrame: Int64, index: Int, startFrame: Int64) = (0, 0, 0)
    /// Last playback byte reported to the loader, avoiding redundant lock wakes on the same packet
    private var lastPlaybackByte: Int64?
    private static let pullLength = 256 << 10

    init(item: AudioItem, loader: StreamLoader, startAt: Double, announcesStart: Bool) {
        self.item = item
        loudnessGain = item.loudnessGain
        self.loader = loader
        self.startAt = startAt
        self.announcesStart = announcesStart
        analyses = item.analyses?.compatible ?? AutomixAnalyses()
        // Opened past its start, so it has no lead to trim
        leadTrimmed = startAt != 0
        // A warmed or kept loader may have followed another track's seek
        loader.readPosition = 0
    }

    /// The file's own sample rate, unaffected by any rate-matching resampler
    var nativeRate: Double? { decoder?.sampleRate }
    var sampleRate: Double? { resampler?.target ?? decoder?.sampleRate }
    /// In output frames, through any deck or resampler
    var position: Int64 { deck?.position ?? resampler?.position ?? decoder?.position ?? 0 }

    /// The item's length in native frames, once its file is complete
    var nativeLength: Int64? { decoder?.length(of: state) }

    /// The item's length in output frames, once its file is complete
    var length: Int64? { nativeLength.map(outputFrames) }

    func outputFrames(_ native: Int64) -> Int64 {
        resampler.map { Self.scaledFrames(native, ratio: $0.target / $0.source) } ?? native
    }

    func nativeFrames(_ output: Int64) -> Int64 {
        resampler.map { Self.scaledFrames(output, ratio: $0.source / $0.target) } ?? output
    }

    /// Scales a frame count safely so corrupt persisted bounds can never trap Int64 conversion
    private static func scaledFrames(_ frames: Int64, ratio: Double) -> Int64 {
        let scaled = (Double(frames) * ratio).rounded()
        guard scaled.isFinite else { return frames }
        if scaled >= Double(Int64.max) { return .max }
        if scaled <= Double(Int64.min) { return .min }
        return Int64(scaled)
    }

    /// Rejects destructive downsampling or >2x upsampling so an odd-rate clip never degrades or bloats the queue
    func canMatchRate(_ target: Double) -> Bool {
        if sampleRate == target { return true }
        guard resampler == nil, deck == nil, failedRate != target, let native = nativeRate, target > 0, target.isFinite else {
            return false
        }
        if native >= 44_100, target < 44_100 { return false }
        if target > native * 2 { return false }
        return true
    }

    /// Resamples decoded frames to `target` so the track can share a player of that rate
    func matchRate(_ target: Double) -> Bool {
        if sampleRate == target { return true }
        guard canMatchRate(target), let decoder,
              let format = AVAudioFormat(standardFormatWithSampleRate: target, channels: 2),
              let made = StereoResampler(
                  from: decoder.sampleRate, to: target,
                  origin: Self.scaledFrames(decoder.position, ratio: target / decoder.sampleRate)
              )
        else {
            failedRate = target
            return false
        }
        resampler = made
        bufferFormat = format
        return true
    }

    /// Drops any resampler so playback returns to the file's own rate after a seek or restart
    func resetRate() {
        guard resampler != nil, let decoder else { return }
        resampler = nil
        bufferFormat = AVAudioFormat(standardFormatWithSampleRate: decoder.sampleRate, channels: 2)
    }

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
        resetBeats()
    }

    /// Lifts the upcoming download cap once the track takes the floor so playback never stalls on it
    func promoteFromUpcoming(paused: Bool) {
        // The intro may still be waiting its turn behind a slow tail scan. Let go of that audio now.
        if beatAsks[.intro]?.samples != nil {
            beatAsks[.intro]?.samples = nil
            heardMusic(.intro, reading: nil)
        }
        loader.setUpcomingCap(nil)
        loader.setPaused(paused)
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
                if !head.isEmpty || data.count < PacketSources.sniffLength {
                    head.append(data)
                    guard head.count >= PacketSources.sniffLength else { return }
                    bytes = head
                    head = Data()
                }
                let made = try bytes.withUnsafeBytes(PacketSources.make)
                // A pinned file was checked as FLAC, so it opens as nothing else, a cached copy included
                if item.pinned != nil, !(made is FLACDemuxer) { throw AudioFailure.unsupported }
                source = made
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
            // Containers with moov at the end or large tags need bytes past the default cushion before decoding starts
            if decoder == nil, !loader.isComplete {
                loader.demand(upTo: parsed + 1)
            }
        } catch {
            fail(error as? AudioFailure ?? .damaged)
        }
    }

    /// Only the loader of a complete local file can pass over bytes
    func skipPayload(upTo limit: Int64) -> Int64 {
        guard loader.isComplete, failure == nil, let source else { return 0 }
        let skipped = source.skipPayload(upTo: limit)
        parsed += skipped
        return skipped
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
        let target = Int64((seconds * decoder.sampleRate).rounded())
        decoder.seek(to: target)
        resampler?.reset(origin: outputFrames(target))
        guard !loader.isComplete else { return }
        let codecFrame = target + (source?.format?.leadingFrames ?? 0)
        // Bytes can arrive between renders. Index just enough of the run to pace this seek straight away.
        if let run = seekRun, codecFrame >= run.source.packets.firstFrame + run.source.packets.frames,
           loader.runEnd(from: run.parsed) > run.parsed {
            aim(through: codecFrame)
        }
        let offset = seekRun.flatMap { byteOffset(for: codecFrame, in: $0.source.packets) }
            ?? source.flatMap { byteOffset(for: codecFrame, in: $0.packets) }
            ?? 0
        lastPlaybackByte = offset
        loader.setPlaybackByte(offset)
    }

    /// Through any deck, fed until it has its look-ahead, then dropped once drained or played out
    func supply() -> PacketDecoder.Supply {
        guard let deck else { return resampled() }
        // Handed back, it renders 0 only once drained, so nothing is appended after
        while deck.render() == 0 {
            if deck.drained || deck.inputEnded {
                let sourcePosition = resampler?.position ?? decoder?.position ?? 0
                assert(!deck.drained || sourcePosition == deck.position, "handed back off the decoder's next frame")
                self.deck = nil
                return resampled()
            }
            switch resampled() {
            case .frames(let count):
                guard let channels = resampler?.channels ?? decoder?.stereo else { return .ended }
                deck.append(channels, count: count)
                consumeSource(count)
            case .waiting:
                return .waiting
            case .ended:
                deck.endInput()
            }
        }
        return .frames(deck.available)
    }

    func consume(_ count: Int) {
        if let deck { deck.consume(count) } else { consumeSource(count) }
        updatePlaybackByte()
    }

    private func consumeSource(_ count: Int) {
        if let resampler { resampler.consume(count) } else { decoder?.consume(count) }
    }

    /// Converts decoded chunks lazily to the matched rate so cross-rate blends stay aligned without copying upfront
    private func resampled() -> PacketDecoder.Supply {
        guard let resampler else { return decoded() }
        while resampler.available == 0 {
            if resampler.ended { return .ended }
            switch decoded() {
            case .frames(let count):
                guard let decoder else { return .ended }
                let used = resampler.fill(from: decoder.stereo, count: count)
                decoder.consume(used)
            case .waiting:
                return .waiting
            case .ended:
                resampler.flush()
            }
        }
        return .frames(resampler.available)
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
                let end = nativeFrames(stopAt)
                supply = decoder.position < end ? .frames(min(count, Int(end - decoder.position))) : .ended
            }
            if supply == .ended || (supply == .waiting && failure != nil) {
                finished = true
                return .ended
            }
            if supply == .waiting, !loader.isComplete {
                let held = seekRun.map { loader.runEnd(from: $0.start) } ?? max(parsed, loader.available)
                loader.demand(upTo: held + 1)
            } else if case .frames = supply {
                updatePlaybackByte()
            }
            return supply
        } catch {
            fail(error as? AudioFailure ?? .damaged)
            finished = true
            return .ended
        }
    }

    var channels: Crossfade.Channels? {
        deck?.channels ?? resampler?.channels ?? decoder?.stereo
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

    enum ScanResult { case complete, waiting, failed }

    /// A separate decoder keeps playback in place. A failed read mustn't look like the end of the song.
    func scan(from frame: Int64, _ body: (Crossfade.Channels, Int, Int64) -> Bool) -> ScanResult {
        guard let format = source?.format, let scanner = try? PacketDecoder(source: format, file: loader.reader) else { return .failed }
        scanner.seek(to: frame)
        while true {
            guard let block = try? scanner.supply(state) else { return .failed }
            switch block {
            case .frames(let count):
                guard body(scanner.stereo, count, scanner.position) else { return .complete }
                scanner.consume(count)
            case .waiting:
                return .waiting
            case .ended:
                return .complete
            }
        }
    }

    /// Starts a seek run when the decoder seeks past the packets listed from the start and the file's index has a point before it
    /// and reads what has arrived of the run, `receive` ends it once the bytes from the start catch up, so length, padding and sound end still wait for every byte
    private func aim(through target: Int64? = nil) {
        guard let source, let decoder else { return }
        if let from = decoder.seekingFrom {
            // The first point is the first packet's, which the bytes from the start reach first anyway
            if from >= source.packets.frames, !runsFail, !loader.isComplete,
               let point = Self.seekPoint(atOrBefore: from, in: source.seekPoints), point.offset > parsed,
               point.offset < loader.total {
                if seekRun?.start != point.offset {
                    seekRun = SeekRun(source: source.resumed(at: point), start: point.offset)
                    loader.readPosition = point.offset
                    lastPlaybackByte = point.offset
                    loader.setPlaybackByte(point.offset)
                }
            } else {
                leaveRun()
            }
        }
        guard let run = seekRun else { return }
        let end = loader.runEnd(from: run.parsed)
        guard end > run.parsed else { return }
        let chunk = Int(min(end - run.parsed, Int64(Self.pullLength)))
        let scratch = run.buffer(capacity: chunk)
        var at = run.parsed
        do {
            while at < end {
                let count = Int(min(end - at, Int64(chunk)))
                guard loader.readBytes(at: at, count: count, into: scratch) else {
                    throw AudioFailure.damaged
                }
                try run.source.parse(UnsafeRawBufferPointer(rebasing: scratch[..<count]))
                at += Int64(count)
                if let target, run.source.packets.firstFrame + run.source.packets.frames > target { break }
            }
            run.parsed = at
        } catch {
            runsFail = true
            leaveRun()
        }
    }

    /// Binary search over ordered cue points past the first, avoiding linear scans on long mixes
    private static func seekPoint(atOrBefore frame: Int64, in points: [SeekPoint]) -> SeekPoint? {
        guard points.count > 1, points[1].frame <= frame else { return nil }
        var (low, high) = (1, points.count)
        while low + 1 < high {
            let mid = (low + high) >> 1
            if points[mid].frame <= frame {
                low = mid
            } else {
                high = mid
            }
        }
        return points[low]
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

    /// A seek run's packets lie in the bytes held from its start, a long file finishes on the run should its prefix be late
    private var decodingState: PacketDecoder.SourceState {
        guard let run = seekRun else { return state }
        let available = loader.runEnd(from: run.start)
        let complete = loader.skipsPrefix && loader.total > 0 && run.parsed >= loader.total && available >= loader.total
        return PacketDecoder.SourceState(
            packets: run.source.packets, available: available, complete: complete,
            trailingFrames: complete ? run.source.trailingFrames : 0
        )
    }

    private func updatePlaybackByte() {
        // Local files and finished downloads have no network reader left to pace
        guard !loader.isComplete, let source, let format = source.format else { return }
        let packets = seekRun?.source.packets ?? source.packets
        let codecFrame = nativeFrames(position) + format.leadingFrames
        if let offset = byteOffset(for: codecFrame, in: packets), offset != lastPlaybackByte {
            lastPlaybackByte = offset
            loader.setPlaybackByte(offset)
        }
    }

    private func byteOffset(for codecFrame: Int64, in packets: PacketIndex) -> Int64? {
        guard codecFrame >= packets.firstFrame, codecFrame < packets.firstFrame + packets.frames, packets.count > 0 else { return nil }
        if byteCursor.firstFrame == packets.firstFrame, byteCursor.index < packets.count, codecFrame >= byteCursor.startFrame {
            var index = byteCursor.index
            var frame = byteCursor.startFrame
            // Normal playback stays on the current or next few packets, jumping falls through to O(1) index lookup
            let limit = min(index + 8, packets.count)
            while index < limit {
                let entry = packets[index]
                let end = frame + Int64(entry.frames)
                if codecFrame < end {
                    byteCursor = (packets.firstFrame, index, frame)
                    return Int64(entry.offset) + Int64(entry.size)
                }
                frame = end
                index += 1
            }
        }
        guard let found = packets.packet(holding: codecFrame) else { return nil }
        byteCursor = (packets.firstFrame, found.index, found.start)
        let entry = packets[found.index]
        return Int64(entry.offset) + Int64(entry.size)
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
