import AVFoundation
import Synchronization
import Testing
@testable import YTMAudio

private final class EventLog: Sendable {
    private struct State {
        var events: [AudioEvent] = []
        var flushes: [CheckedContinuation<Void, Never>] = []
        var finished = false
    }

    private let state = Mutex(State())

    var events: [AudioEvent] { state.withLock(\.events) }

    func append(_ event: AudioEvent) {
        state.withLock { $0.events.append(event) }
    }

    func finishFlush() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.flushes.isEmpty ? nil : state.flushes.removeFirst()
        }
        waiter?.resume()
    }

    func close() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.finished = true
            defer { state.flushes.removeAll() }
            return state.flushes
        }
        for waiter in waiters { waiter.resume() }
    }

    func enqueueFlush(_ yieldFence: () -> Void) async {
        await withCheckedContinuation { continuation in
            let alreadyFinished = state.withLock { state -> Bool in
                if state.finished { return true }
                state.flushes.append(continuation)
                yieldFence()
                return false
            }
            if alreadyFinished { continuation.resume() }
        }
    }
}

/// The engine rendering offline, faster than real time, with every event it sends.
final class OfflinePlayback: Sendable {
    private static let flushSession = UInt64.max
    let engine: PlaybackEngine
    let rate: Double
    private let cacheDirectory: URL
    private let sink: AsyncStream<PlaybackEngine.Stamped>.Continuation
    private let received = EventLog()
    private let relay: Task<Void, Never>
    /// Set as a wait for sound runs out and fails the test, so no later piece waits as long again
    private let gaveUp = Atomic(false)

    /// Rendering at `rate`, as a device would.
    convenience init(files: [String: Data], rate: Double = Fixtures.rate) {
        self.init(source: MemoryByteSource(files: files), rate: rate)
    }

    init(source: any ByteSource, rate: Double = Fixtures.rate) {
        self.rate = rate
        let (stream, sink) = AsyncStream.makeStream(of: PlaybackEngine.Stamped.self)
        self.sink = sink
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-offline-\(UUID().uuidString)")
        cacheDirectory = directory
        let cache = AudioCache.Location(directory: directory, limit: 64 << 20)
        engine = PlaybackEngine(output: .offline(sampleRate: rate), source: source, cache: cache, events: sink)
        relay = Task { [received] in
            for await stamped in stream {
                if stamped.session == Self.flushSession {
                    received.finishFlush()
                } else {
                    received.append(stamped.event)
                }
            }
            received.close()
        }
    }

