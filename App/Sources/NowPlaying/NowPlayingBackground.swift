import SwiftUI
import YTMCore
import YTMPlayback

/// Apple Music's way, the whole width at the top, under the bar, fading into the background below
struct TallMotion: View {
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

struct NowPlayingBackground: View {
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
