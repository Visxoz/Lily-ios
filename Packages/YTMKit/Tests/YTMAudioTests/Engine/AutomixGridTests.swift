import Foundation
import Testing
@testable import YTMAudio

/// A fixed sweep of synthetic pairs through the planner. Every plan keeps the safety rules and enough of them still
/// mix, so a later change can neither break a rule nor quietly turn Automix cautious again
struct AutomixGridTests {
    /// SplitMix64 from a fixed seed, so the sweep is the same on every run
    private struct Dice {
        var state: UInt64 = 0x5EED_A070_0817

        mutating func roll() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func pick<T>(_ options: T...) -> T {
            options[Int(roll() % UInt64(options.count))]
        }

        /// Anywhere in `range`, so no beat sits on a round number where two sample rates could round apart
        mutating func within(_ range: ClosedRange<Double>) -> Double {
            range.lowerBound + (range.upperBound - range.lowerBound) * Double(roll() >> 11) / Double(1 << 53)
        }
    }

    /// One pair planned at one sample rate, as the engine asks for it
    private struct Planned {
        let tail: Automix.Analysis
        let intro: Automix.Analysis
        let rate: Double
        let room: Int
        let voices: Automix.Voices
        let mix: Automix.Mix

        /// From windows at 48 kHz, with `room` seconds of the outgoing still to play
        init(_ tail: Automix.Analysis, _ intro: Automix.Analysis, room: Double, rate: Double) {
            self.rate = rate
            self.tail = tail.scaled(by: rate / Fixtures.rate)
            self.intro = intro.scaled(by: rate / Fixtures.rate)
            self.room = Int((room * rate).rounded())
            voices = Automix.Voices(
                Sung(), tail: self.tail, intro: self.intro, tailEnd: Double(self.tail.frames) / rate, introStart: 0, rate: rate
            )
            mix = Automix.plan(tail: self.tail, intro: self.intro, rate: rate, room: self.room, voices: voices)
        }

        /// The style by name, `stretched` for a blend through two decks, so one added later is a kind of its own
        var kind: String { mix.decks == nil ? String(String(describing: mix.style).prefix { $0 != "(" }) : "stretched" }

        /// How far apart the two tempi are once folded, as a ratio less 1, nil without a beat on both sides
        var gap: Double? {
            guard let out = tail.beats?.period, let next = intro.beats?.period else { return nil }
            let folded = Automix.fold(next, to: out)
            return max(out / folded, folded / out) - 1
        }

        /// On one beat clock, as only a pair with no beat on one side blends without one
        var synced: Bool { kind == "stretched" || (kind == "blend" && gap != nil) }

        /// On the outgoing's beat: on one clock, dropped on the one or echoed out
        var onBeat: Bool { synced || kind == "drop" || kind == "echo" }

        /// Both windows whole, with `seconds` of the outgoing or more still to play
        func roomy(_ seconds: Double) -> Bool {
            Double(room) >= seconds * rate && Double(min(tail.frames, intro.frames)) >= Automix.tailSeconds * rate
        }
    }

