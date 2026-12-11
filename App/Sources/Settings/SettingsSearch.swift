import SwiftUI
import YTMCore

/// Where a row lives, set only on the hidden copy of Settings that search reads its rows from
nonisolated struct SettingPlace: Equatable, Sendable {
    let target: SettingTarget
    let name: String
}

nonisolated enum SettingTarget: Hashable, Sendable {
    case tab(Int)
    case page(SettingsPage)
}

/// A row as search finds it, declared by `SettingRow` itself
nonisolated struct SettingEntry: Equatable, Sendable {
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

/// Settings matching a search, read from the screens' own rows, so rows hidden for this user stay out
struct SettingsSearchResults: View {
    let query: String
    let choose: @MainActor (SettingEntry) -> Void

    @Environment(\.theme) private var theme
    @State private var index: [IndexedSetting] = []
    /// Nil until the index arrives and is searched, so no "No results" flashes before it
    @State private var found: [SettingEntry]?

    private nonisolated struct SearchKey: Equatable {
        let query: String
        let index: [IndexedSetting]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let found {
                if found.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                ForEach(found.indices, id: \.self) { row(found[$0]) }
            }
        }
        .background { SettingsIndexer(index: $index) }
        .task(id: SearchKey(query: query, index: index)) { await search(query, in: index) }
    }

    /// Off the main actor, as reading a query in another script in Latin is slow
    private func search(_ text: String, in rows: [IndexedSetting]) async {
        guard !rows.isEmpty else { return }
        let matches: [SettingEntry] = await offMain {
            guard let typed = RowQuery(text) else { return [] }
            return rows.filter { typed.matches($0.key) }.map(\.entry)
        }
        if !Task.isCancelled { found = matches }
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
private nonisolated struct IndexedSetting: Equatable, Sendable {
    let entry: SettingEntry
    let key: String
}

/// The hidden copy of Settings the index is read from, so the rows shown match what each screen would show now.
/// Takes no query, so typing doesn't rebuild it
private struct SettingsIndexer: View {
    @Binding var index: [IndexedSetting]

    /// Pages of settings only: the others list your data, or run tests or network loads on opening
    private static let pages: [SettingsPage] = [.equaliser, .playerButtons, .discord]

    var body: some View {
        ZStack {
            ForEach(SettingsTabs.titles.indices, id: \.self) { tab in
                SettingsScreen.tabContent(tab)
                    .environment(\.settingPlace, SettingPlace(target: .tab(tab), name: String(localized: SettingsTabs.titles[tab])))
            }
            // Named by its own SettingScreen
            ForEach(Self.pages, id: \.self) { page in
                SettingsScreen.pageContent(page)
                    .environment(\.settingPlace, SettingPlace(target: .page(page), name: ""))
            }
        }
        .backgroundPreferenceValue(SettingIndex.self) { found in
            Color.clear.task(id: found) { await read(found) }
        }
        .frame(width: 0, height: 0)
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Off the main actor, as reading other scripts in Latin is slow
    private func read(_ found: [SettingEntry]) async {
        guard !found.elementsEqual(index.lazy.map(\.entry)) else { return }
        let worked = await offMain {
            found.map { IndexedSetting(entry: $0, key: RowQuery.key([$0.title, $0.keywords].compactMap(\.self).joined(separator: "\n"))) }
        }
        if !Task.isCancelled { index = worked }
    }
}

extension View {
    /// Scrolls to the row search picked once this screen holds it: Settings itself for a tab, or a pushed page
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
