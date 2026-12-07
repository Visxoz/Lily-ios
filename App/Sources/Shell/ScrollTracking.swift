import SwiftUI

extension EnvironmentValues {
    /// The tab a page is in, whose bar and mini player its scrolling compacts
    @Entry var tabNavigation: TabNavigation?
}

extension View {
    /// Compacts the tab's bar and mini player while this page scrolls either way, and restores them once it stops
    func tracksScroll() -> some View { modifier(ScrollTracking()) }
}

private struct ScrollTracking: ViewModifier {
    /// Past a tap's wobble, a tiny scroll and a lazy page settling its rows' heights
    private static let travel: CGFloat = 80

    @Environment(\.tabNavigation) private var tab
    /// Where a scroll began, never read by the body so a scroll redraws nothing
    @State private var start: CGFloat?

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase, context in
                // A scroll to the top or a row is the app's, not the finger's
                if phase == .idle || phase == .animating {
                    settle()
                } else if start == nil {
                    start = context.geometry.contentOffset.y
                }
            }
            // A Bool, so the action runs once on passing the travel rather than every frame
            .onScrollGeometryChange(for: Bool.self) { geometry in
                start.map { abs(geometry.contentOffset.y - $0) > Self.travel } ?? false
            } action: { _, past in
                // A late action after settling must not compact a still page
                if past, start != nil { tab?.compact = true }
            }
            .onDisappear(perform: settle)
    }

    private func settle() {
        start = nil
        if tab?.compact == true { tab?.compact = false }
    }
}
