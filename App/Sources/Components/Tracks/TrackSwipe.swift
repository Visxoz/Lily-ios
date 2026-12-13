import SwiftUI
import YTMCore

extension SwipeAction {
    var icon: Icon? {
        switch self {
        case .none: nil
        case .playNext: .next
        case .addToQueue: .queue
        case .like: .thumbUp
        case .saveToPlaylist: .saveToPlaylist
        case .download: .download
        }
    }
}

/// A side's swipe, a song's from Settings or an episode marking itself listened
private enum Swipe {
    case song(SwipeAction)
    case listened

    var icon: Icon? {
        switch self {
        case .song(let action): action.icon
        case .listened: .check
        }
    }
}

/// The swipes chosen in Settings, VoiceOver uses the menu items instead
struct TrackSwipe: ViewModifier {
    /// How far the finger must carry the row to act
    private static let reach: CGFloat = 72
    /// Clear of the navigation stack's back swipe, which starts at the page's leading edge
    private static let backSwipeEdge: CGFloat = 32

    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// Non-observed drag cache so `begins` and direction tracking trigger no extra redraws
    private final class SwipeState {
        var sign = 0
        var swipe: Swipe?
    }

    /// The finger's distance across, zero at rest
    @State private var drag: CGFloat = 0
    /// Updated only when the shown swipe icon changes while dragging
    @State private var activeIcon: Icon?
    @State private var state = SwipeState()
    @State private var swipes = 0

    func body(content: Content) -> some View {
        let chosen = sides(swiped: false)
        if chosen.left == nil, chosen.right == nil {
            content
        } else {
            content
                .offset(x: SidewaysPan.resisted(drag, within: Self.reach * 1.5))
                .background {
                    if drag != 0, let icon = activeIcon {
                        // Aligned on the icon so it keeps its side while fading out
                        IconView(icon: icon, size: 22, colour: abs(drag) < Self.reach ? theme.textSecondary : theme.accent)
                            .opacity(min(abs(drag) / Self.reach, 1))
                            .padding(.horizontal, Metrics.rowPadding)
                            .frame(maxWidth: .infinity, alignment: drag < 0 ? .trailing : .leading)
                            .accessibilityHidden(true)
                    }
                }
                .gesture(
                    SidewaysPan(
                        // Clearly sideways only, so a diagonal flick while scrolling queues nothing
                        begins: { velocity, from in
                            guard abs(velocity.x) > 2 * abs(velocity.y),
                                  velocity.x < 0 || from >= Self.backSwipeEdge,
                                  let resolved = swipe(velocity.x)
                            else { return false }
                            state.sign = velocity.x < 0 ? -1 : 1
                            state.swipe = resolved
                            return true
                        },
                        moved: { x in
                            let sign = x < 0 ? -1 : (x > 0 ? 1 : 0)
                            if sign != 0, sign != state.sign {
                                state.sign = sign
                                state.swipe = swipe(x)
                            }
                            let nextIcon = state.swipe?.icon
                            if activeIcon != nextIcon { activeIcon = nextIcon }
                            drag = state.swipe == nil ? 0 : x
                        },
                        ended: { x, _ in
                            state.sign = 0
                            state.swipe = nil
                            if activeIcon != nil { activeIcon = nil }
                            let past = abs(x) >= Self.reach
                            // Checked live on release in case a download finished mid-drag
                            ended(past ? swipe(x) : nil, past: past)
                        }
                    )
                )
                .haptic(.impact, trigger: swipes)
        }
    }

    /// The swipe the way `x` points, Download decided now so the row only follows downloads while dragged
    private func swipe(_ x: CGFloat) -> Swipe? {
        if !track.isEpisode {
            return offered(x < 0 ? app.swipes.left : app.swipes.right, swiped: true)
        }
        let live = sides(swiped: true)
        return x < 0 ? live.left : live.right
    }

    /// An episode marks itself listened on the first side songs leave free, right then left
    private func sides(swiped: Bool) -> (left: Swipe?, right: Swipe?) {
        let (left, right) = (offered(app.swipes.left, swiped: swiped), offered(app.swipes.right, swiped: swiped))
        guard track.isEpisode else { return (left, right) }
        return right == nil ? (left, Swipe.listened) : (left ?? Swipe.listened, right)
    }

    /// Like only signed in and Download only while not had or on its way, as the menu offers them
    private func offered(_ action: SwipeAction, swiped: Bool) -> Swipe? {
        switch action {
        case .none: nil
        case .like: app.isSignedIn ? .song(action) : nil
        // Taken as offered at rest, as asking would redraw every row at each download's step
        case .download: !swiped || app.player.downloads.offersDownload(track.id) ? .song(action) : nil
        case .playNext, .addToQueue, .saveToPlaylist: .song(action)
        }
    }

    private func ended(_ swipe: Swipe?, past: Bool) {
        withAnimation(Theme.normal) { drag = 0 }
        guard past, let swipe else { return }
        switch swipe {
        case .song(SwipeAction.none): return
        case .song(.playNext): app.player.playNext([track])
        case .song(.addToQueue): app.player.addToQueue([track])
        case .song(.like):
            // The same rating again takes it back, which a swipe showing Like mustn't
            guard app.rating(of: track) != .like else { return }
            app.rate(track, .like)
        case .song(.saveToPlaylist): app.addToPlaylist(track)
        case .song(.download): app.player.downloads.download(track)
        case .listened:
            // Marks only, as the swipe shows a tick
            guard !app.player.isListened(track) else { return }
            app.player.setListened(track, true)
        }
        swipes += 1
    }
}