    /// A window of `seconds` at `bpm`, `down(t)` dB under its loud level `t` seconds in. The dice choose its grid of
    /// bars, beats or neither, its phrase marks and bass, how much of its singing was read and whether its level was
    private static func window(
        _ dice: inout Dice, bpm: Double, seconds: Double, fade: Double = 0, build: Double = 0, words: [Range<Double>],
        hard: Bool = false, down: (Double) -> Double
    ) throws -> Automix.Analysis {
        let (beat, bar) = (dice.pick(true, true, true, true, false), dice.within(0...(240 / bpm)))
        var window = try AutomixLandingTests().window(
            bpm: beat ? bpm : nil, bar: bar, barred: dice.pick(true, true, true, false), fade: fade, build: build, words: words,
            phrases: dice.pick([], [], [0.47 * seconds, 0.73 * seconds]), bass: dice.pick(true, false), seconds: seconds
        )
        if hard {
            // Only its saved form can say a window stops at its loud level
            let saved = String(decoding: try JSONEncoder().encode(window), as: UTF8.self)
            let loud = saved.replacingOccurrences(of: #""endsLoud":false"#, with: #""endsLoud":true"#)
            window = try JSONDecoder().decode(Automix.Analysis.self, from: Data(loud.utf8))
        }
        // Its singing read in full, as a first and last word alone, or not yet
        let scan = dice.pick(2, 2, 2, 1, 0)
        if scan < 2 { window.cues = nil }
        if scan < 1 { window.voice = nil }
        if dice.pick(true, true, true, true, false) {
            window.energy = Data((0..<120).map { UInt8(200 - 2 * down((Double($0) + 0.5) * seconds / 120)) })
            window.loudDB = dice.pick(-10, -16)
        }
        return window
    }

    /// The next pair off the dice, at 48 kHz, with the seconds of the outgoing still to play and what it is
    private static func pair(_ dice: inout Dice) throws -> (tail: Automix.Analysis, intro: Automix.Analysis, room: Double, label: String) {
        let bpm = dice.within(60...180)
        // Alike, close, apart, either side of the 30% reach, and in half or double time alone or with a gap on top
        let ratio = dice.pick(1, 1.004, 1.03, 1.08, 1.15, 1.24, 1.295, 1.305, 1.4, 2, 2.2, 2.55, 2.7)
        let next = dice.pick(true, false) ? bpm * ratio : bpm / ratio
        let (out, into) = (dice.pick(30.0, 30, 30, 30, 16, 9), dice.pick(30.0, 30, 30, 30, 14, 7))
        // A fade-out, else an ending that stops hard, holds 12 dB down or rings out, and a quiet build
        let (fade, soft) = (min(dice.pick(0, 0, 0, 5, 9, 14), out - 1), dice.pick(0, 6, 0.5))
        let build = min(dice.pick(0, 0, 0, 4, 9), into - 1)
        // Sung to the end, an unsung tail or no word, then a sung opening, a later first word or none
        let unsung = dice.pick(nil, 0, 0.7, 1.4, 2.5, 6, 12).flatMap { $0 < out - 1 ? $0 : nil }
        let first = dice.pick(nil, 0, 0.6, 1.4, 2, 5, 10).flatMap { $0 < into - 1 ? $0 : nil }
        var tail = try window(
            &dice, bpm: bpm, seconds: out, fade: fade, words: unsung.map { [max(out - $0 - 8, 0)..<(out - $0)] } ?? [], hard: fade + soft == 0
        ) { fade > 0 ? 40 * max($0 - out + fade, 0) / fade : $0 < out - soft ? 0 : 12 }
        var intro = try window(&dice, bpm: next, seconds: into, build: build, words: first.map { [$0..<min($0 + 4, into)] } ?? []) {
            $0 < build ? 15 : 0
        }
        // Keys unknown, agreeing a step round the wheel, apart or detuned
        if let key = dice.pick(nil, nil, keyTone(7), keyTone(1), keyTone(0, cents: 45)) {
            (tail.tone, intro.tone) = (keyTone(0), key)
        }
        let room = dice.pick(0.4, 2, 5, 9, 16, 30, 30)
        let label = "\(bpm) into \(next) BPM, \(out) into \(into) s, fade \(fade), soft \(soft), build \(build), "
            + "unsung \(unsung ?? -1), first \(first ?? -1), room \(room)"
        return (tail, intro, room, label)
    }

    /// Every pair planned at 48 kHz and again at 44.1 kHz, once for all the tests
    private static let sweep = Result {
        var dice = Dice()
        return try (0..<5_000).map { _ in
            let pair = try pair(&dice)
            return (
                label: pair.label, native: Planned(pair.tail, pair.intro, room: pair.room, rate: Fixtures.rate),
                resampled: Planned(pair.tail, pair.intro, room: pair.room, rate: 44_100)
            )
        }
    }

    /// The safety rules `plan` breaks, none for a sound one
    private static func broken(_ plan: Planned) -> [String] {
        let (tail, intro, rate, mix, voices) = (plan.tail, plan.intro, plan.rate, plan.mix, plan.voices)
        let (end, start, frames) = (Double(tail.frames), Double(mix.start), Double(mix.frames))
        // The song frames each deck plays through the blend, and what of the outgoing is left unplayed after it
        let out = mix.decks?.outgoing.songFrames(frames) ?? frames
        let into = mix.decks?.incoming.songFrames(frames) ?? frames
        let left = end - start - out
        var broken: [String] = []
        func check(_ holds: Bool, _ rule: String) {
            if !holds { broken.append(rule) }
        }
        check(mix.frames > 0 && mix.start >= max(tail.frames - plan.room, 0), "starts inside the room and the tail")
        check(out.rounded() <= Double(plan.room) && left > -1, "ends by the outgoing's end")
        check(into.rounded() <= Double(intro.frames), "stays inside the intro")
        // Under 20 s of tail or 12 s of intro is short
        check(end >= 20 * rate || out <= end / 2 + 1, "takes at most half a short tail")
        check(Double(intro.frames) >= 12 * rate || into <= Double(intro.frames) / 2 + 1, "takes at most half a short intro")
        // Only unsung music is left unplayed, or under a bar of an ending whose singing is unknown
        check(left <= (voices.quietTail ?? tail.beats.map { 4 * $0.period } ?? 0) + 1, "gives up nothing sung")
        // But for the 10 ms join of a song sung to its very end and one sung from its start
        let join = mix.frames <= Int(PlaybackEngine.fadeInSeconds * rate) + 1
        let apart = voices.singing.map { !$0.clash(start: start, frames: frames, decks: mix.decks) } ?? voices.apart(
            tail: end, frames: frames, out: { mix.decks?.outgoing.playedFrames($0 - start) ?? $0 - start },
            into: { mix.decks?.incoming.playedFrames($0) ?? $0 }, rate: rate
        )
        check(apart || join, "keeps the two voices apart")
        check(!voices.pickup || voices.quietTail != nil || frames < rate, "keeps a sung opening off an ending that may be sung")
        switch mix.style {
        case .drop(let at, let rise):
            let landing = start + Double(at)
            check(0 <= rise && rise <= at && at < mix.frames, "a drop rises, then lands inside the blend")
            check(tail.beats.map { offGrid(landing, $0.first, $0.period) <= 1.5 } ?? false, "a drop lands on the outgoing's beat")
            check(end - landing <= voices.quietTail ?? .infinity, "a drop lands past the last word")
        case .echo(let beat):
            check(beat > 0 && mix.frames >= 2 * beat && frames <= voices.quietTail ?? .infinity, "an echo repeats no word")
        case .blend(let trade?):
            check(trade.at >= 0 && trade.length > 0 && trade.at + trade.length <= mix.frames, "trades the bass inside the blend")
        default:
            break
        }
        guard let decks = mix.decks else { return broken }
        // Each deck's speed over a frame at nine points, the outgoing's then the incoming's
        let points = (0...8).map { Double($0) * (frames - 1) / 8 }
        let speeds = [decks.outgoing, decks.incoming].flatMap { deck in points.map { deck.songFrames($0 + 1) - deck.songFrames($0) } }
        check(speeds.allSatisfy { $0 > 0.7 - 1e-6 && $0 < 1.3 + 1e-6 }, "stretches within 30%")
        check(abs(speeds[0] - 1) < 1e-3 && abs(speeds[17] - 1) < 1e-6, "takes the outgoing and leaves the incoming at their own speed")
        let heard = Automix.harmony(out: tail.tone?.key, next: intro.tone?.key)
        let found = Automix.synced(tail: tail, intro: intro, rate: rate, room: plan.room, voices: voices, heard: heard)
        guard let found, let clock = found.stretched?.clock, let grid = tail.beats, let next = intro.beats else {
            return broken + ["stretches only on one beat clock"]
        }
        let gap = abs(60 * rate / clock.outPeriod - 60 * rate / clock.inPeriod)
        check(gap <= 2.5 * (clock.rampTo - clock.rampFrom) + 1e-6, "ramps at most 10 BPM a bar")
        // Both beats meet at the blend's end within a millisecond, both bars where it landed on one
        let barred = found.landing != .beat
        func off(_ frame: Double, _ beats: Automix.Beats) -> Double {
            offGrid(frame, (barred ? beats.downbeat : nil) ?? beats.first, (barred ? Automix.barBeats : 1) * beats.period)
        }
        check(max(off(start + out, grid), off(into, next)) <= rate / 1_000, "lands both songs on the beat")
        return broken
    }

    /// The same style, and the same seconds within a tenth of a millisecond, some four frames
    private static func alike(_ a: Planned, _ b: Planned) -> Bool {
        func seconds(_ plan: Planned) -> [Double] {
            var frames = [plan.mix.start, plan.mix.frames]
            if case .drop(let at, let rise) = plan.mix.style { frames += [at, rise] }
            return frames.map { Double($0) / plan.rate }
        }
        return a.kind == b.kind && zip(seconds(a), seconds(b)).allSatisfy { abs($0 - $1) <= 1e-4 }
    }

    /// The share, in percent, of the 48 kHz plans among `those` that `pass`, out of a hundred or more
    private static func share(of those: (Planned) -> Bool, _ pass: (Planned) -> Bool) throws -> Double {
        let among = try sweep.get().map(\.native).filter(those)
        try #require(among.count >= 100, "the sweep holds too few such pairs")
        return 100 * Double(among.count(where: pass)) / Double(among.count)
    }

    @Test func keepsEverySafetyRule() throws {
        var failures: [String: (plans: Int, first: String)] = [:]
        for (index, pair) in try Self.sweep.get().enumerated() {
            for plan in [pair.native, pair.resampled] {
                for rule in Self.broken(plan) {
                    failures[rule, default: (0, "pair \(index), \(pair.label), at \(plan.rate) Hz: \(plan.mix)")].plans += 1
                }
            }
        }
        let report = failures.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.plans) plans, first \($0.value.first)" }
        #expect(failures.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test func plansTheSameAtEitherSampleRate() throws {
        let moved = try Self.sweep.get().enumerated().filter { !Self.alike($0.element.native, $0.element.resampled) }
        let report = moved.prefix(3).map { "pair \($0.offset), \($0.element.label): \($0.element.native.mix) against \($0.element.resampled.mix)" }
        #expect(moved.isEmpty, "\(moved.count) pairs, \(report.joined(separator: "\n"))")
    }

