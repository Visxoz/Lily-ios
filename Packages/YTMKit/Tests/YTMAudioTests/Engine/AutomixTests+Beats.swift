import Foundation
import Testing
@testable import YTMAudio

/// Shared 20 s clicks-over-bass fixture reused by both tempo and chunked-metering tests
private let clicksOverBass = mixed([clicks(124, from: 0.13, for: 20), bass(55, 20, 0.3)])
private let clicksOverBassWhole = analysed(clicksOverBass)

extension AutomixTests {
    @Test func findsTheTempoAndPhaseOfClicks() throws {
        for bpm in [92.0, 120, 128, 174] {
            let beats = try #require(analysed(clicks(bpm, from: 0.13, for: 20)).beats)
            let found = tempo(beats)
            // Clicks at 174 are as much 87 in half time
            let heard = found < bpm * 0.75 ? bpm / 2 : bpm
            #expect(abs(found - heard) / heard < 0.002, "\(bpm): found \(found)")
            // On a click, which in half time may be either of a pair
            #expect(offGrid(seconds(beats.first), 0.13, 60 / bpm) < 0.003, "\(bpm): \(beats)")
        }
    }

    @Test func hearsNoBeatInNoiseOrSilence() {
        #expect(analysed(noise(20) { _ in 1 }).beats == nil, "noise")
        let silence = analysed(stereo(20) { _ in 0 })
        #expect(silence.beats == nil, "silence")
        #expect(!silence.bass, "silence carries no bass")
        // Six beats, so only the length check rejects it
        #expect(analysed(clicks(120, from: 0, for: 3)).beats == nil, "too short")
    }

    @Test func hearsNoBeatInAHeldBassNote() {
        for hz: Float in [35, 55, 110] {
            #expect(analysed(bass(hz, 20, 0.5)).beats == nil, "\(hz) Hz")
        }
        // A sawtooth's energy, and a fifth's over its root, ripple once a waveform, regular as a beat
        for hz: Float in [30, 41.2, 55] {
            let fifth = mixed([saw(hz, 20, 0.4), saw(hz * 1.5, 20, 0.3)])
            for samples in [saw(hz, 20, 0.5), fifth] {
                #expect(analysed(samples).beats == nil, "\(hz) Hz")
            }
        }
    }

    @Test func hearsClicksOverAHeldBassNote() throws {
        let beats = try #require(clicksOverBassWhole.beats)
        let found = tempo(beats)
        #expect(abs(found - 124) < 0.25, "found \(found)")
        #expect(offGrid(seconds(beats.first), 0.13, 60 / 124.0) < 0.006, "\(beats)")
    }

    @Test func measuresInPiecesAndShortOfAllMeasuredAsInOne() throws {
        let samples = clicksOverBass
        let whole = clicksOverBassWhole
        let beats = try #require(whole.beats)
        // Hops split across pieces, and 2 s past the end measured but left out, as a track's tail is
        let more = samples + noise(2) { _ in 0.5 }
        for other in [analysed(samples, piece: 1_001), analysed(more, piece: 1_001, frames: whole.frames)] {
            #expect(other.frames == whole.frames && other.bass == whole.bass)
            #expect(other.beats.map { [$0.period, $0.first, $0.downbeat ?? -1] } == [beats.period, beats.first, beats.downbeat ?? -1])
        }
    }

    @Test func hearsAKickOverABassLine() throws {
        // A sine bass at some tempos cancels every other kick's thump, leaving a pulse at half the tempo, under the
        // range sought, so it is tried at 124 alone
        let line = saw(41.2, 20, 0.25)
        var basses: [(Double, [Float])] = [90.0, 120, 126, 135, 174].map { ($0, line) }
        basses.append((124, bass(41, 20, 0.3)))
        let hiss = noise(20) { _ in 0.2 }
        for (bpm, low) in basses {
            let beats = try #require(analysed(mixed([kicks(bpm, 20) { _ in 0.6 }, low, hiss])).beats)
            let found = Automix.fold(tempo(beats), to: bpm)
            #expect(abs(found - bpm) / bpm < 0.002, "\(bpm): \(beats)")
        }
    }

