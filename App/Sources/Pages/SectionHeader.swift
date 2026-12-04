import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// Library's playlists
    @Entry var importsPlaylists = false
}

struct SectionHeader: View {
    let title: String
    let more: Route?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.importsPlaylists) private var importsPlaylists

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            // YouTube's English titles are keys, one with no entry shows as it is
            Text(String(localized: String.LocalizationValue(title)))
                .scaledFont(24, weight: .heavy)
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            if importsPlaylists {
                ImportPlaylistButton()
            }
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
