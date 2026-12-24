import SwiftUI

enum PanelTab: Int {
    case upNext, lyrics, related

    /// An episode never has lyrics, so the tab holds its chapters
    static func lyricsTitle(episode: Bool) -> LocalizedStringResource {
        episode ? "Chapters" : "Lyrics"
    }
}

/// Its fade ends the queue and lyrics softly over the artwork's colour
struct SidePanel: View {
    let tab: PanelTab
    /// Whether the panel's page is the one on screen.
    let isShown: Bool
    let select: (PanelTab) -> Void
    /// None beside the player, where the panel is always open.
    let close: (() -> Void)?

    static let fade = LinearGradient(
        stops: [.init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
        startPoint: .top,
        endPoint: .bottom
    )

    @Environment(AppModel.self) private var app
    /// Hidden each time the panel opens or changes tab, so the lyrics show alone
    @State private var showsLyricsOptions = false

    /// Beside the player the controls go to the foot, where a thumb reaches on an open phone, not the top middle.
    private var isBeside: Bool { close == nil }

    var body: some View {
        VStack(spacing: 0) {
            if !isBeside { tabs }
            content
            if isBeside { tabs }
        }
        .frame(maxHeight: .infinity)
        .onChange(of: isShown) { showsLyricsOptions = false }
        .onChange(of: tab) { showsLyricsOptions = false }
    }

    private var tabs: some View {
        HStack(spacing: 8) {
            // Against the outer edge, under the right thumb.
            if isBeside {
                Spacer()
                lyricsOptionsButton
            }
            PillGroup(
                titles: ["Up next", PanelTab.lyricsTitle(episode: app.player.current?.isEpisode == true), "Related"],
                selection: Binding { tab.rawValue } set: { PanelTab(rawValue: $0).map(select) }
            )
            if let close {
                Spacer()
                lyricsOptionsButton
                IconButton(icon: .close, action: close)
                    .accessibilityLabel("Close panel")
            }
        }
        .frame(height: 48)
        .padding(.leading, NowPlayingScreen.padding)
        .padding(.trailing, isBeside ? NowPlayingScreen.padding : NowPlayingScreen.padding - 8)
    }

    @ViewBuilder
    private var lyricsOptionsButton: some View {
        if tab == .lyrics { LyricsOptionsButton(shown: $showsLyricsOptions) }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .upNext:
            UpNextPanel(isShown: isShown, actionsBelow: isBeside) { close?() }
                .equatable()
        case .lyrics:
            // Only on screen, as lyrics load then and redraw many times a second
            if isShown {
                LyricsPanel(showsOptions: showsLyricsOptions) { close?() }
            } else {
                Color.clear
            }
        case .related:
            RelatedPanel(isShown: isShown) { close?() }
                .equatable()
        }
    }
}

/// Own view, so the lyrics loading redraws it alone
private struct LyricsOptionsButton: View {
    @Binding var shown: Bool

    @Environment(AppModel.self) private var app

    var body: some View {
        if case .loaded = app.player.lyrics {
            IconButton(icon: .tune, active: shown) { shown.toggle() }
                .accessibilityLabel("Lyrics options")
        }
    }
}

extension View {
    /// Closes the panel on letting go of its list pulled well past the top, the list and page share the swipe's
    /// direction so it would only bounce
    func closesPulledPastTop(_ close: @escaping () -> Void) -> some View {
        onScrollPhaseChange { old, new, context in
            let geometry = context.geometry
            if old == .interacting, new != .interacting, geometry.contentOffset.y + geometry.contentInsets.top < -60 { close() }
        }
    }
}