    @Test func hearsABeatThatComesInLateOrStops() throws {
        // Kicks in for the intro's last 5 s, and out for the tail's last 10
        let fullKicks = kicks(124, 20) { _ in 0.6 }
        let fullBed = mixed([saw(41.2, 20, 0.25), noise(20) { _ in 0.2 }])
        let cases: [(Double, Range<Double>)] = [(12, 7..<12), (20, 0..<10)]
        for (length, kicking) in cases {
            let count = Int(length * Fixtures.rate) * 2
            let kickSlice = count == fullKicks.count ? fullKicks : Array(fullKicks.prefix(count))
            let bedSlice = count == fullBed.count ? fullBed : Array(fullBed.prefix(count))
            let samples = mixed([gated(kickSlice, kicking), bedSlice])
            let beats = try #require(analysed(samples).beats)
            #expect(abs(tempo(beats) - 124) < 0.25, "\(beats)")
            // On the kicks, where they play
            let middle = (kicking.lowerBound + kicking.upperBound) / 2
            let k = ((middle - seconds(beats.first)) / seconds(beats.period)).rounded()
            let at = seconds(beats.first + k * beats.period)
            #expect(offGrid(at, 0.13, 60 / 124.0) < 0.012, "\(beats)")
        }
    }

    @Test func hearsTheBeatPastAQuietStretch() throws {
        // The whole mix 40 dB down for a second, as at a stop before a chorus
        let samples = shaped(mixed([kicks(124, 20) { _ in 0.6 }, bass(41, 20, 0.15)])) { (8.0..<9.0).contains($0) ? 0.01 : 1 }
        let beats = try #require(analysed(samples).beats)
        #expect(abs(tempo(beats) - 124) < 0.25, "\(beats)")
        #expect(offGrid(seconds(beats.first), 0.13, 60 / 124.0) < 0.012, "\(beats)")
    }

    @Test func hearsSnaresOverALoudBass() {
        // No kick, a loud bass, snares on two and four and faint hats on the eighths, only the highs show the snares
        let samples = mixed([saw(41.2, 20, 0.5), taps(150, 2, 20) { $0 % 8 == 2 || $0 % 8 == 6 ? 0.6 : 0.15 }])
        let beats = analysed(samples).beats
        #expect(onTheBeat(beats, 150), "\(String(describing: beats))")
    }

    @Test func findsTheBeatUnderAThreeThreeTwoRhythm() {
        // Kicks on eighths 0, 3 and 6 of each bar repeat a beat and a half apart more than a beat, with faint hats on
        // every beat
        let samples = mixed([
            kicks(330, 20) { [0, 3, 6].contains($0 % 8) ? 0.6 : 0 }, taps(165, 1, 20) { _ in 0.05 }, noise(20) { _ in 0.02 },
        ])
        let beats = analysed(samples).beats
        #expect(onTheBeat(beats, 165), "\(String(describing: beats))")
    }

    @Test func hearsASwungBeat() {
        // Kicks on the beat, hats on it and two thirds of the way to the next
        let samples = mixed([kicks(100, 20) { _ in 0.6 }, taps(100, 3, 20) { $0 % 3 == 1 ? 0 : 0.2 }])
        let beats = analysed(samples).beats
        #expect(onTheBeat(beats, 100), "\(String(describing: beats))")
    }

    @Test func neverTakesTwoThirdsOfABeatUnderTripletHats() {
        // Kicks on one and three, snares on two and four, hats on every third, as a beat and a half's grid has them
        // too
        for bpm in [100.0, 110, 120] {
            let samples = mixed([
                kicks(bpm, 20) { $0 % 2 == 0 ? 0.6 : 0 }, taps(bpm, 1, 20) { $0 % 2 == 1 ? 0.4 : 0 }, taps(bpm, 3, 20) { _ in 0.3 },
            ])
            let beats = analysed(samples).beats
            #expect(beats == nil || onTheBeat(beats, bpm), "\(bpm): \(String(describing: beats))")
        }
    }

