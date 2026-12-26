import Foundation

/// By the phone's calendar as the play began
public struct ReplayMonth: Codable, Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int

    public static func < (a: Self, b: Self) -> Bool {
        (a.year, a.month) < (b.year, b.month)
    }
}

// Apart, so the memberwise init stays
extension ReplayMonth {
    public init(_ date: Date, calendar: Calendar) {
        self.init(calendar.dateComponents([.year, .month], from: date))
    }

    init(_ parts: DateComponents) {
        self.init(year: parts.year ?? 0, month: parts.month ?? 1)
    }
}

public enum ReplayPeriod: Hashable, Sendable {
    case month(ReplayMonth)
    case year(Int)
    case allTime
    case days(ReplayDays)

    /// Whole months only, as a range of days goes by its days
    func contains(_ month: ReplayMonth) -> Bool {
        switch self {
        case .month(let only): month == only
        case .year(let year): month.year == year
        case .allTime: true
        case .days: false
        }
    }
}
