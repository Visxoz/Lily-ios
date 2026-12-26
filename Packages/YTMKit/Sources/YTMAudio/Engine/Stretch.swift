import Foundation

/// Automix's stretch, its speed linear in frames played between points and held either side, so tempo follows the
/// curve while pitch stays put
struct Stretch: Equatable {
    /// A frame played, counted from the stretch's start, and the song frames per frame played there
    typealias Point = (frame: Double, speed: Double)
    typealias Frames = (left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>)

    private struct Segment: Equatable {
        let frame: Double
        let song: Double
        let speed: Double
        var slope = 0.0
    }

    private let segments: [Segment]

    /// Speeds outside 30 percent smear the sound. Adjacent points must stay distinct on the vocoder's grid.
    init?(_ points: [Point]) {
        guard let first = points.first, first.frame >= 0 else { return nil }
        var segments: [Segment] = []
        segments.reserveCapacity(points.count)
        for point in points {
            let frame = Self.onGrid(point.frame)
            guard frame.isFinite, (0.7...1.3).contains(point.speed) else { return nil }
            let song: Double
            if let previous = segments.last {
                let span = frame - previous.frame
                guard span > 0 else { return nil }
                song = Self.onGrid(previous.song + span * (previous.speed + point.speed) / 2)
                segments[segments.count - 1].slope = (point.speed - previous.speed) / span
            } else {
                song = Self.onGrid(frame * point.speed)
            }
            guard song.isFinite else { return nil }
            segments.append(Segment(frame: frame, song: song, speed: point.speed))
        }
        self.segments = segments
    }

    /// On a grid of 2^-20 frames, so played and song frames differ by an exact constant wherever the speed is 1
    private static func onGrid(_ x: Double) -> Double { (x * 1_048_576).rounded() / 1_048_576 }

    /// The song frames heard over the first `t` frames played
    func songFrames(_ t: Double) -> Double {
        let point = segment(at: t, bySong: false)
        let d = t - point.frame
        guard d > 0 else { return point.song + point.speed * d }
        return point.song + d * (point.speed + point.slope * d / 2)
    }

    /// The frames played by the time `s` song frames are heard
    func playedFrames(_ s: Double) -> Double {
        let point = segment(at: s, bySong: true)
        let d = s - point.song
        guard d > 0 else { return point.frame + d / point.speed }
        // The segment's quadratic solved in the form that stays exact when its slope is 0
        return point.frame + 2 * d / (point.speed + (point.speed * point.speed + 2 * point.slope * d).squareRoot())
    }

    /// Song frames per frame played, `t` frames in
    func speed(at t: Double) -> Double {
        let point = segment(at: t, bySong: false)
        return point.speed + point.slope * max(t - point.frame, 0)
    }

    /// The last point at or before `x`, or the first.
    private func segment(at x: Double, bySong: Bool) -> Segment {
        var (low, high) = (0, segments.count)
        while high - low > 1 {
            let middle = low + (high - low) / 2
            let point = segments[middle]
            if (bySong ? point.song : point.frame) <= x { low = middle } else { high = middle }
        }
        return segments[low]
    }

    /// Nearest frame with halves rounded up, so a position never flips sides at 0
    static func nearest(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }

    /// The song frame heard `played` frames in, rounded as the vocoder reads at speed 1
    func song(at played: Int) -> Int { Self.nearest(songFrames(Double(played))) }

    /// At speed 1 over the hop from `played`, within rounding
    func unity(at played: Int) -> Bool {
        abs(songFrames(Double(played + Vocoder.hop)) - songFrames(Double(played)) - Double(Vocoder.hop)) < 1e-6
    }

    /// Song frames from the stretch's start as appended, silent before it and past the end
    final class Input {
        private var left: UnsafeMutablePointer<Float>
        private var right: UnsafeMutablePointer<Float>
        private var capacity: Int
        /// Where frame `kept` sits in storage
        private var start = 0
        private var kept = 0
        private(set) var end = 0

        init(capacity: Int) {
            self.capacity = capacity
            (left, right) = (Self.storage(capacity), Self.storage(capacity))
        }

        deinit {
            left.deallocate()
            right.deallocate()
        }

        private static func storage(_ capacity: Int) -> UnsafeMutablePointer<Float> {
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            storage.initialize(repeating: 0, count: capacity)
            return storage
        }

        func append(_ channels: Crossfade.Channels, count: Int) {
            let held = end - kept
            if start + held + count > capacity {
                // Moved to the front, into more room only for an append longer than any decoder's
                let size = held + count > capacity ? max(2 * capacity, held + count) : capacity
                let moved = size > capacity ? (Self.storage(size), Self.storage(size)) : (left, right)
                moved.0.update(from: left + start, count: held)
                moved.1.update(from: right + start, count: held)
                if size > capacity {
                    left.deallocate()
                    right.deallocate()
                }
                (left, right, capacity, start) = (moved.0, moved.1, size, 0)
            }
            (left + start + held).update(from: channels.left, count: count)
            (right + start + held).update(from: channels.right, count: count)
            end += count
        }

