import SwiftUI
import UIKit
import YTMCore
import YTMPlayback

/// Listens to the music around the phone as it opens, then offers the song it hears
struct RecogniseScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.openURL) private var openURL
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var app = app
        let recogniser = app.recogniser
        let state = recogniser.state
        let matched = if case .matched = state { true } else { false }
        NavigationStack {
            GeometryReader { space in
                let edge = max(0, min(space.size.width - 48, space.size.height * 0.5, 360))
                ScrollView {
                    VStack(spacing: 28) { content(state, edge: edge) }
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(maxWidth: 480, minHeight: space.size.height)
                        .frame(maxWidth: .infinity)
                        .animation(Theme.normal, value: matched)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .sheetChrome("Song recognition", dismiss: dismiss, theme: theme)
        }
        .onAppear { recogniser.start() }
        .onDisappear { recogniser.cancel() }
        // Suspended midway, it would bring the music back whenever Lily is next opened
        .onChange(of: isBackgrounded) { if $1, recogniser.state == .listening { recogniser.cancel() } }
        .onChange(of: state) { AccessibilityNotification.Announcement(heading($1)).post() }
        .sheet(item: $app.nowPlayingSheet) { SheetContent(sheet: $0) }
    }

    @ViewBuilder
    private func content(_ state: SongRecogniser.State, edge: CGFloat) -> some View {
        if case .matched(let song, let track) = state {
            ArtworkView(
                url: track?.thumbnail ?? song.artwork, size: edge, radius: LargeArtwork.radius,
                pixelEdge: ImagePipeline.playerEdge, shadow: (theme.shadowSoft, 16, 8)
            )
            VStack(spacing: 6) {
                Text(verbatim: track?.title ?? song.title)
                    .pageTitle(24)
                    .foregroundStyle(theme.text)
                    .accessibilityAddTraits(.isHeader)
                detail(track?.artistNames ?? song.artist)
            }
            if let track {
                // Long translations leave Play next its icon alone
                ViewThatFits(in: .horizontal) {
                    actions(for: track, compact: false)
                    actions(for: track, compact: true)
                }
            } else {
                detail(String(localized: "Lily couldn't find this song on YouTube Music."))
                PillButton(title: "Search instead", primary: true) {
                    Task { await app.perform(.search(song.query)) }
                }
            }
        } else {
            ListeningMark(edge: edge, listening: state == .listening)
            VStack(spacing: 6) {
                Text(verbatim: heading(state))
                    .scaledFont(22, weight: .bold)
                    .foregroundStyle(theme.text)
                    .accessibilityAddTraits(.isHeader)
                if let hint = hint(state) { detail(hint) }
            }
            if state == .microphoneDenied {
                PillButton(title: "Open Settings", primary: true) {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                }
            } else if state != .listening {
                PillButton(title: "Try again", primary: true) { app.recogniser.start() }
            }
        }
    }

    private func detail(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(16)
            .foregroundStyle(theme.textSecondary)
    }

    private func actions(for track: Track, compact: Bool) -> some View {
        HStack(spacing: 8) {
            ActionPill(icon: .play, title: "Play", primary: true) {
                app.player.startRadio(from: track)
                dismiss()
            }
            ActionPill(icon: .next, title: "Play next", compact: compact) { app.player.playNext([track]) }
            Menu {
                TrackMenu(track: track)
            } label: {
                IconLabel(icon: .more, size: 48, iconSize: 22, colour: theme.text)
            }
            .accessibilityLabel("More options")
        }
    }

    /// Also what VoiceOver says as the state changes
    private func heading(_ state: SongRecogniser.State) -> String {
        switch state {
        case .idle: String(localized: "Listening stopped")
        case .listening: String(localized: "Listening")
        case .matched(let song, let track): "\(track?.title ?? song.title), \(track?.artistNames ?? song.artist)"
        case .noMatch: String(localized: "No match found")
        case .microphoneDenied: String(localized: "Lily can't use the microphone")
        case .failed(let sentence): sentence
        }
    }

    private func hint(_ state: SongRecogniser.State) -> String? {
        switch state {
        case .listening: String(localized: "Hold your phone near the music.")
        case .noMatch: String(localized: "Move closer to the music or turn it up.")
        case .microphoneDenied: String(localized: "Allow the microphone in Settings to find out what's playing.")
        case .idle, .matched, .failed: nil
        }
    }
}

/// The microphone, with rings spreading from it while it listens
private struct ListeningMark: View {
    let edge: CGFloat
    let listening: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            Rings(running: listening && !reduceMotion && !isBackgrounded, colour: theme.accent)
            Circle()
                .fill(theme.accent)
                .frame(width: edge * Rings.centre, height: edge * Rings.centre)
            IconView(icon: .mic, size: edge * 0.14, colour: theme.onColour)
        }
        .frame(width: edge, height: edge)
        .accessibilityHidden(true)
    }
}

/// Moved by Core Animation, so the app does no work per frame. At rest each ring holds the place it sets off from.
private struct Rings: UIViewRepresentable {
    /// The middle's share of the width, which the rings come out from behind
    static let centre: CGFloat = 0.3

    let running: Bool
    let colour: Color

    func makeUIView(context: Context) -> RingsView { RingsView() }

    func updateUIView(_ view: RingsView, context: Context) {
        view.apply(running: running, colour: UIColor(colour))
    }

    final class RingsView: UIView {
        private static let period: TimeInterval = 4

        private let rings = (0..<4).map { _ in CALayer() }
        private var running = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            for (index, ring) in rings.enumerated() {
                let out = progress(of: index)
                let scale = Rings.centre + (1 - Rings.centre) * out
                ring.transform = CATransform3DMakeScale(scale, scale, 1)
                ring.opacity = Float(1 - out)
                ring.borderWidth = 2
                layer.addSublayer(ring)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            let edge = min(bounds.width, bounds.height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for ring in rings {
                ring.bounds = CGRect(x: 0, y: 0, width: edge, height: edge)
                ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
                ring.cornerRadius = edge / 2
            }
            CATransaction.commit()
        }

        func apply(running: Bool, colour: UIColor) {
            let colour = colour.resolvedColor(with: traitCollection)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for ring in rings {
                ring.borderColor = colour.cgColor
                ring.backgroundColor = colour.withAlphaComponent(0.12).cgColor
            }
            CATransaction.commit()

            guard running != self.running else { return }
            self.running = running
            for (index, ring) in rings.enumerated() {
                guard running else {
                    ring.removeAllAnimations()
                    continue
                }
                let start = Self.period * progress(of: index)
                ring.add(Self.ripple("transform.scale", from: Rings.centre, to: 1, start: start), forKey: "scale")
                ring.add(Self.ripple("opacity", from: 1, to: 0, start: start), forKey: "fade")
            }
        }

        /// How far out a ring rests, evenly spaced
        private func progress(of index: Int) -> CGFloat {
            (CGFloat(index) + 0.5) / CGFloat(rings.count)
        }

        private static func ripple(_ keyPath: String, from: CGFloat, to: CGFloat, start: TimeInterval) -> CABasicAnimation {
            let ripple = CABasicAnimation(keyPath: keyPath)
            ripple.fromValue = from
            ripple.toValue = to
            ripple.duration = period
            ripple.timeOffset = start
            ripple.repeatCount = .infinity
            // Slow enough that ProMotion can stay well under its top rate
            ripple.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            return ripple
        }
    }
}
