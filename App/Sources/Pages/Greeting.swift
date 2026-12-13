import SwiftUI

struct Greeting: View {
    private static let dateFormat = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)

    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Redraws on each return, so a night away doesn't leave yesterday's
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let now = Date.now
        VStack(alignment: .leading, spacing: 2) {
            Text(now, format: Self.dateFormat)
                .headerLabel(theme.textSecondary)
            // Across just the words, as the Text is only as wide as them
            Text(plain: Self.greeting(hour: Calendar.current.component(.hour, from: now)))
                .pageTitle(32)
                .foregroundStyle(theme.greetingGradient)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, Metrics.pagePadding)
        // Clear of the account button over it, which an iPad's rail holds instead
        .padding(.trailing, TabBar.isRail(sizeClass) ? 0 : AccountButton.inlineEdge + 8)
        // Grows down with larger text, not up under the clock
        .frame(minHeight: Metrics.greetingHeight, alignment: .bottomLeading)
    }

    private static func greeting(hour: Int) -> LocalizedStringResource {
        switch hour {
        case 4..<12: "Good morning"
        case 12..<18: "Good afternoon"
        case 18..<23: "Good evening"
        default: "Good night"
        }
    }
}