    @Test func reachesEveryStyle() throws {
        let kinds = Set(try Self.sweep.get().map(\.native.kind))
        #expect(kinds.isSuperset(of: ["stretched", "blend", "sweep", "echo", "drop", "fade"]), "\(kinds)")
    }

    @Test func syncsMostPairsWithinReach() throws {
        // Both windows whole with 16 s or more to play. The merged wave 1 planner syncs 57% of those within 30% once
        // folded, and 35% of those a fifth or more apart
        let near = try Self.share(of: { $0.roomy(16) && ($0.gap ?? 1) <= 0.3 }, \.synced)
        let far = try Self.share(of: { $0.roomy(16) && (0.2...0.3).contains($0.gap ?? 1) }, \.synced)
        #expect(near >= 47, "\(near)% synced")
        #expect(far >= 25, "\(far)% synced a fifth or more apart")
    }

    @Test func landsOnTheBeatWhereTheOutgoingKeepsOne() throws {
        // 74% of them on the merged wave 1 planner, and 84% of those whose incoming keeps none
        let landed = try Self.share(of: { $0.tail.beats != nil }, \.onBeat)
        let alone = try Self.share(of: { $0.tail.beats != nil && $0.intro.beats == nil }, \.onBeat)
        #expect(landed >= 64, "\(landed)% on the beat")
        #expect(alone >= 73, "\(alone)% dropped or echoed on the beat")
    }

    @Test func rarelyHandsOverInUnderASecond() throws {
        // Both windows whole with 5 s or more to play. The merged wave 1 planner cuts 12% of them that short, and none
        // where no opening is sung and 2 s of the ending is unsung, or its singing unknown
        let cut = try Self.share(of: { $0.roomy(5) }) { Double($0.mix.frames) < $0.rate }
        let needless = try Self.share(of: { $0.roomy(5) && !$0.voices.pickup && ($0.voices.quietTail ?? .infinity) >= 2 * $0.rate }) {
            Double($0.mix.frames) < $0.rate
        }
        #expect(cut <= 22, "\(cut)% under a second")
        #expect(needless <= 5, "\(needless)% under a second with no voice in the way")
    }
}
