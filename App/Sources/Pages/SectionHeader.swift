import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// Library's playlists
    @Entry var importsPlaylists = false
    /// The Library list a section of Library shows
    @Entry var sortedList: LibraryList?
    /// How cards of a Library list are drawn, nil off Library
    @Entry var libraryLayout: LibraryLayout?
    /// Explore's new albums or videos
    @Entry var filtersReleases = false
}

struct SectionHeader: View {
    let title: String
    let more: Route?
    /// The whole list of a preview cut short on the phone, its section still whole for sorting
    var seeAll: Route?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.importsPlaylists) private var importsPlaylists
    @Environment(\.sortedList) private var sortedList
    @Environment(\.filtersReleases) private var filtersReleases
    @Environment(\.downloadsSection) private var downloadsSection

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
            Group {
                if importsPlaylists {
                    FolderMenu()
                    NewPlaylistButton()
                }
                if let sortedList {
                    SortMenu(list: sortedList, whole: more == nil) { IconLabel(icon: .sort) }
                }
                if filtersReleases {
                    ReleasesMenu { IconLabel(icon: .filter) }
                }
            }
            // Level with the pills, whose words sit on the title's baseline about 5 pt under their middle
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            if downloadsSection == .failed {
                PillButton(title: "Retry all", small: true) { app.player.downloads.retryFailed() }
            }
            if let more = more ?? seeAll {
                PillButton(title: "More", small: true) { app.open(more) }
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .frame(minHeight: Metrics.titleHeight, alignment: .bottom)
    }
}

extension YTMCore.Section {
    /// Albums or videos, as Explore's new releases are, or none left by Your artists
    var holdsReleases: Bool {
        switch self {
        case .tracks: true
        case .cards(let shelf): shelf.cards.first.map { $0.kind == .album } ?? true
        }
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
            ChoiceMenu(
                label: "Sort by", choices: sorts.map { ($0, "\($0.name)") },
                selection: Binding { sort } set: { app.settings.value.librarySorts[list] = $0 }
            ) { _ in label }
        }
    }
}

private let releasesChoices: [(NewReleases, LocalizedStringResource)] = NewReleases.allCases.map { ($0, "\($0.name)") }

/// Whose new releases show, kept in Settings
struct ReleasesMenu<Label: View>: View {
    @ViewBuilder let label: Label

    @Environment(AppModel.self) private var app

    var body: some View {
        ChoiceMenu(
            label: "Releases from", choices: releasesChoices,
            selection: Binding { app.newReleases } set: { app.settings.value.newReleases = $0 }
        ) { _ in label }
    }
}
