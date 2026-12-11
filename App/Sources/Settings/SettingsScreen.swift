import SwiftUI

struct SettingsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsTabs(selection: $tab)
                    switch tab {
                    case 0: PlaybackSettings()
                    case 1: SoundSettings()
                    case 2: DownloadSettings()
                    case 3: AppearanceSettings()
                    default: AccountSettings()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background(theme.menu)
            .navigationTitle("Settings")
            .navigationDestination(for: SettingsPage.self) { page in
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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
            }
        }
        // Else the bar title keeps its old colour
        .preferredColorScheme(theme.colorScheme)
    }
}

/// One row, scrolling sideways where the titles do not fit
private struct SettingsTabs: View {
    @Binding var selection: Int
    @Environment(\.theme) private var theme
    @Namespace private var underline
    @State private var hidden = Hidden()

    private static let titles: [LocalizedStringResource] = ["Playback", "Sound", "Downloads", "Appearance", "Account"]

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
                tab(index, spread: spread).id(index)
            }
        }
    }

    /// Each layout has its own underline, as ViewThatFits builds both
    private func tab(_ index: Int, spread: Bool) -> some View {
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
                    if active {
                        Capsule().fill(theme.accent).frame(height: 3)
                            .matchedGeometryEffect(id: spread, in: underline)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

enum SettingsPage: Hashable {
    case equaliser
    case headphones
    case blockedArtists
    case hiddenFromSpeedDial
    case playerButtons
    case contentRegion
    case selfTest
    case discord
}
