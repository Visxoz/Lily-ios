import SwiftUI

/// Whether the page has scrolled past its header, apart from the page so crossing it redraws only the bar.
@Observable final class StickyTitleState {
    var shown = false

    /// Beside the tracks the header never scrolls away, so neither is it repeated in the bar.
    func isShown(split: Bool) -> Bool {
        shown && !split
    }
}

struct StickyTitle: View {
    let title: String
    let canPlay: Bool
    let isSplit: Bool
    let state: StickyTitleState
    let play: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let shown = state.isShown(split: isSplit)
        HStack(spacing: 10) {
            if canPlay {
                PlayButton(size: 30, action: play)
            }
            Text(title)
                .scaledFont(17, weight: .heavy)
                .foregroundStyle(theme.text)
                .lineLimit(1)
        }
        .opacity(shown ? 1 : 0)
        .animation(Theme.normal, value: shown)
    }
}

/// The tint runs unbroken under the bar, whose edge shows only with the sticky title, or under Library's.
struct StickyEdge: ViewModifier {
    let state: StickyTitleState
    let isSplit: Bool

    func body(content: Content) -> some View {
        content.scrollEdgeEffectHidden(!state.isShown(split: isSplit), for: .top)
    }
}
