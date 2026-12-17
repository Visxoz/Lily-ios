import Foundation
import Testing
@testable import YTMAudio

private typealias Stereo = (left: [Float], right: [Float])

private extension Stretch {
    /// From 1 to `speed` over `ramp` frames played, then held
    init?(ramp: Double, speed: Double) {
        self.init([(0, 1), (ramp, speed)])
    }
}

private func sine(_ hz: Double, _ frames: Int, amplitude: Float = 0.5) -> [Float] {
    var out = [Float](repeating: 0, count: frames)
    let scale = 2 * Double.pi * hz / Fixtures.rate
    for frame in 0..<frames {
        out[frame] = amplitude * Float(sin(scale * Double(frame)))
    }
    return out
}

private func noise(_ frames: Int, seed: UInt32) -> Stereo {
    (Fixtures.noise(frames: frames, seed: seed), Fixtures.noise(frames: frames, seed: seed + 1))
}

private func append(_ input: Stereo, _ frames: Range<Int>, to reader: Stretch.Reader) {
    input.left.withUnsafeBufferPointer { left in
        input.right.withUnsafeBufferPointer { right in
            guard let left = left.baseAddress, let right = right.baseAddress else { return }
            reader.append((left + frames.lowerBound, right + frames.lowerBound), count: frames.count)
        }
    }
}

/// Up to `frames` played along `curve` from `input`'s frame `origin`, as a track reads its decoder, fed `piece`
/// frames at a time and handed on at most `take` at a time
private func stretch(
    _ input: Stereo, _ curve: Stretch, from origin: Int = 0, rate: Double = Fixtures.rate, frames: Int = .max, piece: Int = 4_096,
    take: Int = .max
) throws -> Stereo {
    let reader = try #require(Stretch.Reader(curve: curve, from: Int64(origin), rate: rate))
    let expected = min(frames, max(input.left.count - origin, 0))
    var (fed, out) = (origin, Stereo([], []))
    out.left.reserveCapacity(expected)
    out.right.reserveCapacity(expected)
    // Hoist buffer pointer acquisition out of the render loop so single-frame chunking avoids 200k closure entries
    input.left.withUnsafeBufferPointer { leftBuf in
        input.right.withUnsafeBufferPointer { rightBuf in
            let leftBase = leftBuf.baseAddress
            let rightBase = rightBuf.baseAddress
            while out.left.count < frames {
                let ready = reader.render()
                if ready > 0 {
                    let count = min(ready, take, frames - out.left.count)
                    if count == 1 {
                        out.left.append(reader.channels.left[0])
                        out.right.append(reader.channels.right[0])
                    } else {
                        out.left.append(contentsOf: UnsafeBufferPointer(start: reader.channels.left, count: count))
                        out.right.append(contentsOf: UnsafeBufferPointer(start: reader.channels.right, count: count))
                    }
                    reader.consume(count)
                } else if reader.inputEnded {
                    break
                } else if fed < input.left.count, let leftBase, let rightBase {
                    let end = min(fed + piece, input.left.count)
                    reader.append((leftBase + fed, rightBase + fed), count: end - fed)
                    fed = end
                } else {
                    reader.endInput()
                }
            }
        }
    }
    return out
}

/// Bit-exact comparison of two contiguous float slices, distinguishing -0 and NaN payloads without copying
private func bitEqual(_ lhs: ArraySlice<Float>, _ rhs: ArraySlice<Float>) -> Bool {
    guard lhs.count == rhs.count else { return false }
    let bytes = lhs.count * MemoryLayout<Float>.stride
    guard bytes > 0 else { return true }
    return lhs.withUnsafeBytes { l in
        rhs.withUnsafeBytes { r in
            guard let lb = l.baseAddress, let rb = r.baseAddress else { return false }
            return memcmp(lb, rb, bytes) == 0
        }
    }
}

private func bitEqual(_ a: Stereo, _ b: Stereo) -> Bool {
    bitEqual(a.left[...], b.left[...]) && bitEqual(a.right[...], b.right[...])
}

private func bitEqual(_ a: Stereo, from offset: Int, _ b: Stereo) -> Bool {
    bitEqual(a.left[offset...], b.left[offset...]) && bitEqual(a.right[offset...], b.right[offset...])
}