    @Test func hearsAHouseBeatUnderLoudOpenHats() {
        // Kicks on the beat, out for 4 s, and open hats off it, carrying nearly as much onset, but none of the bass
        for bpm in [120.0, 124, 128] {
            let kick = kicks(bpm, 20) { _ in 0.6 }
            let samples = mixed([gated(kick, 0..<8), gated(kick, 12..<20), taps(bpm, 2, 20) { $0 % 2 == 1 ? 0.3 : 0 }])
            let beats = analysed(samples).beats
            #expect(onTheBeat(beats, bpm), "\(bpm): \(String(describing: beats))")
        }
    }

    @Test func leavesABeatWhoseOffBeatsMatchIt() {
        // Either could be the beat
        #expect(analysed(clicks(220, from: 0.13, for: 20)).beats == nil)
    }

    @Test func leavesABeatThatMovesAtAnEnd() {
        // Onto the off-beats for the last 4 s, as where one item is cut into another, while in the middle it is a
        // breakdown
        let on = clicks(124, from: 0.13, for: 20)
        let off = clicks(124, from: 0.13 + 30 / 124, for: 20)
        for (start, end) in [(0.0, 4.0), (16.0, 20.0)] {
            let samples = mixed([gated(on, 0..<start), gated(off, start..<end), gated(on, end..<20)])
            #expect(analysed(samples).beats == nil, "\(start) s")
        }
    }

    @Test func keepsTheBeatThroughABreakdownOffIt() throws {
        // 4 s of offbeat clicks alone in place of the beat
        let on = clicks(124, from: 0.13, for: 20)
        let off = clicks(124, from: 0.13 + 30 / 124, for: 20)
        let samples = mixed([gated(on, 0..<8), gated(off, 8..<12), gated(on, 12..<20)])
        let beats = try #require(analysed(samples).beats)
        #expect(offGrid(seconds(beats.first), 0.13, 60 / 124.0) < 0.003, "\(beats)")
    }

    @Test func findsTheDownbeatOfAnAccentedBar() throws {
        let beat = 60 / 124.0
        for phase in 0..<4 {
            let beats = try #require(analysed(accented(124, 20, phase)).beats)
            let downbeat = try #require(beats.downbeat, "bars")
            #expect(offGrid(seconds(downbeat), 0.13 + Double(phase) * beat, 4 * beat) < 0.012, "\(phase): \(beats)")
        }
        // Even beats have no bars
        let even = mixed([kicks(124, 20) { _ in 0.6 }, noise(20) { _ in 0.05 }])
        for samples in [even, clicks(124, from: 0.13, for: 20)] {
            let beats = try #require(analysed(samples).beats)
            #expect(beats.downbeat == nil, "\(beats)")
        }
    }

    @Test func meterBatchingMatchesIrregularChunking() {
        let rate = Fixtures.rate
        let signal = Fixtures.signal(frames: 48_000)
        var whole = Automix.Meter(rate: rate, frames: signal.count)
        signal.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { whole.add(mono: base, count: buffer.count) }
        }
        var chunked = Automix.Meter(rate: rate, frames: signal.count)
        let sizes = [17, 53, 120, 257, 1_024, 5_000, 31, 4_096, 89]
        var cursor = 0
        var step = 0
        signal.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while cursor < buffer.count {
                let count = min(sizes[step % sizes.count], buffer.count - cursor)
                chunked.add(mono: base + cursor, count: count)
                cursor += count
                step += 1
            }
        }
        let a = whole.analysis(frames: signal.count, seed: nil, voice: nil, tone: nil)
        let b = chunked.analysis(frames: signal.count, seed: nil, voice: nil, tone: nil)
        #expect(a == b, "chunked and single-shot metering must match identically")
        #expect(whole.energy(frames: signal.count)?.cells == chunked.energy(frames: signal.count)?.cells)
    }
}