    deinit {
        sink.finish()
        relay.cancel()
        let directory = cacheDirectory
        engine.send {
            $0.shutDown()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// `samples` alone as Opus in WebM
    static func single(_ samples: [Float], loudnessDB: Float = 0) throws -> (playback: OfflinePlayback, file: Data, item: AudioItem) {
        let file = try Fixtures.opusWebM(samples)
        return try (OfflinePlayback(files: ["one": file]), file, AudioItem.fixture("one", length: file.count, loudnessDB: loudnessDB))
    }

    /// Two items as Opus in WebM, ready to queue one into two
    static func pair(
        _ first: [Float], _ second: [Float], loudnessDB: (Float, Float) = (0, 0)
    ) throws -> (playback: OfflinePlayback, files: [String: Data], one: AudioItem, two: AudioItem) {
        let files = ["one": try Fixtures.opusWebM(first), "two": try Fixtures.opusWebM(second)]
        return try (
            OfflinePlayback(files: files), files,
            AudioItem.fixture("one", in: files, loudnessDB: loudnessDB.0),
            AudioItem.fixture("two", in: files, loudnessDB: loudnessDB.1)
        )
    }

    var events: [AudioEvent] { received.events }

    /// Pins first, as offline the clock moves only when pinned
    func pinnedPosition() async -> Double {
        await state { engine in
            engine.pinClock()
            return engine.clock.position(at: 0)
        }
    }

    func state<T: Sendable>(_ body: @escaping @Sendable (isolated PlaybackEngine) -> T) async -> T {
        await withCheckedContinuation { continuation in
            engine.send { continuation.resume(returning: body($0)) }
        }
    }

    /// Check alongside the engine's timers. A busy test runner can wake after both deadlines.
    func outputRunning(after delay: DispatchTimeInterval, performing action: @escaping @Sendable (isolated PlaybackEngine) -> Void) async -> Bool {
        let engine = engine
        return await withCheckedContinuation { result in
            engine.send { player in
                action(player)
                engine.queue.asyncAfter(deadline: .now() + delay) {
                    result.resume(returning: engine.assumeIsolated { $0.graph.engine.isRunning })
                }
            }
        }
    }

    /// The left channel of `seconds` rendered.
    func render(seconds: Double) async -> [Float] {
        await render(seconds: seconds, stereo: false).left
    }

    /// Frames the sound unit's limiter holds back, so what a command changes reaches a render this late.
    var held: Int { Limiter.delay(rate: rate) }

    /// `render(seconds:)` from where what a command sent before it is heard.
    func heard(seconds: Double) async -> [Float] {
        Array(await render(seconds: seconds).dropFirst(held))
    }

    /// Both channels of `seconds` rendered, each piece once the engine has sound ahead of it.
    func renderBoth(seconds: Double) async -> (left: [Float], right: [Float]) {
        await render(seconds: seconds, stereo: true)
    }

    private func render(seconds: Double, stereo: Bool) async -> (left: [Float], right: [Float]) {
        let target = Int(seconds * rate)
        let aligned = ((max(target, 0) + 1_023) / 1_024) * 1_024
        var out: (left: [Float], right: [Float]) = ([], [])
        out.left.reserveCapacity(aligned)
        if stereo { out.right.reserveCapacity(aligned) }
        while out.left.count < target {
            let piece = await nextPiece(stereo: stereo)
            out.left += piece.left
            if stereo { out.right += piece.right }
        }
        // Drain any events already yielded to `AsyncStream` so `playback.events` is up to date on return.
        await received.enqueueFlush {
            sink.yield(PlaybackEngine.Stamped(session: Self.flushSession, event: .finished))
        }
        return out
    }

    private func nextPiece(stereo: Bool) async -> (left: [Float], right: [Float]) {
        if !gaveUp.load(ordering: .relaxed) {
            for poll in 1...5_000 {
                // The player can hold a finished buffer's callback until it renders again, so a long wait nudges it on
                let nudging = poll.isMultiple(of: 250)
                if let piece = await state({ Self.pieceIfReady($0, stereo: stereo, nudging: nudging) }) {
                    return piece
                }
                try? await Task.sleep(for: .milliseconds(1))
            }
            gaveUp.store(true, ordering: .relaxed)
            let stuck = await state { Self.describe($0) }
            Issue.record("no sound ready to render after 5,000 polls: \(stuck)")
        }
        return await state { Self.piece($0, stereo: stereo) }
    }

    /// Both channels of the next 1,024 frames, silent if the render failed.
    static func piece(_ engine: isolated PlaybackEngine) -> (left: [Float], right: [Float]) {
        piece(engine, stereo: true)
    }

    private static func pieceIfReady(_ engine: isolated PlaybackEngine, stereo: Bool, nudging: Bool) -> (left: [Float], right: [Float])? {
        guard ready(engine, nudging: nudging) else { return nil }
        return piece(engine, stereo: stereo)
    }

    private static func piece(_ engine: isolated PlaybackEngine, stereo: Bool) -> (left: [Float], right: [Float]) {
        let frames: AVAudioFrameCount = 1_024
        let count = Int(frames)
        let format = engine.graph.engine.manualRenderingFormat
        guard engine.graph.engine.isRunning, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              (try? engine.graph.engine.renderOffline(frames, to: buffer)) != nil, let channels = buffer.floatChannelData,
              buffer.format.channelCount == 2
        else { return ([Float](repeating: 0, count: count), stereo ? [Float](repeating: 0, count: count) : []) }
        let rendered = Int(buffer.frameLength)
        let left = Array(UnsafeBufferPointer(start: channels[0], count: rendered))
        let right = stereo ? Array(UnsafeBufferPointer(start: channels[1], count: rendered)) : []
        return (left, right)
    }

    private static func ready(_ engine: isolated PlaybackEngine, nudging: Bool) -> Bool {
        guard let producing = engine.producing, !engine.paused, !engine.awaitingNext else { return true }
        guard engine.playerRunning else { return false }
        let rendered = renderedFrames(engine)
        // Wait for AVAudioPlayerNode's async `.dataRendered` callback before pulling further ahead, or nudged, not far past it
        if let first = engine.scheduled.first, rendered >= first.start + Int64(first.frames) + (nudging ? 8_192 : 0) {
            return false
        }
        let unrendered = engine.playerFrames - rendered
        // Keep four output pulls in reserve. One 1,024-frame pull at 48 kHz consumes 4,096 player frames at 192 kHz.
        let outputRate = engine.graph.engine.manualRenderingFormat.sampleRate
        let playerRate = engine.graph.playerFormat?.sampleRate ?? outputRate
        let reserve = Int((4_096 * max(1, playerRate / outputRate)).rounded(.up))
        return (engine.aheadFrames >= reserve && unrendered >= reserve) || producing.finished || engine.fade != nil
    }

    /// Where the last render began on the player's timeline, 0 before its first
    private static func renderedFrames(_ engine: isolated PlaybackEngine) -> Int64 {
        guard let nodeTime = engine.graph.player.lastRenderTime, nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid,
              let time = engine.graph.player.playerTime(forNodeTime: nodeTime) else { return 0 }
        return time.sampleTime
    }

    /// What `ready` goes by, for when it never comes true
    private static func describe(_ engine: isolated PlaybackEngine) -> String {
        let end = engine.scheduled.first.map { "\($0.start + Int64($0.frames))" } ?? "none"
        return "player running \(engine.playerRunning), rendered to \(renderedFrames(engine)), oldest buffer ends at \(end), "
            + "scheduled to \(engine.playerFrames), \(engine.aheadFrames) frames ahead"
    }
}
