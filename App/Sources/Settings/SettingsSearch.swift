import Observation
import SwiftUI
import YTMCore

/// Where a row lives, set only on the hidden copy of Settings that search reads its rows from
nonisolated struct SettingPlace: Hashable, Sendable {
    let target: SettingTarget
    let name: String
}

nonisolated enum SettingTarget: Hashable, Sendable {
    case tab(Int)
    case page(SettingsPage)
}

/// A row as search finds it, declared by `SettingRow` itself
nonisolated struct SettingEntry: Hashable, Sendable {
    let title: String
    let keywords: String?
    let place: SettingPlace
}

/// The row search picked, scrolled to by whichever screen holds it
nonisolated struct SettingFocus: Equatable, Sendable {
    let title: String
    let onPage: Bool
}

nonisolated struct SettingIndex: PreferenceKey {
    static let defaultValue: [SettingEntry] = []

    static func reduce(value: inout [SettingEntry], nextValue: () -> [SettingEntry]) {
        value += nextValue()
    }
}

extension EnvironmentValues {
    @Entry var settingPlace: SettingPlace?
    @Entry var settingFocus: SettingFocus?
}

/// Holds indexed rows while search is open, kept off `SettingsScreen`'s body so indexing never redraws it
@Observable final class SettingsSearchIndex {
    private(set) var rows: [IndexedSetting] = []
    /// Bumped when `rows` changes, so search tasks compare one integer instead of the whole list
    private(set) var version = 0

    @ObservationIgnored private var entries: [SettingEntry] = []
    @ObservationIgnored private var keyCache: [SettingEntry: String] = [:]

    /// Off the main actor, as reading other scripts in Latin is slow
    func update(_ found: [SettingEntry]) async {
        guard found != entries else { return }
        let cached = keyCache
        let worked: (rows: [IndexedSetting], cache: [SettingEntry: String]) = await offMain {
            var nextCache = cached
            let rows = found.map { entry in
                let key: String
                if let existing = nextCache[entry] {
                    key = existing
                } else {
                    let text = entry.keywords.map { "\(entry.title)\n\($0)" } ?? entry.title
                    key = RowQuery.key(text)
                    nextCache[entry] = key
                }
                return IndexedSetting(entry: entry, key: key)
            }
            return (rows, nextCache)
        }
        guard !Task.isCancelled else { return }
        entries = found
        keyCache = worked.cache
        rows = worked.rows
        version &+= 1
    }

    func reset() {
        rows = []
        entries = []
        keyCache = [:]
        version &+= 1
    }
}

/// Settings matching a search, read from the screens' own rows, so rows hidden for this user stay out
struct SettingsSearchResults: View {
    let query: String
    let index: SettingsSearchIndex
    let choose: @MainActor (SettingEntry) -> Void

    @Environment(\.theme) private var theme
    /// Used only for non-ASCII queries, where converting to Latin runs off the main actor
    @State private var asyncFound: [SettingEntry]?

    private nonisolated struct SearchKey: Equatable {
        let query: String
        let version: Int
    }

    var body: some View {
        let isASCII = query.unicodeScalars.allSatisfy(\.isASCII)
        let found: [SettingEntry]? =
            if index.rows.isEmpty {
                nil
            } else if isASCII {
                Self.filter(query, in: index.rows)
            } else {
                asyncFound
            }
        VStack(alignment: .leading, spacing: 0) {
            if let found {
                if found.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                ForEach(found.indices, id: \.self) { row(found[$0]) }
            }
        }
        .task(id: isASCII ? nil : SearchKey(query: query, version: index.version)) {
            guard !isASCII else { return }
            await search(query, in: index.rows)
        }
    }

    /// Off the main actor, as reading a query in another script in Latin is slow
    private func search(_ text: String, in rows: [IndexedSetting]) async {
        guard !rows.isEmpty else { return }
        let matches = await offMain { Self.filter(text, in: rows) }
        if !Task.isCancelled { asyncFound = matches }
    }

    private nonisolated static func filter(_ text: String, in rows: [IndexedSetting]) -> [SettingEntry] {
        guard let typed = RowQuery(text) else { return [] }
        return rows.filter { typed.matches($0.key) }.map(\.entry)
    }

    private func row(_ entry: SettingEntry) -> some View {
        Button {
            choose(entry)
        } label: {
            HStack(spacing: 12) {
                Text(entry.title)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(entry.place.name)
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A row and what a search is matched against
nonisolated struct IndexedSetting: Equatable, Sendable {
    let entry: SettingEntry
    let key: String
}

/// The hidden copy of Settings the index is read from, so the rows shown match what each screen would show now.
/// Takes no query, so typing doesn't rebuild it
struct SettingsIndexer: View {
    let index: SettingsSearchIndex

    /// Pages of settings only, the others list your data, or run tests or network loads on opening
    private static let pages: [SettingsPage] = [.equaliser, .playerButtons, .discord]
    private static let tabPlaces: [SettingPlace] = SettingsTabs.titles.indices.map {
        SettingPlace(target: .tab($0), name: String(localized: SettingsTabs.titles[$0]))
    }

    var body: some View {
        ZStack {
            ForEach(Self.tabPlaces.indices, id: \.self) { tab in
                SettingsScreen.tabContent(tab)
                    .environment(\.settingPlace, Self.tabPlaces[tab])
            }
            // Named by its own SettingScreen
            ForEach(Self.pages, id: \.self) { page in
                SettingsScreen.pageContent(page)
                    .environment(\.settingPlace, SettingPlace(target: .page(page), name: ""))
            }
        }
        .backgroundPreferenceValue(SettingIndex.self) { found in
            Color.clear.task(id: found) { await index.update(found) }
        }
        .frame(width: 0, height: 0)
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Scrolls to the row search picked once this screen holds it, Settings itself for a tab, or a pushed page
    func scrollsToSettingFocus(onPage: Bool) -> some View {
        modifier(SettingFocusScroll(onPage: onPage))
    }
}

private struct SettingFocusScroll: ViewModifier {
    let onPage: Bool

    @Environment(\.settingFocus) private var focus

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.onChange(of: focus, initial: true) {
                guard let focus, focus.onPage == onPage else { return }
                // A turn later, once the tab or page it is on is laid out
                Task { withAnimation(Theme.fast) { proxy.scrollTo(focus.title, anchor: .center) } }
            }
        }
    }
}
