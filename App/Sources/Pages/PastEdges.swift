import SwiftUI

/// While Now Playing's zoom shrinks the screen, the page runs past its sides to hide the black behind; only then, or
/// a sliding page would overlap the one beside it.
struct PastEdges: ViewModifier {
    static let width: CGFloat = 16

    @Environment(AppModel.self) private var app

    static func shown(in app: AppModel) -> Bool {
        app.sheet == .nowPlaying || app.nowPlayingShown
    }

    func body(content: Content) -> some View {
        content.padding(.horizontal, Self.shown(in: app) ? -Self.width : 0)
    }
}

/// A view of its own so Now Playing opening or closing redraws only the clip.
struct PastEdgesMask: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Rectangle()
            .padding(.vertical, PastEdges.shown(in: app) ? 0 : -PageTint.overscroll)
            .modifier(PastEdges())
            .ignoresSafeArea()
    }
}
