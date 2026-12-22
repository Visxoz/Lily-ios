import SwiftUI
import YTMCore
import YTMPlayback

struct TransportControls: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        HStack {
            IconButton(
                icon: app.shuffle == .smart ? .sparkle : .shuffle, size: 48, iconSize: 22,
                active: app.shuffle != .off, feedback: .selection
            ) { player.cycleShuffle() }
            .accessibilityLabel(Text(plain: shuffleLabel(app.shuffle)))
            Spacer()
            SkipButton(forward: false, size: 56, iconSize: 34, feedback: .skip)
            Spacer()
            PlayPauseButton(size: 68)
            Spacer()
            SkipButton(forward: true, size: 56, iconSize: 34, feedback: .skip)
            Spacer()
            IconButton(
                icon: app.repeatMode == .one ? .repeatOne : .repeat, size: 48, iconSize: 22,
                active: app.repeatMode != .off, feedback: .selection
            ) { player.cycleRepeat() }
            .accessibilityLabel(Text(plain: repeatLabel(app.repeatMode)))
        }
        .padding(.vertical, 8)
    }

    private func shuffleLabel(_ mode: ShuffleMode) -> LocalizedStringResource {
        switch mode {
        case .off: "Shuffle off"
        case .on: "Shuffle on"
        case .smart: "Smart Shuffle"
        }
    }

    private func repeatLabel(_ mode: RepeatMode) -> LocalizedStringResource {
        switch mode {
        case .off: "Repeat off"
        case .all: "Repeat all"
        case .one: "Repeat one"
        }
    }
}

/// Previous or next, for an episode its skips back and on as the lock screen has them
struct SkipButton: View {
    let forward: Bool
    let size: CGFloat
    let iconSize: CGFloat
    var feedback: SensoryFeedback?
    var tapped: () -> Void = {}

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let player = app.player
        let episode = player.current?.isEpisode == true
        let seconds = Int(forward ? PlayerController.episodeSkips.forward : PlayerController.episodeSkips.back)
        let icon: Icon = episode ? (forward ? .forward : .replay) : (forward ? .next : .previous)
        IconButton(icon: icon, size: size, iconSize: iconSize, colour: theme.text, number: episode ? seconds : nil, feedback: feedback) {
            tapped()
            if episode {
                player.skip(by: Double(forward ? seconds : -seconds))
            } else if forward {
                player.next()
            } else {
                player.previous()
            }
        }
        .accessibilityLabel(Text(plain: label(episode: episode, seconds: seconds)))
        // A Jam guest can only skip once the host lets them
        .disabled(player.jam.map { !$0.isHost && !$0.permissions.contains(.control) } ?? false)
    }

    private func label(episode: Bool, seconds: Int) -> LocalizedStringResource {
        switch (episode, forward) {
        case (true, true): "Skip forward \(seconds) seconds"
        case (true, false): "Skip back \(seconds) seconds"
        case (false, true): "Next"
        case (false, false): "Previous"
        }
    }
}
