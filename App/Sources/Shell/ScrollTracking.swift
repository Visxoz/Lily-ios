import SwiftUI

extension EnvironmentValues {
    /// The tab a page is in, whose bar and mini player its scrolling compacts
    @Entry var tabNavigation: TabNavigation?
}

extension TabNavigation {
    /// Keeps the snappy collapse while scrolling, then opens back up with a fluid spring once you stop
    static func compactAnimation(compacting: Bool, reduceMotion: Bool = false) -> Animation {
        if compacting || reduceMotion { return Theme.normal }
        return .spring(duration: 0.44, bounce: 0.12)
    }

    /// Always drives an explicit animated transaction so scroll phase callbacks can't mute the restore morph
    func setCompact(_ value: Bool, reduceMotion: Bool = false) {
        guard compact != value else { return }
        var transaction = Transaction(animation: Self.compactAnimation(compacting: value, reduceMotion: reduceMotion))
        transaction.disablesAnimations = false
        withTransaction(transaction) { compact = value }
    }
}

extension View {
    /// Compacts the tab's bar and mini player while this page scrolls either way, unless turned off in Settings, and
    /// restores them once it stops
    func tracksScroll(onForward: (() -> Void)? = nil) -> some View {
        modifier(ScrollTracking(onForward: onForward))
    }
}

private struct ScrollTracking: ViewModifier {
    /// Past a tap's wobble, a tiny scroll and a lazy page settling its rows' heights
    private static let travel: CGFloat = 80
    private enum Direction { case still, forward, back }
    let onForward: (() -> Void)?

    @Environment(AppModel.self) private var app
    @Environment(\.tabNavigation) private var tab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            // Only crossing the threshold matters. Pulling to refresh never asks for the next page.
            .onScrollGeometryChange(for: Direction.self) { geometry in
                guard let start else { return .still }
                let y = geometry.contentOffset.y
                guard abs(y - start) > Self.travel else { return .still }
                return y > start && y + geometry.contentInsets.top > 0 ? .forward : .back
            } action: { _, direction in
                // A late action after settling must not compact a still page
                guard direction != .still, start != nil else { return }
                if app.settings.value.collapsesBar { tab?.setCompact(true, reduceMotion: reduceMotion) }
                if direction == .forward { onForward?() }
            }
            .onDisappear(perform: settle)
    }

    private func settle() {
        start = nil
        tab?.setCompact(false, reduceMotion: reduceMotion)
    }
}
