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

/// One picker and reverse toggle shared by Library's and lists' menus
private struct SortOrderMenu<Label: View>: View {
    let sorts: [LibrarySort]
    let selection: LibrarySort
    let reversed: Bool
    let usesDefaultLabel: Bool
    let onSelect: (LibrarySort) -> Void
    let onReverse: (Bool) -> Void
    @ViewBuilder let label: Label

    var body: some View {
        let current = title(for: selection)
        Menu {
            Picker(selection: Binding { selection } set: { if $0 != selection { onSelect($0) } }) {
                ForEach(sorts, id: \.self) { Text(title(for: $0)).tag($0) }
            } label: {
                Text("Sort by")
            }
            Toggle("Reverse order", isOn: Binding { reversed } set: { onReverse($0) })
        } label: {
            label
        }
        .accessibilityLabel("Sort by")
        .accessibilityValue(reversed ? String(localized: "\(current), reversed") : current)
    }

    private func title(for sort: LibrarySort) -> String {
        usesDefaultLabel ? sort.listName : sort.name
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
            if whole {
                SortOrderMenu(
                    sorts: sorts,
                    selection: sort,
                    reversed: app.libraryReversed.contains(list),
                    usesDefaultLabel: false,
                    onSelect: select,
                    onReverse: { flipped in
                        if flipped {
                            app.settings.value.libraryReversed.insert(list)
                        } else {
                            app.settings.value.libraryReversed.remove(list)
                        }
                    }
                ) {
                    label
                }
            } else {
                ChoiceMenu(
                    label: "Sort by", choices: sorts.map { ($0, "\($0.name)") },
                    selection: Binding { sort } set: { if $0 != sort { select($0) } }
                ) { _ in label }
            }
        }
    }

    /// A new order starts unreversed, both in one settings write
    private func select(_ next: LibrarySort) {
        var updated = app.settings.value
        updated.librarySorts[list] = next
        updated.libraryReversed.remove(list)
        app.settings.value = updated
    }
}

/// A list's order, kept in Settings by its ID, a new order starts unreversed
struct ListSortMenu: View {
    let id: String
    let sort: ListSort?
    var sorts: [LibrarySort] = LibrarySort.listSorts
    var usesDefaultLabel = true

    @Environment(AppModel.self) private var app

    var body: some View {
        let shown = sort?.clamped(to: sorts)
        let by = shown?.by ?? .added
        SortOrderMenu(
            sorts: sorts,
            selection: by,
            reversed: shown?.reversed == true,
            usesDefaultLabel: usesDefaultLabel,
            onSelect: { app.settings.value.setListSort(id, by: $0, reversed: false) },
            onReverse: { app.settings.value.setListSort(id, by: by, reversed: $0) }
        ) {
            Image(icon: .sort)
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
