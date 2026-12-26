import Accelerate
import Foundation

extension Automix {
    /// A steady beat in frames, between beats, to the first, and to the first downbeat of a bar of four should one
    /// stand out
    struct Beats: Codable, Equatable, Sendable {
        /// A tracker can answer without finding a steady beat. Remember which grid actually survived.
        enum Source: Int, Codable, Sendable {
            case onsets, music, beatThis
        }

        let period: Double
        let first: Double
        let downbeat: Double?
        var source: Source = .onsets

        /// Borrow a missing bar from the other model only if both clocks agree across the window.
        func combining(_ previous: Beats?, frames: Int) -> Beats {
            guard let previous else { return self }
            if source == previous.source, period == previous.period, first == previous.first, downbeat == nil {
                return previous
            }
            let (best, other) = source.rawValue >= previous.source.rawValue ? (self, previous) : (previous, self)
            guard best.source == .beatThis, best.downbeat == nil, other.source == .music, let bar = other.downbeat else { return best }
            let folded = Automix.fold(other.period, to: best.period)
            // Never fold a faster double-time bar grid up onto a slower bar grid (beat 1 vs 3 is ambiguous).
            guard folded <= other.period * 1.5 else { return best }
            let drift = abs(1 / best.period - 1 / folded) * Double(frames)
            let offset = (bar - best.first) / best.period
            let nearest = offset.rounded()
            guard abs(offset - nearest) + drift <= maxDrift else { return best }
            let phase = nearest.truncatingRemainder(dividingBy: barBeats)
            return Beats(period: best.period, first: best.first, downbeat: best.first + (phase < 0 ? phase + barBeats : phase) * best.period, source: best.source)
        }
    }

    static func needsRhythm(_ grid: Beats?) -> Bool {
        grid?.source != .beatThis || grid?.downbeat == nil
    }

    /// What a blend is planned on, from one item's frames
    struct Analysis: Codable, Equatable, Sendable {
        let frames: Int
        var beats: Beats?
        /// Bass is a good share of it, for trading
        let bass: Bool
        /// Where it is sung and its tonal evidence, nil unknown
        var voice: Voice?
        var tone: Tone?
        var cues: MusicCues?
        var energy: Data?
        /// The level the envelope is relative to, before playback normalisation.
        var loudDB: Float?
        /// Frames the item fades out over, from an end `fadedDB` under its loud level back to where its level last
        /// held or last swelled, 0 for an ending that stops or holds a softer level to the end
        let outro: Double
        /// Frames before the item first sounds near the loudest of its first `shortIntroSeconds`, so a build later than
        /// an unsynced blend runs is not waited for
        let build: Double
        /// Its last second comes near its loud level
        fileprivate let endsLoud: Bool

        /// Cap on saved frame counts so scaling across sample rates can't overflow Int
        fileprivate static let maxFrames = 100_000_000
        static let empty = Analysis(frames: 0, beats: nil, bass: false, voice: nil, tone: nil, outro: 0, build: 0, endsLoud: false)

        /// Frame counts and positions scaled by `ratio`, for matching an item at another sample rate
        func scaled(by ratio: Double) -> Analysis {
            let scaledFrames = Int(min(max((Double(frames) * ratio).rounded(), 0), Double(Self.maxFrames)))
            let limit = Double(scaledFrames)
            let scaledBeats = beats.map { b in
                Beats(period: b.period * ratio, first: b.first * ratio, downbeat: b.downbeat.map { $0 * ratio }, source: b.source)
            }
            let scaledVoice: Voice? = voice.map {
                if case .sung(let first, let last) = $0 {
                    .sung(first: min(max(first * ratio, 0), limit), last: min(max(last * ratio, 0), limit))
                } else {
                    .unsung
                }
            }
            return Analysis(
                frames: scaledFrames, beats: scaledBeats, bass: bass, voice: scaledVoice,
                tone: tone, cues: cues, energy: scaledFrames > 0 ? energy : nil, loudDB: scaledFrames > 0 ? loudDB : nil,
                outro: min(max(outro * ratio, 0), limit), build: min(max(build * ratio, 0), limit), endsLoud: endsLoud
            )
        }