        /// Frees the frames before `frame`, which no read reaches any more
        func drop(before frame: Int) {
            let dropped = min(max(frame - kept, 0), end - kept)
            start += dropped
            kept += dropped
        }

        /// `count` frames from `frame` on
        func read(at frame: Int, count: Int, into out: Frames) {
            let stop = frame + count
            assert(kept == 0 || frame >= kept || stop <= 0, "dropped frames read")
            let low = min(max(frame, kept), stop)
            let high = max(min(stop, end), low)
            let (before, length) = (low - frame, high - low)
            out.left.update(repeating: 0, count: before)
            out.right.update(repeating: 0, count: before)
            if length > 0 {
                let offset = start + (low - kept)
                (out.left + before).update(from: left + offset, count: length)
                (out.right + before).update(from: right + offset, count: length)
            }
            (out.left + before + length).update(repeating: 0, count: stop - high)
            (out.right + before + length).update(repeating: 0, count: stop - high)
        }
    }

    /// Plays a decoder's frames from `origin` along the curve through the vocoder, which adds no latency
    final class Reader {
        private let curve: Stretch
        private let origin: Int64
        private let input: Input
        private let vocoder: Vocoder
        /// Frames handed on so far through the vocoder
        private var played = 0
        /// The input frame handed on next as it is, once handed back
        private var raw: Int?
        /// Frames played in all, known once the input ends
        private var end = Int.max
        /// The decoder has ended, past its end reads silence
        private(set) var inputEnded = false
        private let arena: Arena
        private let output: Frames
        private var outputStart = 0
        private(set) var available = 0
        private static let capacity = 4_096

        /// Rates where the vocoder's settle back to dry outlasts Automix's shortest bar
        static let rates = 16_000.0...384_000.0

        /// Nil if the transforms can't be set up or the rate is outside `rates`
        init?(curve: Stretch, from origin: Int64, rate: Double) {
            guard Self.rates.contains(rate) else { return nil }
            // Plus a decoder's longest append, so it never grows as a track feeds it
            let input = Input(capacity: Vocoder.held(rate: rate) + 8_192)
            guard let vocoder = Vocoder(curve: curve, input: input, rate: rate) else { return nil }
            (self.curve, self.origin, self.input, self.vocoder) = (curve, origin, input, vocoder)
            arena = Arena([Self.capacity, Self.capacity])
            output = (arena.slices[0], arena.slices[1])
        }

        /// The vocoder idles, the input handed on as it is
        var dry: Bool { vocoder.dry }

        /// The input frame the vocoder plays next, rounded as it reads at speed 1 so a hand back joins seamlessly
        private var heard: Int { curve.song(at: played) }

        /// The song frame next to be handed on
        var position: Int64 { origin + Int64(raw ?? heard) }

        /// Handed back and every frame appended handed on, so the decoder is at `position` with no seek
        var drained: Bool { available == 0 && raw.map { $0 >= input.end } == true }

        /// Hands on the held input as it is from `position` on, called only where the speed stays 1 and the vocoder
        /// already plays it dry, with no append or `endInput` after
        func handBack() {
            guard raw == nil else { return }
            assert(curve.unity(at: played), "handed back off speed 1")
            assert(dry, "handed back while the phases settle")
            // Past the end only by rounding once the input has ended
            raw = min(heard, input.end)
            available = 0
        }

        var channels: Crossfade.Channels {
            (UnsafePointer(output.left + outputStart), UnsafePointer(output.right + outputStart))
        }

        func consume(_ count: Int) {
            let count = min(count, available)
            outputStart += count
            available -= count
            if let raw { self.raw = raw + count } else { played += count }
        }

        func append(_ channels: Crossfade.Channels, count: Int) {
            input.append(channels, count: count)
        }

        func endInput() {
            inputEnded = true
            end = Int(curve.playedFrames(Double(input.end)).rounded(.up))
        }

        /// The frames ready, rendering more once they are all consumed, 0 when it needs more input
        func render() -> Int {
            guard available == 0 else { return available }
            outputStart = 0
            if let raw {
                available = max(min(input.end - raw, Self.capacity), 0)
                input.read(at: raw, count: available, into: output)
                return available
            }
            var count = 0
            while count < Self.capacity, played + count < end, inputEnded || vocoder.needs <= input.end {
                if vocoder.step(into: (output.left + count, output.right + count)) {
                    count += Vocoder.hop
                }
            }
            available = max(min(count, end - played), 0)
            return available
        }
    }
}
