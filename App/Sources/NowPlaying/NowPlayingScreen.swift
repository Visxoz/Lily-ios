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
            app.player.setNowPlayingVisible(false)
        }
        // Only the artwork page in pager layout shows tall motion, keeping lyrics, queue and Duo from fetching `.tall` clips
        .onChange(of: showsTallMotion && page == .artwork && !isBackgrounded, initial: true) { app.player.setNowPlayingVisible($1) }
        // Here, as folding swaps lyrics views in no set order, off once locked as the screen stays up
        .onChange(of: (lyricsShown || peekShown) && !isBackgrounded, initial: true) { app.player.showsLyrics = $1 }
        .onChange(of: lyricsShown, initial: true) { app.lyricsShown = $1 }
        .modifier(FoldToScrub(isSideBySide: layout == .sideBySide))
    }

    private var layout: Layout {
        if Fold.isSplit(sizeClass, isWide: shape.isWide) { return .sideBySide }
        return sizeClass == .regular && shape.isStood ? .stand : .pager
    }

    /// A regular width only once measured, as it may yet turn out side by side or stood
    private var isPager: Bool {
        layout == .pager && (shape.measured || sizeClass == .compact)
    }

    private var showsTallMotion: Bool {
        isPager && !reduceMotion
    }

    /// The player's, from its first frame, so the screen opens laid out for it, on a regular width only once measured,
    /// or the pager guessed at first would start it only to fade it out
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

private struct CompactControls: View {
    let track: Track

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ArtworkView(url: track.thumbnail, size: 52)
                CompactTransport(playSize: 44) { TrackTitle(track: track, compact: true) }
            }
            MiniProgress()
        }
        .padding(.horizontal, NowPlayingScreen.padding)
        .padding(.vertical, 8)
    }
}

/// Equatable so switching panel tabs never redraws the artwork or controls
private struct ArtworkPageView: View, Equatable {
    let track: Track
    let moves: Bool
    let stillHidden: Bool
    let peeks: Bool
    let open: (PanelTab) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.track == rhs.track && lhs.moves == rhs.moves && lhs.stillHidden == rhs.stillHidden && lhs.peeks == rhs.peeks
    }

    @Environment(AppModel.self) private var app

    var body: some View {
        // An episode has chapters instead, and a song without lyrics gets its room back
        let showsPeek = peeks && !track.isEpisode && !app.player.lyrics.isMissing
        VStack(spacing: 0) {
            LargeArtwork(track: track, moves: moves, stillHidden: stillHidden)
                .accessibilityAction(named: "Up next") { open(.upNext) }
                .padding(.vertical, 12)
                .padding(.horizontal, NowPlayingScreen.padding)
            NowPlayingControls(track: track, showsPeek: showsPeek, open: open)
                // Sized first, so the artwork takes only the room they leave
                .layoutPriority(1)
        }
        // Here, so the artwork grows as the row goes rather than jumping
        .animation(Theme.normal, value: showsPeek)
    }
}

private struct NowPlayingControls: View {
    let track: Track
    let showsPeek: Bool
    let open: (PanelTab) -> Void

    var body: some View {
        VStack(spacing: 0) {
            TrackTitle(track: track, compact: false)
            if showsPeek {
                // By song, so the last one's line never shows over this one's lyrics
                LyricPeek { open(.lyrics) }
                    .id(track.id)
            }
            Scrubber()
                // The line's row already keeps it clear of the title
                .padding(.top, showsPeek ? 4 : 12)
            TransportControls()
            PlayerOptions(track: track, open: open)
        }
        .padding(.horizontal, NowPlayingScreen.padding)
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
                    .preferredColorScheme(app.theme.colorScheme)
                    .cappedTypeSize()
                    .environment(\.sheetCovered, false)
            }
    }
}

/// Apple Music's way, the whole width at the top, under the bar, fading into the background below
private struct TallMotion: View {
    let clip: MotionClip
    let active: Bool
    /// Off the page, the player and its buffers go, made again from the file on return.
    let onPage: Bool

    @Environment(\.scenePhase) private var scenePhase

    private static let mask = LinearGradient(
        stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)],
        startPoint: .top,
        endPoint: .bottom
    )

    /// Shades the clip under the status bar and the top bar's light icons, as a bright clip would hide them.
    private static let scrim = LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom)

    var body: some View {
        GeometryReader { space in
            ZStack {
                Image(decorative: clip.frame, scale: 1)
                    .resizable()
                    .scaledToFill()
                // Likewise in the background.
                if let file = clip.file, onPage, scenePhase != .background {
                    TallMotionVideo(file: file, active: active && scenePhase == .active)
                }
            }
            // A shorter screen, as iPhone Duo's outer one, crops it rather than run it under the controls.
            .frame(width: space.size.width, height: min(space.size.width * 4 / 3, space.size.height * 0.62))
            .clipped()
            .overlay(alignment: .top) { Self.scrim.frame(height: 160) }
            .mask(Self.mask)
        }
        .ignoresSafeArea()
        .opacity(active ? 1 : 0)
        .animation(MotionArtworkView.fade, value: active)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Reads `isPlaying` and `sheetCovered` alone so play, pause and modal sheets never rebuild the tall motion mask or still frame
private struct TallMotionVideo: View {
    let file: URL
    let active: Bool

    @Environment(AppModel.self) private var app
    @Environment(\.sheetCovered) private var sheetCovered
    /// Fade in once per player, even when another sheet covers it for a while
    @State private var drawn = false

    var body: some View {
        LoopingVideo(url: file, playing: active && !sheetCovered && app.player.isPlaying) {
            drawn = true
        }
        .opacity(drawn ? 1 : 0)
        .animation(MotionArtworkView.fade, value: drawn)
    }
}

private struct NowPlayingBackground: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if let mesh = app.artwork?.mesh {
                ArtworkMesh(mesh: mesh)
            } else {
                theme.panel
            }
        }
        .animation(.easeInOut(duration: 0.5), value: app.artwork)
        .ignoresSafeArea()
    }
}
