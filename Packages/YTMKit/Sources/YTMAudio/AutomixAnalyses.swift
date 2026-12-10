/// Automix's analyses of one file, kept between plays so a replayed song isn't decoded again for them
public struct AutomixAnalyses: Codable, Sendable, Equatable {
    /// Bump as the analysis changes, so ones kept by an older build are made afresh
    static let current = 5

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

        /// Rejects negative or overflow-prone persisted frame positions before planning reads them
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
    /// Those the beat model answered for, so ones made without it are made afresh once it is installed, optional so
    /// older files still read
    private var modelled: Set<Window>?

    mutating func mark(_ window: Window, modelled: Bool) {
        var windows = self.modelled ?? []
        if modelled { windows.insert(window) } else { windows.remove(window) }
        self.modelled = windows
    }

    /// Nil for ones an older build made, and while `modelling` without those the beat model did not answer for
    func fresh(modelling: Bool) -> AutomixAnalyses? {
        guard version == Self.current else { return nil }
        var fresh = self
        if modelling, modelled?.contains(.intro) != true { fresh.intro = nil }
        if modelling, modelled?.contains(.tail) != true { fresh.tail = nil }
        return fresh
    }

    /// Fills missing or unmodelled windows from `older`, so a beat-modelled window is never downgraded
    package func merged(with older: AutomixAnalyses) -> AutomixAnalyses {
        guard version == Self.current else { return older.version == Self.current ? older : self }
        guard older.version == Self.current else { return self }
        var combined = self
        let olderModelled = { (window: Window) in older.modelled?.contains(window) == true }
        let keepOlder = { (window: Window) in olderModelled(window) && combined.modelled?.contains(window) != true }
        if let intro = older.intro, combined.intro == nil || keepOlder(.intro) {
            combined.intro = intro
            combined.mark(.intro, modelled: olderModelled(.intro))
        }
        if let tail = older.tail, combined.tail == nil || keepOlder(.tail) {
            combined.tail = tail
            combined.mark(.tail, modelled: olderModelled(.tail))
        }
        return combined
    }
}
