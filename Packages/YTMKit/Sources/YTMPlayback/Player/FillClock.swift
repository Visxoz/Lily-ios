import QuartzCore

/// Follows the audio clock for a lyric fill that Core Animation moves by itself, so it is set going again only once
/// the two part, as a stall, a loop, a Cast report or an Automix blend can do without a word
public struct FillClock: Sendable {
    /// The song at `time` when the host clock read `host`, going on at `rate` song seconds a second, 0 while held
    public struct Run: Equatable, Sendable {
        let time: Double
        let host: Double
        let rate: Double

        public static func held(at time: Double) -> Run { Run(time: time, host: 0, rate: 0) }

        public func time(at host: Double) -> Double { time + (host - self.host) * rate }

        public func later(by seconds: Double) -> Run { Run(time: time + seconds, host: host, rate: rate) }
    }

    /// Less than a frame of the fill
    static let drift = 0.02

    public private(set) var run: Run
    private var last: (time: Double, host: Double)

    public init(_ time: Double, at host: Double) {
        run = .held(at: time)
        last = (time, host)
    }

    /// Seconds until the next check, short while the song has yet to move after a play or seek
    public var wait: Double { run.rate == 0 ? 1.0 / 30 : 0.1 }

    public mutating func follow(_ time: Double, at host: Double, speed: Double) {
        let moved = time - last.time, passed = host - last.host
        last = (time, host)
        guard (moved == 0) != (run.rate == 0) || abs(run.time(at: host) - time) > Self.drift else { return }
        // A blend bends the speed by a little, more than that was a jump
        let bends = run.rate > 0 && (0.7...1.4).contains(moved / passed / speed)
        run = Run(time: time, host: host, rate: moved == 0 ? 0 : bends ? moved / passed : speed)
    }

    /// Follows `song` until `isDone`, handing `show` each new run
    @MainActor public static func track(
        speed: Double,
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0), tolerance: .milliseconds(5)) },
        song: () -> Double, isDone: (Double) -> Bool, show: (Run) -> Void
    ) async {
        var clock = FillClock(song(), at: CACurrentMediaTime())
        // A sleep already over when cancelled doesn't throw, and a pause's fade would set the held fill going again
        while (try? await sleep(clock.wait)) != nil, !Task.isCancelled {
            let time = song(), before = clock.run
            clock.follow(time, at: CACurrentMediaTime(), speed: speed)
            if clock.run != before { show(clock.run) }
            if isDone(time) { return }
        }
    }
}

/// When a word, or anything else that fills, is sung
public struct FillSpan: Hashable, Sendable {
    let start: Double
    let end: Double

    /// Lit all along
    public static let lit = FillSpan(start: -.infinity, end: -.infinity)

    /// Lights as this one is done
    public var after: FillSpan { FillSpan(start: max(start, end), end: max(start, end)) }

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    /// How much has been sung by `time`, one without length lights once it starts
    public func fraction(at time: Double) -> Double {
        end > start ? min(max((time - start) / (end - start), 0), 1) : time >= start ? 1 : 0
    }

    /// When the host clock sees it start to fill, maybe already past, and for how long. Nil once full or while held
    public func motion(in run: FillClock.Run, at host: Double) -> (begin: Double, length: Double)? {
        guard run.rate > 0, start.isFinite, end.isFinite, fraction(at: run.time(at: host)) < 1 else { return nil }
        return (run.host + (start - run.time) / run.rate, max(end - start, 0) / run.rate)
    }
}
