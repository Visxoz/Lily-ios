/// Automix's analyses of one file, kept between plays so a replayed song isn't decoded again for them
public struct AutomixAnalyses: Codable, Sendable, Equatable {
    /// Bump as the analysis changes, so ones kept by an older build are made afresh
    static let current = 1

    enum Window: String, Codable, Sendable {
        case intro, tail
    }

    struct Tail: Codable, Equatable {
        /// Where its sound ends, in frames
        let end: Int64
        let analysis: Automix.Analysis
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
}
