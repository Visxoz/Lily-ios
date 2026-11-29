import SwiftUI
import YTMPlayback

/// Begins only on a mostly sideways move, and never shared, so it can't scroll the page or pager or close the sheet
struct SidewaysPan: UIGestureRecognizerRepresentable {
    /// Whether a move at that velocity may begin from that many points across the nearest scroll view
    var begins: (_ velocity: CGPoint, _ from: CGFloat) -> Bool = { _, _ in true }
    let moved: (CGFloat) -> Void
    /// The distance across and the speed in points per second
    let ended: (CGFloat, _ velocity: CGFloat) -> Void

    /// `x` held back more the further it goes, so it never quite reaches `reach`
    static func resisted(_ x: CGFloat, within reach: CGFloat) -> CGFloat {
        x * reach / (reach + abs(x))
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, begins: begins)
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
        default: ended(0, 0)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// The page's own space, which on iPhone Duo's inner display starts beside the column of tabs, not the window's
        let converter: SidewaysPan.CoordinateSpaceConverter
        var begins: (CGPoint, CGFloat) -> Bool

        init(converter: SidewaysPan.CoordinateSpaceConverter, begins: @escaping (CGPoint, CGFloat) -> Bool) {
            self.converter = converter
            self.begins = begins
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

extension PlayerController {
    /// Skips the way a sideways swipe went, left to the next song, answering whether it carried far enough
    func skip(swiped x: CGFloat, velocity: CGFloat) -> Bool {
        // A flick's resting point at normal deceleration, skipping only the way it was dragged
        let travel = x + velocity / 2
        guard abs(travel) > 100, travel.sign == x.sign else { return false }
        if travel < 0 { next() } else { previous() }
        return true
    }
}
