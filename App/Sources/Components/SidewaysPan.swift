import SwiftUI
import YTMPlayback

/// Never shared unless `besidePans`, so a sideways move can't also scroll or close the sheet
struct SidewaysPan: UIGestureRecognizerRepresentable {
    /// Whether to begin, given velocity and points across the nearest scroll view
    var begins: (_ velocity: CGPoint, _ from: CGFloat) -> Bool = { _, _ in true }
    /// Runs beside a list's own swipes and scrolling
    var besidePans = false
    /// Runs instead of `ended` when the system takes the drag over, as for a call
    var cancelled: (() -> Void)?
    let moved: (CGFloat) -> Void
    /// The distance across and the speed in points per second
    let ended: (CGFloat, _ velocity: CGFloat) -> Void

    /// `x` held back more the further it goes, so it never quite reaches `reach`
    static func resisted(_ x: CGFloat, within reach: CGFloat) -> CGFloat {
        x * reach / (reach + abs(x))
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, begins: begins, besidePans: besidePans)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.begins = begins
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let x = pan.translation(in: nil).x
        switch pan.state {
        case .began, .changed: moved(x)
        case .ended: ended(x, pan.velocity(in: nil).x)
        default: if let cancelled { cancelled() } else { ended(0, 0) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Page space, which on the Duo's inner display starts beside the tab column
        let converter: SidewaysPan.CoordinateSpaceConverter
        var begins: (CGPoint, CGFloat) -> Bool
        let besidePans: Bool

        init(converter: SidewaysPan.CoordinateSpaceConverter, begins: @escaping (CGPoint, CGFloat) -> Bool, besidePans: Bool) {
            self.converter = converter
            self.begins = begins
            self.besidePans = besidePans
        }

        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            besidePans && other is UIPanGestureRecognizer
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: nil)
            // Where the finger came down, as it has moved by now
            let from = converter.location(in: .scrollView).x - pan.translation(in: nil).x
            return abs(velocity.x) > abs(velocity.y) && begins(velocity, from)
        }
    }
}

extension View {
    /// A button counts a finger lifted anywhere inside it as a tap, so a sideways move along a row takes its touch over
    func ignoresSidewaysTaps() -> some View {
        gesture(SidewaysPan(besidePans: true, moved: { _ in }, ended: { _, _ in }))
    }
}

extension PlayerController {
    /// Left skips to the next song, true if the swipe carried far enough
    func skip(swiped x: CGFloat, velocity: CGFloat) -> Bool {
        // A flick's resting point at normal deceleration, skipping only the way it was dragged
        let travel = x + velocity / 2
        guard abs(travel) > 100, travel.sign == x.sign else { return false }
        if travel < 0 { next() } else { previous() }
        return true
    }
}
