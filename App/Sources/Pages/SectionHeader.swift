import SwiftUI
import YTMCore

struct SectionHeader: View {
    let title: String
    let more: Route?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    /// English title is Home's key, translated only when shown
    private static let speedDial = YTMusic.homeShelves.first { $0.layout == .speedDial }?.title

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title == Self.speedDial ? String(localized: "Speed dial") : title)
                .scaledFont(24, weight: .heavy)
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            if let more {
                PillButton(title: "More", small: true) { app.open(more) }
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .frame(minHeight: Metrics.titleHeight, alignment: .bottom)
    }
}
