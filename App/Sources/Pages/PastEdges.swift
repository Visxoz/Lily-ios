import SwiftUI

/// While Now Playing's zoom shrinks the screen, the page runs past its sides to hide the black behind; only then, or
/// a sliding page would overlap the one beside it.
struct PastEdges: ViewModifier {
    static let width: CGFloat = 16

    @Environment(AppModel.self) private var app

    static func shown(in app: AppModel) -> Bool {
        app.nowPlayingOpening || app.nowPlayingShown
    }

    func body(content: Content) -> some View {
        content.padding(.horizontal, Self.shown(in: app) ? -Self.width : 0)
    }
}

/// Clips the scroll view with a rectangular shape rather than an alpha mask, keeping 120 Hz scrolling off-screen free
struct PastEdgesClip: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let expanded = PastEdges.shown(in: app)
        content.clipShape(
            PastEdgesRect(
                horizontal: expanded ? PastEdges.width : 0,
                top: expanded ? top : PageTint.overscroll,
                bottom: expanded ? bottom : PageTint.overscroll
            )
        )
    }
}

private nonisolated struct PastEdgesRect: Shape {
    let horizontal: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX - horizontal,
            y: rect.minY - top,
            width: rect.width + 2 * horizontal,
            height: rect.height + top + bottom
        ))
    }
}
