import SwiftUI

extension EnvironmentValues {
    /// The tab a page is in, whose mini player its scrolling compacts
    @Entry var tabNavigation: TabNavigation?
}

extension View {
    /// Compacts the tab's mini player as this page scrolls down, and has the tab bar restore once it settles
    func tracksScroll() -> some View { modifier(ScrollTracking()) }
}

/// Compacts later than the tab bar minimises and expands sooner, so the capsule never lands on a full bar
private struct ScrollTracking: ViewModifier {
    /// The bar minimised 62 to 71 points into a scroll on iOS 27.2, a fast fling a little later
    private static let down: CGFloat = 150
    private static let up: CGFloat = 12
    /// Past a lazy page settling its rows' heights, which only a finger's turn need beat
    private static let upCoasting: CGFloat = 60

    @Environment(AppModel.self) private var app
    @Environment(\.tabNavigation) private var tab
    @State private var dragging = false
    /// A touch that never moved leaves the bar alone
    @State private var moved = false
    /// The furthest point back while a scroll runs, never read by the body so a scroll redraws nothing
    @State private var turn: CGFloat?

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { old, phase, context in
                dragging = phase == .interacting
                if phase == .idle {
                    settle()
                    return
                }
                if phase != .tracking { moved = true }
                // A held bar stays full for the whole scroll, so the capsule does too
                if old == .idle { turn = app.tabBarHeld ? nil : context.geometry.contentOffset.y }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                guard let start = turn, let tab else { return }
                if tab.compact {
                    turn = max(start, y)
                    guard start - y > (dragging ? Self.up : Self.upCoasting) else { return }
                } else {
                    turn = min(start, y)
                    guard y - start > Self.down else { return }
                }
                tab.compact.toggle()
                turn = y
            }
            .onDisappear(perform: settle)
    }

    private func settle() {
        if moved { app.holdTabBar() }
        moved = false
        turn = nil
        if tab?.compact == true { tab?.compact = false }
    }
}
