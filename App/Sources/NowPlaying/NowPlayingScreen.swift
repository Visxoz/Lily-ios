import SwiftUI
import YTMCore
import YTMPlayback

/// The two pages scroll natively, so a swipe follows the finger and can't be lost to the zoom's own close. iPhone
/// Duo's inner display has room for both at once; stood half open, the artwork or lyrics take the upright half.
struct NowPlayingScreen: View {
    static let padding: CGFloat = 24

    private enum Page: Hashable {
        case artwork, panel
    }

    private enum Layout {
        case pager, sideBySide, stand
    }

    private nonisolated struct Shape: Equatable {
        var isWide = false
        var isStood = false
        /// Until measured, a regular width may yet turn out side by side or stood.
        var measured = false
    }

    private nonisolated struct PagerScroll: Equatable {
        var paging = false
        var artworkGone = false
    }

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var page: Page? = .artwork
    @State private var tab = PanelTab.upNext
    @State private var shape = Shape()
    /// Off the artwork page, and when the artwork page has wholly scrolled away so its clocks rest
    @State private var pagerScroll = PagerScroll()

    var body: some View {
        VStack(spacing: 0) {
            if let track = app.player.current {
                if #available(iOS 27.1, *), layout == .stand {
                    stand(track)
                } else if #available(iOS 27.1, *), layout == .sideBySide {
                    NowPlayingTopBar(track: track, open: select)
                    sideBySide(track)
                } else {
                    NowPlayingTopBar(track: track, overClip: tallMotionShown, open: show)
                    pager(track)
                }
            } else if app.player.isLoadingJamSong {
                NowPlayingTopBar(track: nil, open: show)
                ProgressView()
                    .accessibilityLabel("Loading")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if app.player.jam != nil {
                JamSheet()
            }
        }
        .padding(.bottom, 8)
        // Nothing here is typed into, and a search left behind would still hold the keyboard's room
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onGeometryChange(for: Shape.self) { proxy in
            Shape(isWide: proxy.size.width > proxy.size.height, isStood: Fold.isStood(proxy), measured: true)
        } action: { shape = $0 }
        // Each layout starts at the artwork, stood a tab left on lyrics would open them
        .onChange(of: layout) {
            page = .artwork
            // A pager gone mid-swipe never says it stopped.
            pagerScroll = PagerScroll()
            if $1 == .stand { tab = .upNext }
        }
        // The clip is dark or bright whatever the look, so the bar and status bar over it are light, as in Apple Music.
        .modifier(NowPlayingScheme(overClip: tallMotionShown))
        .background {
            NowPlayingBackground()
            ZStack {
                if let tallClip {
                    // By source, so another's crossfades in place rather than through the still.
                    TallMotion(clip: tallClip, active: tallMotionShown, onPage: page == .artwork)
                        .id(tallClip.id)
                        .transition(.opacity)
                }
            }
            .animation(MotionArtworkView.fade, value: tallClip?.id)
        }
        // On the panel, or stood lyrics, a pull down goes back to the artwork rather than closing the screen.
        .interactiveDismissDisabled((page == .panel && layout != .sideBySide) || (layout == .stand && lyricsShown))
        // Apart so opening or closing a sheet never redraws Now Playing
        .modifier(NowPlayingSheets())
        .onChange(of: app.player.jam == nil && app.player.current == nil) { _, empty in
            if empty, app.sheet == .nowPlaying { app.sheet = nil }
        }
        .onAppear { app.nowPlayingShown = true }
        .onDisappear {
            app.nowPlayingShown = false
            app.lyricsShown = false
            app.player.showsLyrics = false
            app.player.showsAutomix = false
            app.player.setNowPlayingVisible(false)
        }
        // Only the artwork page in pager layout shows tall motion, keeping lyrics, queue and Duo from fetching `.tall` clips
        .onChange(of: showsTallMotion && page == .artwork && !isBackgrounded, initial: true) { app.player.setNowPlayingVisible($1) }
        // Here, as folding swaps lyrics views in no set order, off once locked as the screen stays up
        .onChange(of: (lyricsShown || peekShown) && !isBackgrounded, initial: true) { app.player.showsLyrics = $1 }
        .onChange(of: !isBackgrounded, initial: true) { app.player.showsAutomix = $1 }
        .onChange(of: lyricsShown, initial: true) { app.lyricsShown = $1 }
        .modifier(FoldToScrub(isSideBySide: layout == .sideBySide))
    }

    private var layout: Layout {
        if Fold.isSplit(sizeClass, isWide: shape.isWide) { return .sideBySide }
        return sizeClass == .regular && shape.isStood ? .stand : .pager
    }

    private var isPager: Bool {
        layout == .pager && (shape.measured || sizeClass == .compact)
    }

    private var showsTallMotion: Bool {
        isPager && !reduceMotion
    }

    /// Only once measured on a regular width, or the pager guessed at first would start it only to fade it out
    private var tallClip: MotionClip? {
        showsTallMotion ? app.player.motionClip : nil
    }

    private var tallMotionShown: Bool {
        tallClip != nil && page == .artwork && !pagerScroll.paging
    }

    private var lyricsShown: Bool {
        tab == .lyrics && (layout != .pager || page == .panel)
    }

    /// Only the pager has the line under the title, the wider layouts have room for the lyrics themselves
    private var peeks: Bool {
        isPager && app.lyricPeek
    }

    /// Not `== .artwork`, as the page is nil mid-swipe and the lyrics would load twice
    private var peekShown: Bool {
        peeks && page != .panel
    }

    private func pager(_ track: Track) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                // Each page hidden from VoiceOver while off screen, so it reads one set of controls.
                ArtworkPageView(track: track, moves: false, stillHidden: tallMotionShown, peeks: peeks, open: show)
                    .equatable()
                    .containerRelativeFrame(.vertical)
                    .accessibilityHidden(page != .artwork)
                    .modifier(OffPage(off: pagerScroll.artworkGone || isBackgrounded))
                    .id(Page.artwork)
                panelPage(track, select: show)
                    .containerRelativeFrame(.vertical)
                    .accessibilityHidden(page != .panel)
                    .modifier(OffPage(off: !pagerScroll.paging || isBackgrounded))
                    .id(Page.panel)
            }
            .scrollTargetLayout()
            .background(PagerBounceOff())
        }
        .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
        // The page counts as shown once past halfway, so a swipe down from the panel stays one page until it settles.
        .scrollPosition(id: $page, anchor: .center)
        // One geometry check tracks leaving the artwork page and scrolling past its halfway mark
        .onScrollGeometryChange(for: PagerScroll.self) { geometry in
            let offset = geometry.contentOffset.y + geometry.contentInsets.top
            return PagerScroll(
                paging: offset > 0.5,
                artworkGone: geometry.contentSize.height > 0 && offset > geometry.contentSize.height / 2 - 0.5
            )
        } action: { pagerScroll = $1 }
        .scrollIndicators(.hidden)
    }

    @available(iOS 27.1, *)
    private func sideBySide(_ track: Track) -> some View {
        ArrangementView {
            ArtworkPageView(track: track, moves: true, stillHidden: false, peeks: false, open: select)
                .equatable()
        } secondary: {
            SidePanel(tab: tab, isShown: true, select: select, close: nil)
        }
        .arrangementViewStyle(.split)
        .modifier(OffPage(off: isBackgrounded))
    }

    /// Stood, the upright half is out of reach, so every control is on the flat one.
    @available(iOS 27.1, *)
    private func stand(_ track: Track) -> some View {
        ArrangementView {
            if lyricsShown {
                LyricsPanel(showsOptions: true) { standSelect(.lyrics) }
            } else {
                LargeArtwork(track: track, moves: true)
                    .padding(Self.padding)
            }
        } secondary: {
            // Never on lyrics, even for the frame before a change of layout resets the tab.
            if page == .panel, tab != .lyrics {
                panelPage(track, select: standSelect)
            } else {
                VStack(spacing: 0) {
                    NowPlayingTopBar(track: track, open: standSelect)
                    Spacer(minLength: 0)
                    NowPlayingControls(track: track, showsPeek: false, open: standSelect)
                }
            }
        }
        .arrangementViewStyle(.split)
        .modifier(OffPage(off: isBackgrounded))
    }

    /// Lyrics swap in for the artwork above and back again, the queue and Related open below
    private func standSelect(_ next: PanelTab) {
        withAnimation(Theme.normal) {
            if next == .lyrics {
                tab = lyricsShown ? .upNext : .lyrics
                page = .artwork
            } else {
                tab = next
                page = .panel
            }
        }
    }

    private func panelPage(_ track: Track, select: @escaping (PanelTab) -> Void) -> some View {
        VStack(spacing: 0) {
            CompactControls(track: track)
            SidePanel(tab: tab, isShown: page == .panel, select: select) {
                withAnimation(Theme.normal) { page = .artwork }
            }
        }
    }

    private func select(_ next: PanelTab) {
        withAnimation(Theme.normal) { tab = next }
    }

    private func show(_ next: PanelTab) {
        withAnimation(Theme.normal) {
            tab = next
            page = .panel
        }
    }
}