/// Each click, a song frame, heard once and within 1 ms of where `curve` plays it
private func expectSingleAndOnTime(_ out: [Float], clicks: [Int], curve: Stretch, radius: Int = 2_400) throws {
    // Evaluate high-passed edges directly within each click's window so the bed never allocates a full-length buffer
    for click in clicks {
        let at = curve.playedFrames(Double(click))
        let low = Int(at) - radius
        let high = Int(at) + radius
        try #require(low < high)
        var peak = low
        var peakEdge: Float = -1
        for i in low..<high {
            let edge = abs(out[i + 1] - out[i])
            if edge > peakEdge {
                peakEdge = edge
                peak = i
            }
        }
        #expect(abs(Double(peak) - at) <= 48, "within 1 ms at \(click)")
        var echo: Float = 0
        for i in low..<high where abs(i - peak) > 48 {
            let edge = abs(out[i + 1] - out[i])
            if edge > echo { echo = edge }
        }
        #expect(echo < peakEdge / 4, "single at \(click)")
    }
}

/// Played along `curve` fed a hop at a time, with the input frame under each output frame, whether the transforms
/// idled all through the render that gave it, and how far past the frame heard the input reached at each ask for more
private func watch(_ input: Stereo, _ curve: Stretch) throws -> (out: Stereo, source: [Int], dry: [Bool], asks: [(played: Int, past: Int)]) {
    let reader = try #require(Stretch.Reader(curve: curve, from: 0, rate: Fixtures.rate))
    var (fed, out, source, dry, asks) = (0, Stereo([], []), [Int](), [Bool](), [(played: Int, past: Int)]())
    out.left.reserveCapacity(input.left.count)
    out.right.reserveCapacity(input.right.count)
    source.reserveCapacity(input.left.count)
    dry.reserveCapacity(input.left.count)
    while true {
        let before = reader.dry
        let ready = reader.render()
        if ready > 0 {
            out.left.append(contentsOf: UnsafeBufferPointer(start: reader.channels.left, count: ready))
            out.right.append(contentsOf: UnsafeBufferPointer(start: reader.channels.right, count: ready))
            source += Int(reader.position)..<(Int(reader.position) + ready)
            dry += repeatElement(before && reader.dry, count: ready)
            reader.consume(ready)
        } else if reader.inputEnded {
            return (out, source, dry, asks)
        } else if fed < input.left.count {
            asks.append((out.left.count, fed - Int(reader.position)))
            let end = min(fed + Stretch.Vocoder.hop, input.left.count)
            append(input, fed..<end, to: reader)
            fed = end
        } else {
            reader.endInput()
        }
    }
}

#if DEBUG
private let optimised = false
#else
private let optimised = true
#endif

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
nonisolated(unsafe) private var mallocs = 0
nonisolated(unsafe) private var counted = pthread_self()

/// Allocations on this thread while `body` runs, counted through the hook libmalloc keeps for stack logging
private func allocations(_ body: () -> Void) throws -> Int {
    let hook = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger")).assumingMemoryBound(to: MallocLogger?.self)
    let saved = hook.pointee
    (mallocs, counted) = (0, pthread_self())
    hook.pointee = { type, _, _, _, _, _ in
        if type & 2 != 0, pthread_equal(counted, pthread_self()) != 0 { mallocs += 1 }
    }
    body()
    hook.pointee = saved
    return mallocs
}

struct StretchTests {
    /// Cached test fixtures shared across parameterised cases so identical signals are not re-synthesised per argument
    private static let chunkTestInput: Stereo = {
        var left = Fixtures.noise(frames: 200_000, seed: 3)
        for click in stride(from: 6_000, to: 200_000, by: 9_000) { left[click] += 0.8 }
        return (left, sine(220, 200_000))
    }()
    private static let clickBed = sine(55, 144_000, amplitude: 0.1)
    private static let rollBed: [Float] = {
        let low = sine(55, 96_000, amplitude: 0.1)
        let high = sine(440, 96_000, amplitude: 0.15)
        var out = [Float](repeating: 0, count: 96_000)
        for i in 0..<96_000 { out[i] = low[i] + high[i] }
        return out
    }()
    private static let pitchTone = sine(1_000, 96_000)
    private static let midSongTone = sine(440, 96_000)

