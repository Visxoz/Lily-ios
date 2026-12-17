import SwiftUI
import YTMCore

/// Outside the playhead's timeline, so it redraws only when the curve changes
struct ReplayCurveView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let curve = app.player.markers?.replays
        ReplayShape(intensities: curve?.intensities ?? [])
            .fill(theme.ink.opacity(0.12))
            .opacity(curve == nil ? 0 : 1)
            .animation(Theme.normal, value: curve)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .loadsMarkers()
    }
}

extension View {
    /// The playing song's, only while on page and in the foreground
    func loadsMarkers() -> some View {
        modifier(MarkersLoad())
    }
}

private struct MarkersLoad: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.offPage) private var offPage

    func body(content: Content) -> some View {
        let player = app.player
        // Uploads and local user files have no YouTube heatmap or chapters
        let trackID: String? = if !offPage, !isBackgrounded, let track = player.current,
            !track.isUpload, !player.files.holds(track.id)
        {
            track.id
        } else {
            nil
        }
        content.onChange(of: trackID, initial: true) {
            if $1 != nil { player.loadMarkers() }
        }
    }
}

/// The player's button, or with `inMenu` its menu item
struct BestPartButton: View {
    var inMenu = false

    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let peak = player.markers?.replays?.peak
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