        private static func fadeOut(_ level: [Float], loud: Float, hop: Int) -> Double {
            guard let end = level.last, end <= loud - fadedDB else { return 0 }
            let second = hopsPerSecond
            let count = level.count / second
            guard count >= heldSeconds else { return 0 }
            // Each second's peak, the last first
            let peaks = (0..<count).map { vDSP.maximum(level[(level.count - ($0 + 1) * second)..<(level.count - $0 * second)]) }
            let hiss = loud - hissDB
            func held(_ from: Int) -> Bool {
                let window = peaks[from..<(from + heldSeconds)]
                let (low, high) = window.reduce((Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)) {
                    (min($0.0, $1), max($0.1, $1))
                }
                return high >= hiss && high - low <= Float(heldSeconds - 1) * fadeDBPerSecond
            }
            var seconds = (0...(peaks.count - heldSeconds)).first(where: held) ?? peaks.count - 1
            // A fade falls on to its end, so it starts after any second quieter than a later one by `swellDB`
            var loudest = -Float.greatestFiniteMagnitude
            for (j, peak) in peaks.prefix(seconds).enumerated() {
                if peak < loudest - swellDB {
                    seconds = j
                    break
                }
                loudest = max(loudest, peak)
            }
            while seconds > 0, peaks[seconds] - peaks[0] < Float(seconds) * fadeDBPerSecond {
                seconds -= 1
            }
            return Double(seconds * second * hop)
        }

        /// An echo out over the last whole beats, up to `echoBeats`, and the beat, in frames, only for an item that
        /// ends hard, with no fade-out and its last second near loud
        func echo(longest: Double, rate: Double) -> (length: Double, beat: Double)? {
            guard outro == 0, endsLoud, let beats, Automix.sanePeriod(rate: rate).contains(beats.period) else { return nil }
            let end = Double(frames)
            let target = min(echoBeats * beats.period, longest)
            let k = max(((end - target - beats.first) / beats.period).rounded(.up), 0)
            let length = end - beats.first - k * beats.period
            // At least the dry first beat and one repeat, shorter cuts off with no echo
            return length >= 2 * beats.period && length <= longest ? (length, beats.period) : nil
        }

        /// How much of its end lies `fadedDB` or more under its loud level, in frames
        var fadedEnd: Double { quietEdge(below: -Double(fadedDB)) }
    }
}

extension Automix.Analysis {
    private static let maxCells = 120

    var hasEnergy: Bool { energy != nil }

    var energyInterval: Double {
        guard let energy, !energy.isEmpty else { return 0 }
        return Double(frames) / Double(energy.count)
    }

    private static let silenceDB = 20 * log10(Crossfade.silence)

    /// Sample the existing half-second smoothing every quarter second. All positions stay relative to the window.
    private static func envelope(_ level: [Float], loud: Float) -> (cells: Data, loudDB: Float)? {
        guard !level.isEmpty, loud.isFinite, loud > silenceDB else { return nil }
        let width = Automix.hopsPerSecond / 4
        let count = min(maxCells, (level.count + width - 1) / width)
        var cells = Data(capacity: count)
        for i in 0..<count {
            let centre = (2 * i + 1) * level.count / (2 * count)
            let delta = level[centre] - loud
            guard delta.isFinite else { return nil }
            cells.append(UInt8(min(max((delta + 100) * 2, 0), Float(UInt8.max)).rounded()))
        }
        return (cells, loud)
    }

    /// From the smoothed loudness at each hop in dB, summed up small enough to keep
    init(frames: Int, hop: Int, level: [Float], beats: Automix.Beats?, bass: Bool, voice: Automix.Voice?, tone: Automix.Tone?) {
        // The level's 90th percentile, the item at its loud, not a peak
        let loud = Self.loudLevel(level)
        let envelope = Self.envelope(level, loud: loud)
        let introLimit = min(level.count, Int(Automix.shortIntroSeconds) * Automix.hopsPerSecond)
        // Under a hop there is no level at all
        let introPeak = level.isEmpty ? 0 : vDSP.maximum(level.prefix(introLimit))
        let quiet = introPeak - Automix.quietDB
        self.init(
            frames: frames, beats: beats, bass: bass, voice: voice, tone: tone, energy: envelope?.cells, loudDB: envelope?.loudDB,
            outro: Self.fadeOut(level, loud: loud, hop: hop),
            build: level.firstIndex { $0 >= quiet }.map { Double($0 * hop) } ?? Double(frames),
            endsLoud: level[max(level.count - Automix.hopsPerSecond, 0)...].contains { $0 >= loud - Automix.hardDB }
        )
    }

