import SwiftUI
import YTMCore

/// The tab bar's accessory, shrunk by the system between the minimised bar's buttons as a page scrolls down
struct MiniPlayer: View {
    private static let art: CGFloat = 32

    /// Names it as the source Now Playing's zoom grows out of.
    let transition: Namespace.ID

    @Environment(AppModel.self) private var app
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    /// The finger's distance across, zero at rest
    @State private var drag: CGFloat = 0
    @State private var skips = 0
    @State private var height: CGFloat = 0

    var body: some View {
        if let track = app.player.current {
            // Inline there's room for play alone
            let inline = placement == .inline
            HStack(spacing: 12) {
                ArtworkView(url: track.thumbnail, size: Self.art, radius: 6)
                CompactTransport(playSize: 34, skipping: !inline) {
                    MiniTitle(track: track, drag: $drag)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .frame(maxHeight: .infinity)
            // Inside the capsule, clear of its rounded ends.
            .overlay(alignment: .bottom) {
                MiniProgress()
                    .padding(.horizontal, 24)
                    .padding(.bottom, 3)
            }
            .contentShape(Capsule())
            // The system sets it, taller expanded than inline
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            // Shaped as the capsule, so Now Playing shrinks into its rounded ends rather than a rectangle they replace
            // on the last frame.
            .matchedTransitionSource(id: AppSheet.nowPlaying, in: transition) { $0.clipShape(.rect(cornerRadius: height / 2)) }
            .onTapGesture { app.sheet = .nowPlaying }
            .gesture(SidewaysPan(moved: { drag = $0 }, ended: ended))
            .haptic(.skip, trigger: skips)
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open Now Playing") { app.sheet = .nowPlaying }
            .accessibilityActions {
                if inline { Button("Next") { app.player.next() } }
            }
        }
    }

    private func ended(_ x: CGFloat, velocity: CGFloat) {
        if app.player.skip(swiped: x, velocity: velocity) { skips += 1 }
        withAnimation(Theme.normal) { drag = 0 }
    }
}

/// Reads the drag itself, so a swipe redraws the title alone
private struct MiniTitle: View {
    let track: Track
    @Binding var drag: CGFloat

    @Environment(\.theme) private var theme

    var body: some View {
        // Kept within its gaps and faded, so it never covers the art or buttons
        let slide = SidewaysPan.resisted(drag, within: 12)
        VStack(alignment: .leading, spacing: 2) {
            Text(track.title)
                .scaledFont(15, weight: .semibold)
                .foregroundStyle(theme.text)
            Text(track.artistNames)
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
        }
        .lineLimit(1)
        // Within the accessory's height, which the system fixes
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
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

/// Polled every `interval`, never while paused, `held` or off the page
struct Playhead<Content: View>: View {
    let interval: Double
    var held = false
    @ViewBuilder let content: (Double) -> Content

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    /// The place last sought, shown while paused as the engine's clock may not have reached it and a paused playhead
    /// is never pulled again.
    @State private var sought: Double?

    var body: some View {
        let player = app.player
        TimelineView(.animation(minimumInterval: interval, paused: !player.isPlaying || held || offPage)) { _ in
            content((player.isPlaying ? nil : sought) ?? player.currentTime)
        }
        .onChange(of: player.lastSeek) { _, seek in sought = seek.to }
        .onChange(of: player.isPlaying) { sought = nil }
        .onChange(of: player.current?.id) { sought = nil }
    }
}
