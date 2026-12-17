import AVFoundation
import SwiftUI
import YTMCore

/// Apple Music's or Tidal's square moving cover, laid over the still art, which is framed as the clip's first frame and stays
/// underneath, so the clip only ever fades in and out on it. As in Apple Music, it freezes while the song is paused.
struct MotionArtworkView: View {
    static let fade = Animation.easeInOut(duration: 0.5)
    private static let fetchDelay: Duration = .milliseconds(1_500)

    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.offPage) private var offPage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var video: URL?
    /// Album whose clip `video` belongs to, cleared synchronously on album changes to avoid cross-album bleed
    @State private var videoAlbum: String?
    /// The clip whose first frame is drawn, so a new one stays hidden until it has one.
    @State private var ready: URL?
    /// The last ask found no clip, as off Wi-Fi; a new song then bumps `retries`, so it is asked for again.
    @State private var missed = false
    @State private var retries = 0

    private struct Request: Hashable {
        let album: String?
        let setting: AnimatedArt
        /// The player and its buffers go in the background, made again from the file on return.
        let hidden: Bool
        /// False on a paused launch restore before playback starts, so only kept clips show without wire traffic
        let canFetch: Bool
        let retries: Int
    }

    var body: some View {
        let pausedLaunch = !offPage && app.player.presentations == 0 && !app.player.isPlaying && app.player.stream == nil
        let request = Request(
            album: track.album?.id,
            setting: reduceMotion ? .off : app.player.animatedArt,
            hidden: scenePhase == .background,
            canFetch: !pausedLaunch && !offPage,
            retries: retries
        )
        let shown = video != nil && ready == video
        ZStack {
            if let video {
                LoopingVideo(url: video, playing: !offPage && scenePhase == .active && app.player.isPlaying) {
                    ready = video
                }
                .id(video)
            }
        }
        .opacity(shown ? 1 : 0)
        .animation(Self.fade, value: shown)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: request) { await load(request) }
        .onChange(of: track.id) { if missed { retries += 1 } }
    }

    /// Asked again by album, as every song of one shares its cover.
    private func load(_ request: Request) async {
        missed = false
        if request.album != videoAlbum { clearVideo() }
        guard let album = request.album, request.setting != .off, !request.hidden else {
            clearVideo()
            return
        }
        let cellular = request.setting == .on
        let source = await MotionArtwork.shared.source(.square, for: track, fetching: false, cellular: cellular)
        guard !Task.isCancelled else { return }
        guard let source else {
            clearVideo()
            return
        }
        // Kept clips play immediately without waiting or touching the wire
        if let kept = await MotionArtwork.shared.kept(source) {
            guard !Task.isCancelled else { return }
            if video != kept {
                ready = nil
                video = kept
            }
            videoAlbum = album
            return
        }
        clearVideo()
        guard request.canFetch else { return }
        // Wait past rapid skips before fetching moving covers over the network
        do {
            try await Task.sleep(for: Self.fetchDelay)
        } catch {
            return
        }
        let next = await MotionArtwork.shared.video(source, cellular: cellular)
        guard !Task.isCancelled else { return }
        video = next
        videoAlbum = next == nil ? nil : album
        missed = next == nil
    }

    private func clearVideo() {
        video = nil
        ready = nil
        videoAlbum = nil
    }
}

/// From a local file, so each loop is seamless and never touches the network.
struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let ready: @MainActor () -> Void

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.start(url, ready: ready)
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if playing {
            if view.player.timeControlStatus == .paused { view.player.play() }
        } else if view.player.timeControlStatus != .paused {
            view.player.pause()
        }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: Void) {
        view.stop()
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }

        let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?
        private var observation: NSKeyValueObservation?

        func start(_ url: URL, ready: @escaping @MainActor () -> Void) {
            isUserInteractionEnabled = false
            // Silent and the song's alone: no AirPlay, no hold on auto-lock, no part in the audio session.
            player.isMuted = true
            player.allowsExternalPlayback = false
            player.preventsDisplaySleepDuringVideoPlayback = false
            if #available(iOS 27, *) { player.setDisconnectedFromSystemAudio(true) }
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            guard let layer = layer as? AVPlayerLayer else { return }
            layer.videoGravity = .resizeAspectFill
            layer.player = player
            // Sendable, as the layer reports from a decoding thread; `.initial` catches a frame drawn first.
            observation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { @Sendable [weak self] _, change in
                guard change.newValue == true else { return }
                Task { @MainActor [weak self] in
                    // Only the first frame fades in, later loops need no trip back to SwiftUI
                    guard let self, let first = observation.take() else { return }
                    first.invalidate()
                    ready()
                }
            }
        }

        func stop() {
            observation.take()?.invalidate()
            looper?.disableLooping()
            looper = nil
            player.pause()
            player.removeAllItems()
            (layer as? AVPlayerLayer)?.player = nil
        }
    }
}