    /// 3-way quickselect, finding the percentile in linear time even on flat silent stretches
    private static func loudLevel(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let target = values.count * 9 / 10
        var a = values
        var (low, high) = (0, a.count - 1)
        while low < high {
            let pivot = a[(low + high) >> 1]
            var (lt, i, gt) = (low, low, high)
            while i <= gt {
                let v = a[i]
                if v < pivot {
                    a.swapAt(lt, i)
                    lt += 1
                    i += 1
                } else if v > pivot {
                    a.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }
            if target < lt {
                high = lt - 1
            } else if target > gt {
                low = gt + 1
            } else {
                return pivot
            }
        }
        return a[low]
    }

    /// Kept on disk, so corrupt frame counts or non-finite spans are rejected before planning can trap
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let frames = try values.decode(Int.self, forKey: .frames)
        let beats = try values.decodeIfPresent(Automix.Beats.self, forKey: .beats)
        let bass = try values.decode(Bool.self, forKey: .bass)
        let voice = try values.decodeIfPresent(Automix.Voice.self, forKey: .voice)
        let tone = try values.decodeIfPresent(Automix.Tone.self, forKey: .tone)
        let cues = try values.decodeIfPresent(MusicCues.self, forKey: .cues)
        let energy = try values.decodeIfPresent(Data.self, forKey: .energy)
        let loudDB = try values.decodeIfPresent(Float.self, forKey: .loudDB)
        if let energy, frames <= 0 || !(1...Self.maxCells).contains(energy.count) {
            throw DecodingError.dataCorruptedError(forKey: .energy, in: values, debugDescription: "Energy envelope")
        }
        let outro = try values.decode(Double.self, forKey: .outro)
        let build = try values.decode(Double.self, forKey: .build)
        let endsLoud = try values.decode(Bool.self, forKey: .endsLoud)
        let validVoice: Bool = switch voice {
        case nil, .unsung: true
        case .sung(let first, let last): first.isFinite && last.isFinite && first >= 0 && last >= first
        }
        guard (0...Self.maxFrames).contains(frames), outro.isFinite, outro >= 0, build.isFinite, build >= 0, validVoice else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Analysis"))
        }
        self.init(
            frames: frames, beats: beats, bass: bass, voice: voice, tone: tone, cues: cues, energy: energy,
            loudDB: energy == nil ? nil : loudDB.flatMap { (-120...24).contains($0) ? $0 : nil },
            outro: outro, build: build, endsLoud: endsLoud
        )
    }
}

extension Automix.Beats {
    /// From any `beat`, counted back to its first at or past 0, and any `downbeat` on it, to its first bar's
    init(period: Double, beat: Double, downbeat: Double?, source: Source = .onsets) {
        let (_, first) = Automix.firstBeat((period, beat))
        let bar = downbeat.flatMap { Int(exactly: (($0 - first) / period).rounded()) }
        self.init(period: period, first: first, downbeat: bar.map { first + Double(($0 % 4 + 4) % 4) * period }, source: source)
    }

    /// Kept on disk, so one with a period no clock counts is dropped rather than hang `fold` or trap
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let period = try values.decode(Double.self, forKey: .period)
        let first = try values.decode(Double.self, forKey: .first)
        let downbeat = try values.decodeIfPresent(Double.self, forKey: .downbeat)
        let bound = Double(Automix.Analysis.maxFrames)
        guard period > 0, period <= bound, first >= 0, first <= bound,
              downbeat.map({ $0.isFinite && $0 >= 0 && $0 <= bound }) ?? true
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Beats"))
        }
        self.init(period: period, first: first, downbeat: downbeat, source: try values.decodeIfPresent(Source.self, forKey: .source) ?? .onsets)
    }
}
