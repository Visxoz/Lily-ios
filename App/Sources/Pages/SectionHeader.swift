import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// Library's playlists
    @Entry var importsPlaylists = false
    /// The Library list a section of Library shows
    @Entry var sortedList: LibraryList?
}

struct SectionHeader: View {
    let title: String
    let more: Route?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.importsPlaylists) private var importsPlaylists
    @Environment(\.sortedList) private var sortedList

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
            if let sortedList {
                SortMenu(list: sortedList, whole: more == nil) { IconLabel(icon: .sort) }
                    // Level with the pills, whose words sit on the title's baseline about 5 pt under their middle
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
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

/// A Library list's orders, the one chosen ticked and kept in Settings, none where only one applies
struct SortMenu<Label: View>: View {
    let list: LibraryList
    let whole: Bool
    @ViewBuilder let label: Label

    @Environment(AppModel.self) private var app

    var body: some View {
        let sort = app.librarySorts[list, default: .added]
        let sorts = list.sorts(whole: whole, chosen: sort)
        if sorts.count > 1 {
            Menu {
                Picker(selection: Binding { sort } set: { app.settings.value.librarySorts[list] = $0 }) {
                    ForEach(sorts, id: \.self) { Text($0.name).tag($0) }
                } label: {
                    Text("Sort by")
                }
            } label: {
                label
            }
            .accessibilityLabel("Sort by")
            .accessibilityValue(sort.name)
        }
    }
}
