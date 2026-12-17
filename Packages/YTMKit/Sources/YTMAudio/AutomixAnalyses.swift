/// Automix's analyses of one file, kept between plays so a replayed song isn't decoded again for them
public struct AutomixAnalyses: Codable, Sendable, Equatable {
    static let current = 9

    enum Window: String, Codable, Sendable {
        case intro, tail
    }

    struct Tail: Codable, Equatable, Sendable {
        /// Where its sound ends, in frames
        let end: Int64
        let analysis: Automix.Analysis

        init(end: Int64, analysis: Automix.Analysis) {
            self.end = end
            self.analysis = analysis
        }

        /// Drops bad or huge saved frame positions before planning can read them
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let end = try values.decode(Int64.self, forKey: .end)
            let analysis = try values.decode(Automix.Analysis.self, forKey: .analysis)
            guard end >= 0, end <= 1_000_000_000_000 else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Tail"))
            }
            self.end = end
            self.analysis = analysis
        }
    }

    private(set) var version = AutomixAnalyses.current
    var intro: Automix.Analysis?
    var tail: Tail?
    /// A successful prediction can still find no steady beat.
    private var modelled: Set<Window>?

    subscript(window: Window) -> Automix.Analysis? {
        window == .intro ? intro : tail?.analysis
    }

    func predicted(_ window: Window) -> Bool {
        modelled?.contains(window) == true
    }

    mutating func mark(_ window: Window, modelled: Bool) {
        if modelled {
            var windows = self.modelled ?? []
            windows.insert(window)
            self.modelled = windows
        } else {
            self.modelled?.remove(window)
            if self.modelled?.isEmpty == true { self.modelled = nil }
        }
    }

    mutating func discard(_ window: Window) {
        switch window {
        case .intro: intro = nil
        case .tail: tail = nil
        }
        mark(window, modelled: false)
    }

    var compatible: AutomixAnalyses? {
        guard (6...Self.current).contains(version) else { return nil }
        var result = self
        if result.modelled?.isEmpty == true { result.modelled = nil }
        if let tail, tail.end <= 0 || tail.end < Int64(tail.analysis.frames) {
            result.discard(.tail)
        }
        if version == Self.current { return result }
        func migrate(_ analysis: Automix.Analysis) -> Automix.Analysis {
            var result = analysis
            if version == 8 {
                // Queued scans could save phrases without asking for rhythm. Retry ambiguous grids once.
                if analysis.cues?.detail == .phrases, analysis.beats?.source != .music, Automix.needsRhythm(analysis.beats) {
                    result.cues?.detail = .instruments
                }
                return result
            }
            // Earlier CPU scans didn't record whether uncertain vocals were checked.
            if let cues = analysis.cues, cues.detail > .singing { return analysis }
            if version == 7 {
                if case .sung = result.voice { result.cues?.detail = .provisional }
            } else {
                result.cues = nil
                result.voice = nil
            }
            return result
        }
        result.version = Self.current
        result.intro = intro.map(migrate)
        result.tail = result.tail.map { Tail(end: $0.end, analysis: migrate($0.analysis)) }
        return result
    }

    /// A richer music scan and a better beat grid can arrive on separate plays.
    package func merged(with older: AutomixAnalyses) -> AutomixAnalyses {
        guard let newer = compatible else { return older.compatible ?? self }
        guard let older = older.compatible else { return newer }
        if newer == older { return newer }
        var combined = newer
        func merge(_ window: Window, _ new: Automix.Analysis?, _ old: Automix.Analysis) -> Automix.Analysis {
            let hadBeat = older.predicted(window)
            guard let new else {
                combined.mark(window, modelled: hadBeat)
                return old
            }
            guard new.frames == old.frames else { return new }
            if hadBeat { combined.mark(window, modelled: true) }
            if new == old { return new }
            var best = old
            if !best.hasEnergy || (best.loudDB == nil && new.loudDB != nil) {
                (best.energy, best.loudDB) = (new.energy, new.loudDB)
            }
            if best.tone == nil, let tone = new.tone { best.tone = tone }
            best.update(beats: new.beats, voice: new.voice, cues: new.cues)
            return best
        }
        if let intro = older.intro {
            combined.intro = merge(.intro, newer.intro, intro)
        }
        // A different measured end throws out the old grid, even if Beat This! made it
        if let tail = older.tail, newer.tail == nil || newer.tail?.end == tail.end {
            combined.tail = Tail(end: tail.end, analysis: merge(.tail, newer.tail?.analysis, tail.analysis))
        }
        return combined
    }
}

extension Automix.Analysis {
    /// Keep the best beat and vocal evidence independently, even while one model is still running.
    mutating func update(beats: Automix.Beats?, voice: Automix.Voice?, cues: MusicCues?) {
        if let cues, cues.detail >= (self.cues?.detail ?? .provisional) {
            self.cues = cues
            self.voice = voice
        } else if self.cues == nil, let voice {
            self.voice = voice
        }
        if let beats { self.beats = beats.combining(self.beats, frames: frames) }
    }
}