/// Stops the pager bouncing, so a swipe down at the artwork goes straight to the zoom's close; `scrollBounceBehavior`
/// can't while content overflows. Its nearest scroll view is the pager, never the queue, which needs its bounce.
// shortcut: relies on SwiftUI's ScrollView being a UIScrollView; drop it once SwiftUI can turn the bounce off.
private struct PagerBounceOff: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        // Behind both pages, so it must never take a touch meant for them.
        probe.isUserInteractionEnabled = false
        return probe
    }

    // The work is done in `didMoveToWindow`, once the probe is in the pager.
    func updateUIView(_ probe: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            (view as? UIScrollView)?.bounces = false
        }
    }
}

private struct NowPlayingScheme: ViewModifier {
    let overClip: Bool

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.preferredColorScheme(overClip ? .dark : app.theme.colorScheme)
    }
}

extension EnvironmentValues {
    /// True while a compact modal sheet covers Now Playing completely, keeping iPad form sheets live
    @Entry var sheetCovered = false
}

/// Folds `sheetCovered` into `offPage` locally so opening a sheet never rebuilds `NowPlayingScreen`
private struct OffPage: ViewModifier {
    let off: Bool

    @Environment(\.sheetCovered) private var sheetCovered

    func body(content: Content) -> some View {
        content.environment(\.offPage, off || sheetCovered)
    }
}

private struct NowPlayingSheets: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        @Bindable var app = app
        let covered = sizeClass == .compact && (app.nowPlayingSheet?.coversCompactScreen == true || app.lyricShare != nil)
        content
            .environment(\.sheetCovered, covered)
            // In the look's own scheme, not the dark one over the clip, and never marked covered themselves
            .sheet(item: $app.nowPlayingSheet) {
                SheetContent(sheet: $0)
                    .preferredColorScheme(app.theme.colorScheme)
                    .environment(\.sheetCovered, false)
            }
            .sheet(item: $app.lyricShare) {
                LyricShareSheet(shared: $0)
                    .sheetTheme(app.theme)
                    .environment(\.sheetCovered, false)
            }
    }
}
