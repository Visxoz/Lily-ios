/// Automix's analyses of one file, kept between plays so a replayed song isn't decoded again for them
public struct AutomixAnalyses: Codable, Sendable, Equatable {
    /// Bump as the analysis changes, so ones kept by an older build are made afresh
    static let current = 1

    struct Tail: Codable, Equatable {
        /// Where its sound ends, in frames
        let end: Int64
        let analysis: Automix.Analysis
    }

    private(set) var version = AutomixAnalyses.current
    var intro: Automix.Analysis?
    var tail: Tail?

    /// Nil for ones an older build made
    var fresh: AutomixAnalyses? { version == Self.current ? self : nil }
}
