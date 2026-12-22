import SwiftUI
import YTMCore
import YTMPlayback

/// As tall as the tab bar below it, so it's easy to reach, shrunk between the minimised bar's buttons while a page
/// scrolls down
struct MiniPlayer: View {
    private static let height: CGFloat = 64
    private static let art: CGFloat = 44
    private static let bottomGap: CGFloat = 8
    /// The height it takes from the page, gap below included
    static let room = height + bottomGap
    private static let compactArt: CGFloat = 32
    /// Clear of the shrunk bar's buttons either side
    private static let compactInset = TabBar.compactSize + TabBar.spacing
    /// From its centre above the bar to the bar's centre
    private static let compactDrop = height / 2 + bottomGap + TabBar.height / 2

    /// Names it as the source Now Playing's zoom grows out of.
    let tab: AppTab
    let transition: Namespace.ID
    /// Along an iPad's whole bottom edge below the pages, its buttons at the trailing end under a thumb, and never shrunk
    var docked = false

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// The finger's distance across, zero at rest
    @State private var drag: CGFloat = 0
    @State private var skips = 0

    var body: some View {
        if Self.shown(on: tab, in: app) {
            let hasTabs = !docked && TabBar.shown(on: tab, in: app)
            let compact = hasTabs && app.navigation(for: tab).compact
            GeometryReader { space in
                let firstTabCentre = hasTabs && !compact ? TabBar.firstTabCentre(in: space.size.width) : nil
                bar(compact: compact, firstTabCentre: firstTabCentre)
                    .frame(maxHeight: .infinity)
                    // Measure the full bar even while the player springs back out
                    .padding(.horizontal, compact ? Self.compactInset : 0)
            }
            .frame(height: Self.height)
            .padding(.horizontal, docked ? 0 : TabBar.margin)
            .padding(.bottom, docked ? 0 : Self.bottomGap)
            .offset(y: compact ? Self.compactDrop : 0)
        }
    }

