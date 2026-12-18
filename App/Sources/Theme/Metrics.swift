import CoreGraphics

/// Sized for a 6.3" portrait screen, wider ones like iPhone Duo's inner display fit more columns rather than larger cards
nonisolated enum Metrics {
    /// A 393 pt screen can't spare the desktop's 24 on both sides.
    static let pagePadding: CGFloat = 16
    /// Space under a page's last row, clear of the tab bar's edge.
    static let pageBottom: CGFloat = 24

    static let rowHeight: CGFloat = 56
    static let rowPadding: CGFloat = 8
    static let rowSpacing: CGFloat = 12
    static let rowArt: CGFloat = 40
    static let rowNumber: CGFloat = 24
    static let rowMore: CGFloat = 28
    static let rowDuration: CGFloat = 44

    static let titleHeight: CGFloat = 68
    static let greetingHeight: CGFloat = 60
    static let columnsHeight: CGFloat = 44

    // On a phone there is no hover background, so the artwork takes the card's whole width and the gap spaces them.
    /// The desktop's 188 would fit a single grid column on a phone.
    static let cardWidth: CGFloat = 156
    static let cardGap: CGFloat = 12
    static let cardArtRadius: CGFloat = 6
    /// Three a row on most phones, four on the widest
    static let compactCardWidth: CGFloat = 88

    static let chipMinWidth: CGFloat = 150
    static let chipHeight: CGFloat = 96
    static let chipGap: CGFloat = 12

    /// Larger in an iPad's wide window, whose half of the screen would dwarf the phone's
    @MainActor
    static func headerArt(wide: Bool) -> CGFloat { wide && Fold.isPad ? 384 : 256 }
    static let bannerHeight: CGFloat = 340
    static let actionsHeight: CGFloat = 80
    /// The top result's cover and card height, `ImagePipeline.cardEdge` at 3x so it shares the cards' decode.
    static let topResultEdge: CGFloat = 128

    static let tintHeight: CGFloat = 520
    /// How far the header scrolls away before its title shows in the bar.
    static let stickyTitleAfter: CGFloat = 300

    static func cardColumns(width: CGFloat, compact: Bool = false) -> (count: Int, cell: CGFloat) {
        columns(width: width, minimum: compact ? compactCardWidth : cardWidth, gap: cardGap)
    }

    static func chipColumns(width: CGFloat) -> (count: Int, cell: CGFloat) {
        columns(width: width, minimum: chipMinWidth, gap: chipGap)
    }

    private static func columns(width: CGFloat, minimum: CGFloat, gap: CGFloat) -> (count: Int, cell: CGFloat) {
        let count = max(1, Int(((width + gap) / (minimum + gap)).rounded(.down)))
        return (count, max(0, (width - CGFloat(count - 1) * gap) / CGFloat(count)))
    }
}
