import SwiftUI
import YTMCore

/// YouTube's most replayed curve rising to the scrubber's track, kept out of the playhead's timeline so it redraws only
/// as the curve changes, and asked for only while on screen, not off the pager's page nor with the phone locked
struct ReplayCurveView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.offPage) private var offPage

    var body: some View {
        let player = app.player
        let curve = player.replayCurve
        ReplayShape(intensities: curve?.intensities ?? [])
            .fill(theme.ink.opacity(0.12))
            .opacity(curve == nil ? 0 : 1)
            .animation(Theme.normal, value: curve)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: offPage || scenePhase == .background ? nil : player.current?.id, initial: true) {
                if $1 != nil { player.loadReplayCurve() }
            }
    }
}

/// The player's button, or with `inMenu` its menu's item, which a song without a best part leaves out
struct BestPartButton: View {
    var inMenu = false

    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let peak = player.replayCurve?.peak
        if inMenu {
            if let peak { Button(PlayerAction.bestPart.name) { player.seek(to: peak) } }
        } else {
            IconButton(icon: .trendingUp, size: 44, iconSize: 22) { if let peak { player.seek(to: peak) } }
                // Dimmed, not hidden, so the row doesn't shift as the curve arrives
                .disabled(peak == nil)
                .accessibilityLabel(PlayerAction.bestPart.name)
        }
    }
}

/// An area under the intensities, evenly spaced across the width
private nonisolated struct ReplayShape: Shape {
    let intensities: [Double]

    func path(in rect: CGRect) -> Path {
        Path { path in
            guard !intensities.isEmpty else { return }
            let step = rect.width / CGFloat(intensities.count)
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            for (index, value) in intensities.enumerated() {
                path.addLine(to: CGPoint(x: rect.minX + step * (CGFloat(index) + 0.5), y: rect.maxY - rect.height * value))
            }
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}