    @ViewBuilder
    private func bar(compact: Bool, firstTabCentre: CGFloat?) -> some View {
        if let track = app.player.current {
            let height = compact ? TabBar.compactSize : Self.height
            let artSize = compact ? Self.compactArt : Self.art
            let artInset = (firstTabCentre ?? height / 2) - artSize / 2
            let progressInset = compact ? TabBar.compactSize / 2 : TabBar.height / 2
            let content = HStack(spacing: 12) {
                ArtworkView(
                    url: track.thumbnail,
                    size: artSize,
                    radius: compact ? 6 : 8,
                    pixelEdge: ImagePipeline.smallEdge
                )
                .overlay(alignment: .bottomTrailing) {
                    if app.player.jam != nil {
                        IconView(icon: .group, size: 15, colour: theme.textInverse)
                            .padding(3).background(theme.text, in: Circle()).offset(x: 4, y: 3)
                    }
                }
                CompactTransport(playSize: compact ? 34 : 42, skipping: !compact) {
                    MiniTitle(title: track.title, artist: track.artistNames, drag: $drag)
                }
            }
            .padding(.leading, docked ? Metrics.pagePadding : artInset)
            .padding(.trailing, docked ? Metrics.pagePadding : 8)
            // Two lines of the largest text overflow the compact height
            .dynamicTypeSize(...(compact ? DynamicTypeSize.xLarge : .xxxLarge))
            .frame(height: height)
            // Inside the capsule, clear of its rounded ends, or along the docked bar's top edge
            .overlay(alignment: docked ? .top : .bottom) {
                MiniProgress()
                    .padding(.leading, docked ? 0 : firstTabCentre ?? progressInset)
                    .padding(.trailing, docked ? 0 : progressInset)
                    .padding(.bottom, docked ? 0 : compact ? 3 : 4)
            }
            chrome(content, docked: docked)
                // Shaped as the capsule, so Now Playing shrinks into its rounded ends rather than a rectangle they replace
                // on the last frame.
                .matchedTransitionSource(id: tab, in: transition) { $0.clipShape(.rect(cornerRadius: docked ? 0 : height / 2)) }
                .onTapGesture { app.sheet = .nowPlaying }
                .gesture(SidewaysPan(moved: { drag = $0 }, ended: ended))
                // Long press likes or queues the song without opening Now Playing
                .contextMenu { TrackMenu(track: track) }
                .haptic(.skip, trigger: skips)
                .accessibilityElement(children: .contain)
                .accessibilityAction(named: "Open Now Playing") { app.sheet = .nowPlaying }
                .accessibilityActions {
                    if app.player.jam != nil { Button("Jam") { app.present(.jam) } }
                    if compact { Button("Next") { app.player.next() } }
                }
        } else if let jam = app.player.jam {
            let loading = app.player.isLoadingJamSong
            // The host can change song while this phone is paused, which leaves nothing loaded here
            let paused = jam.pausedHere ? jam.entry : nil
            let content = HStack(spacing: 12) {
                Button {
                    if loading { app.sheet = .nowPlaying } else { app.present(.jam) }
                } label: {
                    HStack(spacing: 12) {
                        if let paused {
                            ArtworkView(url: jam.thumbnail(for: paused), size: compact ? Self.compactArt : Self.art, radius: compact ? 6 : 8)
                                .accessibilityHidden(true)
                            MiniTitle(title: paused.displayTitle, artist: paused.artist, drag: .constant(0))
                        } else {
                            if loading {
                                ProgressView().frame(width: 22)
                            } else {
                                IconView(icon: .group, size: 22, colour: theme.accent)
                            }
                            Text(plain: loading ? "Loading" : "Jam").scaledFont(15, weight: .semibold).foregroundStyle(theme.text)
                            Spacer()
                            IconView(icon: .chevron, size: 18, colour: theme.textSecondary)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                if paused != nil {
                    PlayPauseButton(size: compact ? 34 : 42).disabled(jam.status != .connected)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, paused == nil ? 16 : 8)
            .dynamicTypeSize(...(compact ? DynamicTypeSize.xLarge : .xxxLarge))
            .frame(height: compact ? TabBar.compactSize : Self.height)
            chrome(content, docked: docked)
        }
    }

    /// Concrete shapes rather than AnyShape so the floating glass capsule clips and morphs smoothly
    @ViewBuilder
    private func chrome<Content: View>(_ content: Content, docked: Bool) -> some View {
        if docked {
            content
                .background { theme.panel.ignoresSafeArea(edges: .bottom) }
                .contentShape(Rectangle())
                .contentShape(.contextMenuPreview, Rectangle())
        } else {
            content
                .clipShape(Capsule())
                .contentShape(Capsule())
                .glassEffect(.regular.interactive(), in: Capsule())
                .contentShape(.contextMenuPreview, Capsule())
        }
    }

    private func ended(_ x: CGFloat, velocity: CGFloat) {
        if app.player.skip(swiped: x, velocity: velocity) { skips += 1 }
        withAnimation(Theme.normal) { drag = 0 }
    }

    static func shown(on tab: AppTab, in app: AppModel) -> Bool {
        (app.hasCurrent || app.player.jam != nil) && !(tab == .search && app.searchKeyboardUp)
    }
}

/// Reads the drag itself, so a swipe redraws the title alone
private struct MiniTitle: View {
    let title: String
    let artist: String
    @Binding var drag: CGFloat

    @Environment(\.theme) private var theme

    var body: some View {
        // Kept within its gaps and faded, so it never covers the art or buttons
        let slide = SidewaysPan.resisted(drag, within: 12)
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .scaledFont(15, weight: .semibold)
                .foregroundStyle(theme.text)
            Text(verbatim: artist)
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
        }
        .lineLimit(1)
        .offset(x: slide)
        .opacity(1 - abs(slide) / 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Pulled only twice a second while playing, as a 2-point line moves too little to need more.
struct MiniProgress: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let player = app.player
        Playhead(interval: 0.5) { time in
            let fraction = player.duration > 0 ? min(max(time / player.duration, 0), 1) : 0
            Capsule()
                .fill(theme.ink.opacity(0.19))
                .overlay {
                    Capsule()
                        .fill(theme.text)
                        .scaleEffect(x: fraction, anchor: .leading)
                }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    /// A pager page wholly out of sight stays mounted, so its clocks rest
    @Entry var offPage = false
}

/// Holds a seek target briefly while playing so async engine lag never snaps lyrics or playheads backwards
final class SeekHold {
    private var seenCount: Int?
    private var seenPresentation: Int?
    private var held: (to: Double, at: ContinuousClock.Instant)?

    /// Records a seek right as it starts so views mounted on the same frame see the target
    func record(seek: Seek, presentation: Int) {
        seenPresentation = presentation
        seenCount = seek.count
        held = (seek.to, .now)
    }

    func reset(for player: PlayerController) {
        seenPresentation = player.presentations
        seenCount = player.lastSeek.count
        held = nil
    }

    /// Gives the seek target a fresh grace window when resuming from a paused seek
    func resumed() {
        if let pending = held { held = (pending.to, .now) }
    }

    func time(for player: PlayerController) -> Double {
        let now = player.currentTime
        let (seek, presentation) = (player.lastSeek, player.presentations)
        if seenPresentation == nil {
            seenPresentation = presentation
            seenCount = seek.count
            return now
        }
        if presentation != seenPresentation {
            seenPresentation = presentation
            seenCount = seek.count
            held = nil
            return now
        }
        if seek.count != seenCount {
            seenCount = seek.count
            held = (seek.to, .now)
        }
        guard let pending = held else { return now }
        // While paused the engine clock may never catch up until playback resumes
        guard player.isPlaying else { return pending.to }
        if abs(now - pending.to) < 0.25 || ContinuousClock.now - pending.at > .seconds(1) {
            held = nil
            return now
        }
        return pending.to
    }
}

/// A local stall freezes the clock, though the buffer can keep filling.
struct Playhead<Content: View>: View {
    let interval: Double
    var held = false
    var showsBuffer = false
    /// Shared across a subtree when newly mounted children must see an in-flight seek on frame one
    var seekHold: SeekHold?
    @ViewBuilder let content: (Double) -> Content

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var ownHold = SeekHold()
    /// Triggers a single draw while paused when a seek lands
    @State private var seekTick = 0

    var body: some View {
        let player = app.player
        let hold = seekHold ?? ownHold
        // Read so a paused seek still pulls one fresh draw
        let _ = seekTick
        let paused = offPage || isBackgrounded || held || !player.isPlaying || (!showsBuffer && player.isBuffering && player.casting == nil)
        TimelineView(.animation(minimumInterval: interval, paused: paused)) { _ in
            content(hold.time(for: player))
        }
        .onChange(of: player.lastSeek) { _, seek in
            hold.record(seek: seek, presentation: player.presentations)
            if !offPage && !isBackgrounded { seekTick += 1 }
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing { hold.resumed() }
        }
        .onChange(of: player.presentations) { hold.reset(for: player) }
    }
}
