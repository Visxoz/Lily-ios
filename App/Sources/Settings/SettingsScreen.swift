import SwiftUI

struct SettingsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var tab = 0
    @State private var path: [SettingsPage] = []
    @State private var query = ""
    @State private var searching = false
    @State private var focus: SettingFocus?
    @State private var searchIndex = SettingsSearchIndex()

    var body: some View {
        let blankQuery = query.allSatisfy(\.isWhitespace)
        let indexing = searching || !blankQuery
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if blankQuery {
                        SettingsTabs(selection: $tab)
                        Self.tabContent(tab)
                    } else {
                        SettingsSearchResults(query: query, index: searchIndex, choose: choose)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background {
                if indexing { SettingsIndexer(index: searchIndex) }
            }
            .scrollsToSettingFocus(onPage: false)
            .scrollDismissesKeyboard(.immediately)
            .background(theme.menu)
            .navigationTitle("Settings")
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always))
            .navigationDestination(for: SettingsPage.self) { Self.pageContent($0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
            }
        }
        .environment(\.settingFocus, focus)
        // A new search or going back ends the last pick's scroll
        .onChange(of: query) { if !query.isEmpty { focus = nil } }
        .onChange(of: path) { if path.isEmpty { focus = nil } }
        // Drop the cached index once search closes so idle Settings keeps nothing extra
        .onChange(of: indexing) { if !indexing { searchIndex.reset() } }
        // Else the bar title keeps its old colour
        .preferredColorScheme(theme.colorScheme)
    }

    @ViewBuilder static func tabContent(_ tab: Int) -> some View {
        switch tab {
        case 0: PlaybackSettings()
        case 1: SoundSettings()
        case 2: DownloadSettings()
        case 3: AppearanceSettings()
        default: AccountSettings()
        }
    }

    @ViewBuilder static func pageContent(_ page: SettingsPage) -> some View {
        switch page {
        case .equaliser: EqualiserScreen()
        case .headphones: HeadphoneScreen()
        case .blockedArtists: BlockedArtistsScreen()
        case .hiddenFromSpeedDial: HiddenFromSpeedDialScreen()
        case .playerButtons: PlayerButtonsScreen()
        case .contentRegion: RegionScreen()
        case .selfTest: SelfTestScreen()
        case .discord: DiscordScreen()
        }
    }

    private func choose(_ entry: SettingEntry) {
        query = ""
        searching = false
        switch entry.place.target {
        case .tab(let index):
            tab = index
            focus = SettingFocus(title: entry.title, onPage: false)
        case .page(let page):
            path = [page]
            focus = SettingFocus(title: entry.title, onPage: true)
        }
    }
}

/// One row, scrolling sideways where the titles do not fit
struct SettingsTabs: View {
    @Binding var selection: Int
    @Environment(\.theme) private var theme
    @State private var hidden = Hidden()

    static let titles: [LocalizedStringResource] = ["Playback", "Sound", "Downloads", "Appearance", "Account"]

    /// Titles lying past each edge of the scrolling row
    private struct Hidden: Equatable {
        var before = false
        var after = false
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(spread: true)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) { row(spread: false) }
                    .scrollIndicators(.hidden)
                    // Fades an edge with titles past it, the arrow gets a clear strip
                    .mask {
                        HStack(spacing: 0) {
                            fade(from: hidden.before ? .clear : .black, to: .black)
                            Color.black
                            fade(from: .black, to: hidden.after ? .clear : .black)
                            (hidden.after ? Color.clear : .black).frame(width: 16)
                        }
                    }
                    .onScrollGeometryChange(for: Hidden.self) {
                        Hidden(before: $0.contentOffset.x > 1, after: $0.contentOffset.x + $0.containerSize.width < $0.contentSize.width - 1)
                    } action: {
                        hidden = $1
                    }
                    .overlay(alignment: .trailing) {
                        if hidden.after { IconView(icon: .chevron, size: 16, colour: theme.textSecondary).allowsHitTesting(false) }
                    }
                    .onChange(of: selection, initial: true) { withAnimation(Theme.fast) { proxy.scrollTo(selection, anchor: .center) } }
            }
        }
        .background(alignment: .bottom) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
        .animation(Theme.fast, value: selection)
        .animation(Theme.fast, value: hidden)
    }

    private func fade(from: Color, to: Color) -> some View {
        LinearGradient(colors: [from, to], startPoint: .leading, endPoint: .trailing).frame(width: 24)
    }

    private func row(spread: Bool) -> some View {
        HStack(spacing: spread ? 0 : 24) {
            ForEach(Self.titles.indices, id: \.self) { index in
                if spread, index > 0 { Spacer(minLength: 12) }
                tab(index).id(index)
            }
        }
    }

    private func tab(_ index: Int) -> some View {
        let active = selection == index
        return Button {
            selection = index
        } label: {
            // One weight for both states, so the row never shifts.
            Text(plain: Self.titles[index])
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(active ? theme.text : theme.textSecondary)
                .fixedSize()
                .frame(height: 44)
                .overlay(alignment: .bottom) {
                    // Appears in place, a slide across far tabs crosses every title between
                    if active { Capsule().fill(theme.accent).frame(height: 3).transition(.identity) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

nonisolated enum SettingsPage: Hashable {
    case equaliser
    case headphones
    case blockedArtists
    case hiddenFromSpeedDial
    case playerButtons
    case contentRegion
    case selfTest
    case discord
}