    @Test func padsWindowsOutsideTheRetainedInput() {
        let input = Stretch.Input(capacity: 4)
        let output = Stretch.Arena([4, 4])
        let left = output.slices[0], right = output.slices[1]
        func check(_ frame: Int, _ expected: [Float]) {
            left.update(repeating: .nan, count: 4)
            right.update(repeating: .nan, count: 4)
            input.read(at: frame, count: 4, into: (left, right))
            #expect(expected.indices.allSatisfy { left[$0] == expected[$0] && right[$0] == -expected[$0] })
        }
        let samples: [Float] = [1, 2, 3, 4, -1, -2, -3, -4]
        withExtendedLifetime(output) {
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                input.append((base, base + 4), count: 4)
                check(-20, [0, 0, 0, 0])
                check(-2, [0, 0, 1, 2])
                input.drop(before: 3)
                input.append((base, base + 4), count: 3)
                check(3, [4, 1, 2, 3])
                check(5, [2, 3, 0, 0])
                check(20, [0, 0, 0, 0])
            }
        }
    }

    @Test(arguments: [44_100.0, 48_000.0])
    func playsTheSongAsItIsFromFrame0AtSpeed1(rate: Double) throws {
        let input = noise(96_000, seed: 1)
        // Started mid song with nothing appended from before
        let out = try stretch(input, try #require(Stretch([(0, 1)])), from: 10_000, rate: rate)
        #expect(
            bitEqual(out.left[...], input.left[10_000...]) && bitEqual(out.right[...], input.right[10_000...]),
            "bit for bit, the tail drained with not a frame more"
        )
    }

    @Test(arguments: [16_000.0, 44_100.0, 48_000.0, 192_000.0])
    func soundsTheSameHoweverItIsFedOrTaken(rate: Double) throws {
        let input = Self.chunkTestInput
        // Through both ends of the speeds allowed, where reads reach furthest, then dry for longer than any input held and stretched again
        let ramp: [Stretch.Point] = [(0, 1), (12_000, 1.3), (30_000, 0.7), (48_000, 1)]
        let curve = try #require(Stretch(ramp + ramp.map { ($0.frame + 130_000, $0.speed) }))
        let whole = try stretch(input, curve, rate: rate, piece: 200_000)
        #expect(whole.left.count == 201_800, "47,100 song frames over each 48,000 played, the rest at speed 1")
        // 30,000 grows the input while it holds frames; every chunking runs at every rate, including 192 kHz where held hits its cap
        for (piece, take) in [(1, Int.max), (977, 333), (8_192, 1), (30_000, 4_096)] {
            #expect(bitEqual(try stretch(input, curve, rate: rate, piece: piece, take: take), whole), "fed \(piece), taken \(take)")
        }
    }

    @Test func mapsBothWaysExactlyThroughARamp() throws {
        let curve = try #require(Stretch([(0, 1), (24_000, 1.12), (48_000, 1.12), (72_000, 0.94)]))
        #expect(abs(curve.songFrames(24_000) - 24_000 * 1.06) < 1e-9)
        #expect(abs(curve.songFrames(48_000) - 24_000 * 2.18) < 1e-9)
        #expect(abs(curve.songFrames(96_000) - 24_000 * (2.18 + 1.03 + 0.94)) < 1e-6, "held past the last point")
        var (last, worst) = (-Double.infinity, 0.0)
        var rising = true
        for t in stride(from: -1_000.0, through: 100_000, by: 37.5) {
            let s = curve.songFrames(t)
            rising = rising && s > last
            last = s
            worst = max(worst, abs(curve.playedFrames(s) - t), abs(curve.songFrames(curve.playedFrames(t)) - t))
        }
        #expect(rising)
        #expect(worst < 1e-6)
        // Half a frame on after the ramp, where rounding once read a frame twice or skipped one at speed 1
        let half = try #require(Stretch([(0, 1), (1_000, 1.002), (1_500, 1)]))
        #expect(stride(from: 1_500, to: 2_000_000, by: 512).allSatisfy { half.song(at: $0 + 512) - half.song(at: $0) == 512 })
    }

    @Test func refusesCurvesItCannotPlay() throws {
        #expect(Stretch([]) == nil)
        #expect(Stretch([(0, 1.31)]) == nil, "past 30 percent")
        #expect(Stretch([(0, 0.69)]) == nil, "past 30 percent")
        #expect(Stretch([(0, 1), (0, 1.1)]) == nil, "frames not rising")
        #expect(Stretch([(-1, 1)]) == nil)
        #expect(Stretch([(0, 1), (.infinity, 1.1)]) == nil)
        #expect(Stretch([(.greatestFiniteMagnitude, 1)]) == nil, "the frame overflows the fixed-point grid")
        #expect(Stretch([(.greatestFiniteMagnitude / 1_048_576, 1.3)]) == nil, "the song position overflows the grid")
        #expect(Stretch([(0, 1), (0x1p-22, 1.1)]) == nil, "the two points round to the same frame")
        #expect(Stretch([(0, .nan)]) == nil)
        let curve = try #require(Stretch([(0, 1)]))
        #expect([15_999, 384_001, .nan].allSatisfy { Stretch.Reader(curve: curve, from: 0, rate: $0) == nil }, "rates out of range")
        #expect(abs((Stretch([(1_000, 1.1)])?.songFrames(500) ?? 0) - 550) < 1e-9, "the first speed held before its point")
    }

    @Test(arguments: [(0.94, 51_064), (1.06, 45_284), (1.12, 42_858)])
    func lastsAsLongAsItsSpeedSays(speed: Double, frames: Int) throws {
        let out = try stretch(noise(48_000, seed: 4), try #require(Stretch([(0, speed)])))
        #expect(out.left.count == frames, "48,000 frames over the speed, rounded up")
        let tail = out.left.suffix(512).map { $0 * $0 }.reduce(0, +) / 512
        #expect(tail > 0.005, "the last frames are heard, not silence")
    }

    // Half a second apart once the speed is held, then close onsets at the ends allowed, then all through a slow ramp
    @Test(arguments: [(24_000, 0.94, 6_000.0), (24_000, 1.06, 6_000), (24_000, 1.12, 6_000), (5_600, 0.8, 6_000), (5_600, 1.25, 6_000), (5_600, 0.8, 120_000), (5_600, 1.25, 120_000)])
    func keepsEachClickSingleAndOnTime(gap: Int, speed: Double, ramp: Double) throws {
        var left = Self.clickBed
        let clicks = Array(stride(from: 12_000, to: 132_000, by: gap))
        for click in clicks { left[click] += 0.8 }
        let curve = try #require(Stretch(ramp: ramp, speed: speed))
        try expectSingleAndOnTime(try stretch((left, left), curve).left, clicks: clicks, curve: curve)
    }

    @Test(arguments: [0.8, 1.25])
    func handlesCloseOnsetLocksWithoutAliasing(speed: Double) throws {
        // 16th-note drum roll at 2,800 frames over a harmonic bed, forcing forward past half-window and backward lock jumps
        var left = Self.rollBed
        let clicks = Array(stride(from: 12_000, to: 84_000, by: 2_800))
        for click in clicks { left[click] += 0.8 }
        let curve = try #require(Stretch(ramp: 6_000, speed: speed))
        let out = try stretch((left, left), curve)
        #expect(out.left.allSatisfy(\.isFinite) && out.right.allSatisfy(\.isFinite))
        var maxPeak: Float = 0
        for sample in out.left {
            let level = abs(sample)
            if level > maxPeak { maxPeak = level }
        }
        #expect(maxPeak < 2, "no blowup from phase unwrapping")
        try expectSingleAndOnTime(out.left, clicks: clicks, curve: curve, radius: 1_000)
    }

    @Test func keepsLowEndAttacksInPhaseAcrossARamp() throws {
        // 5 ms rectangular pulses concentrate energy below 150 Hz and must not invert into pre-ringing mid ramp
        let period = 24_000
        let length = 360_000
        var left = [Float](repeating: 0, count: length)
        let beats = Array(stride(from: 6_000, to: length - 6_000, by: period))
        for beat in beats {
            for offset in 0..<240 { left[beat + offset] = 0.4 }
        }
        let curve = try #require(Stretch([(0, 1), (48_000, 1), (240_000, 1.05), (360_000, 1.05)]))
        let out = try stretch((left, left), curve).left
        for beat in beats {
            let at = Int(curve.playedFrames(Double(beat)).rounded())
            guard at >= 2_400, at + 2_400 < out.count else { continue }
            let preRing = out[(at - 120)..<(at - 16)].map(abs).max() ?? 0
            let peak = out[(at - 16)..<(at + 260)].max() ?? 0
            #expect(peak > 0.25 && preRing < peak / 3, "in phase at \(beat) (peak \(peak), preRing \(preRing))")
        }
    }

    @Test(arguments: [0.94, 1.06, 1.12])
    func keepsASinesPitch(speed: Double) throws {
        let tone = Self.pitchTone
        let out = try stretch((tone, tone), try #require(Stretch([(0, speed)]))).left
        let rises = { (x: ArraySlice<Float>) in zip(x, x.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count }
        // A second from the middle rises 1,000 times as the input does, followed tempo would move it by 1,000 times speed less 1
        #expect(abs(rises(out[24_000..<72_000]) - rises(tone[24_000..<72_000])) <= 1)
    }

    @Test func handsOnTheInputAsItIsWhileAtSpeed1() throws {
        let input = noise(220_000, seed: 6)
        let curve = try #require(Stretch([(0, 1), (24_000, 1), (48_000, 1.06), (72_000, 1), (120_000, 1), (144_000, 0.94), (168_000, 1)]))
        let (out, source, dry, asks) = try watch(input, curve)
        #expect(out.left.count == 220_000, "as many frames ahead of the song through each ramp as behind")
        var error = [Float](repeating: 0, count: out.left.count)
        for i in 0..<out.left.count {
            let src = source[i]
            error[i] = max(abs(out.left[i] - input.left[src]), abs(out.right[i] - input.right[src]))
        }
        #expect(dry.indices.allSatisfy { !dry[$0] || error[$0] == 0 }, "as it is while dry")
        // Windows from 22,528 and 118,784 on reach where the speed moves
        #expect(dry[..<22_528].allSatisfy { $0 } && dry[90_000..<118_784].allSatisfy { $0 } && dry[190_000...].allSatisfy { $0 })
        #expect(!dry[22_528..<72_000].contains(true) && !dry[118_784..<168_000].contains(true), "stretched by the vocoder")
        #expect(asks.allSatisfy { !dry[min($0.played, dry.count - 1)] || $0.past <= Stretch.Vocoder.hop }, "a hop ahead while dry")
        #expect(asks.contains { $0.past > 8_000 }, "far ahead while stretching")
        // A restart's first block starts on the input, and settling has died away by the frame it idles from
        var joins = [22_528, 118_784]
        for start in joins {
            #expect((error[start..<(start + Stretch.Vocoder.hop)].max() ?? 1) < 1e-6, "joins stretched at \(start)")
        }
        for back in [72_000, 168_000] {
            let idle = try #require(dry[back...].firstIndex(of: true))
            let flip = try #require(error[..<idle].lastIndex { $0 != 0 }) + 1
            #expect((error[(flip - 4)..<flip].max() ?? 1) < 1e-6, "joins dry at \(flip)")
            joins.append(flip)
        }
        // Clicks either side of each join, one still settling before each return to dry
        var clicked = sine(55, 220_000, amplitude: 0.1)
        let clicks = joins.flatMap { [curve.song(at: $0 - 1_500), curve.song(at: $0 + 1_500)] }
        for click in clicks { clicked[click] += 0.8 }
        try expectSingleAndOnTime(try stretch((clicked, clicked), curve).left, clicks: clicks, curve: curve)
    }

    @Test func restartsAsIfItHadNeverIdled() throws {
        var chord = zip(sine(440, 96_000, amplitude: 0.3), sine(1_234, 96_000, amplitude: 0.2)).map(+)
        // Onsets a reach past the last frame at speed 1, as only the reference locks to nearer ones
        for click in stride(from: 28_000, to: 96_000, by: 5_600) { chord[click] += 0.8 }
        let input = (chord, sine(330, 96_000))
        let idling = try stretch(input, try #require(Stretch([(0, 1), (24_000, 1), (48_000, 1.06)])))
        // Too far off speed 1 to idle and too close to read other frames
        let never = try stretch(input, try #require(Stretch([(0, 1 + 4e-9), (24_000, 1 + 4e-9), (48_000, 1.06)])))
        #expect(idling.left.count == never.left.count)
        // From the block its restart hands on first
        #expect(bitEqual(idling, from: 22_528, never), "bit for bit through the ramp and after")
        // A stretch before leaves nothing behind, the same song played without it starts 720 frames on
        let again = try stretch(input, try #require(Stretch([(0, 1), (6_000, 1.06), (12_000, 1.06), (18_000, 1), (60_000, 1), (84_000, 1.06)])))
        let fresh = try stretch((Array(chord[720...]), Array(input.1[720...])), try #require(Stretch([(0, 1), (60_000, 1), (84_000, 1.06)])))
        #expect(bitEqual(again, from: 58_880, fresh))
    }

    @Test func handsBackTheHeldInputAsItIsAndDrains() throws {
        let input = noise(192_000, seed: 8)
        let origin = 5_000
        let curve = try #require(Stretch([(0, 1), (24_000, 1), (48_000, 1.06), (72_000, 1.06), (96_000, 1)]))
        let reader = try #require(Stretch.Reader(curve: curve, from: Int64(origin), rate: Fixtures.rate))
        var (fed, played, worst, after) = (origin, 0, Float(0), 0)
        var exact = true
        while !reader.drained {
            if played == 115_000 {
                let position = reader.position
                reader.handBack()
                #expect(reader.position == position, "handed back where it was")
            }
            let ready = reader.render()
            if ready > 0 {
                let (count, at) = (min(ready, 777, played < 115_000 ? 115_000 - played : .max), Int(reader.position))
                for i in 0..<count {
                    let (left, right) = (reader.channels.left[i], reader.channels.right[i])
                    if played + i >= 110_400 {
                        worst = max(worst, abs(left - input.left[at + i]), abs(right - input.right[at + i]))
                    }
                    if played + i >= 115_000 {
                        exact = exact && left == input.left[at + i] && right == input.right[at + i]
                        after += 1
                    }
                }
                reader.consume(count)
                played += count
            } else {
                try #require(played < 115_000, "no input asked for once handed back")
                try #require(fed < input.left.count, "enough input to reach the hand back")
                let end = min(fed + 4_096, input.left.count)
                append(input, fed..<end, to: reader)
                fed = end
            }
        }
        #expect(worst < 1e-6, "dry before the hand back")
        #expect(exact && after > 0, "the input bit for bit after it")
        #expect(reader.position == Int64(fed), "drained at the decoder's next frame")
    }

    @Test func handsBackAtTheEndWithoutPassingIt() throws {
        // Half a frame ahead once back at speed 1, so the last frame rounds past the input
        let curve = try #require(Stretch([(0, 1), (1_000, 1.001), (2_000, 1)]))
        let reader = try #require(Stretch.Reader(curve: curve, from: 3, rate: Fixtures.rate))
        // Long enough to settle back to dry
        append(noise(16_000, seed: 14), 0..<16_000, to: reader)
        reader.endInput()
        while reader.render() > 0 { reader.consume(reader.available) }
        reader.handBack()
        #expect(reader.drained)
        #expect(reader.position == 16_003)
    }

    @Test func handsBackBeforeItRendersAndOnlyOnce() throws {
        let input = noise(20_000, seed: 16)
        let curve = try #require(Stretch([(0, 1), (24_000, 1), (48_000, 1.06)]))
        let reader = try #require(Stretch.Reader(curve: curve, from: 700, rate: Fixtures.rate))
        append(input, 0..<20_000, to: reader)
        reader.handBack()
        reader.handBack()
        #expect(reader.position == 700)
        var out = Stereo([], [])
        while reader.render() > 0 {
            out.left += UnsafeBufferPointer(start: reader.channels.left, count: reader.available)
            out.right += UnsafeBufferPointer(start: reader.channels.right, count: reader.available)
            reader.consume(reader.available)
            let position = reader.position
            reader.handBack()
            try #require(reader.position == position, "handed back once")
        }
        #expect(bitEqual(out, input), "each frame once as it is")
        #expect(reader.drained && reader.position == 20_700)
    }

    @Test func endsAtOnceWithNothingAppended() throws {
        let curve = try #require(Stretch(ramp: 6_000, speed: 1.06))
        let reader = try #require(Stretch.Reader(curve: curve, from: 1_000, rate: Fixtures.rate))
        reader.endInput()
        #expect(reader.render() == 0)
        #expect(reader.inputEnded && reader.position == 1_000)
    }

    @Test func shrugsOffASampleThatIsNotFinite() throws {
        var input = noise(96_000, seed: 15)
        // In the held stretch, where every frame turns
        input.left[48_000] = .nan
        let curve = try #require(Stretch(ramp: 6_000, speed: 1.06))
        let out = try stretch(input, curve)
        let landing = Int(curve.playedFrames(48_000))
        #expect(out.left[(landing - 512)..<(landing + 512)].contains { $0.isNaN }, "read where it lands")
        // Two windows on, past every frame that read it
        let after = (landing + 4_096)..<out.left.count
        #expect(after.allSatisfy { out.left[$0].isFinite && out.right[$0].isFinite })
    }

    @Test func keepsTheStereoImage() throws {
        let mono = Fixtures.noise(frames: 48_000, seed: 10)
        let curve = try #require(Stretch(ramp: 6_000, speed: 1.06))
        let same = try stretch((mono, mono), curve)
        #expect(same.left.count == 45_453)
        #expect(same.left == same.right, "a mono song stays mono")
        let inverted = try stretch((mono, mono.map { -$0 }), curve)
        #expect(inverted.right == inverted.left.map { -$0 }, "inverted stays inverted")
        let panned = try stretch((mono, [Float](repeating: 0, count: mono.count)), curve)
        #expect(panned.right.allSatisfy { $0 == 0 }, "a silent side stays silent")
    }

    // Dry, and stretched from its first frame as an incoming song is
    @Test(arguments: [1, 0.943, 1.06])
    func startsMidSongWithoutAClick(speed: Double) throws {
        let tone = Self.midSongTone
        // Off a zero crossing, so a step out of silence would show
        let origin = 30_013
        let curve = try #require(Stretch([(0, speed), (24_000, 1.06)]))
        let out = try stretch((tone, tone), curve, from: origin, frames: 9_600).left
        // From the frame played before it took over, a step no steeper than the sine's own 0.029
        let joined = [tone[origin - 1]] + out
        #expect((zip(joined, joined.dropFirst()).map { abs($1 - $0) }.max() ?? 1) < 0.035)
        #expect((out.prefix(2_400).map(abs).max() ?? 0) > 0.45, "at its level from the start")
    }

    // Only optimised builds render with zero allocations, serialised as cases share the hook's counter
    @Test(.serialized, .enabled(if: optimised), arguments: [16_000.0, 48_000.0, 192_000.0])
    func rendersWithoutAllocating(rate: Double) throws {
        let input = noise(96_000, seed: 12)
        // Dry, stretched from a restart at the fastest speed, where it holds most, and dry again
        let curve = try #require(Stretch([(0, 1), (24_000, 1), (36_000, 1.3), (48_000, 1.3), (60_000, 1)]))
        let reader = try #require(Stretch.Reader(curve: curve, from: 0, rate: rate))
        var (fed, played, idled) = (0, 0, false)
        #expect(try allocations { _ = [Int](repeating: 1, count: 1_000) } > 0, "the count works")
        let rendering = try allocations {
            while true {
                if reader.render() > 0 {
                    played += reader.available
                    idled = idled || (played > 60_000 && reader.dry)
                    reader.consume(reader.available)
                } else if reader.inputEnded {
                    break
                } else if fed < 96_000 {
                    append(input, fed..<min(fed + 8_192, 96_000), to: reader)
                    fed += 8_192
                } else {
                    reader.endInput()
                }
            }
        }
        #expect(played == 88_800, "all of it rendered")
        #expect(idled, "dry again after")
        #expect(rendering == 0)
    }
}
