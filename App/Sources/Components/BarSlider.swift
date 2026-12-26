import SwiftUI

/// Driven from outside: `changed` follows the finger, `committed` takes where it was let go, and
/// the owner passes the value back.
struct BarSlider: View {
    /// From 0 to 1.
    let value: Double
    /// From 0 to 1, drawn lighter behind `value`.
    var buffered = 0.0
    /// Ascending, between 0 and 1, each cut as a gap in the bar
    var marks: [Double] = []
    /// Read by VoiceOver in place of the percentage.
    var valueText: String?
    /// Between 0 and 1, tinted with a tick at each edge
    var loop: ClosedRange<Double>?
    /// One swipe of VoiceOver's adjust.
    var step = 0.05
    /// Moved by a sideways drag alone, from where it was, so a scroll or tap on it changes nothing
    var inScrollView = false
    /// A sideways drag the system took over, to be forgotten
    var cancelled: () -> Void = {}
    let changed: (Double) -> Void
    let committed: (Double) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var width: CGFloat = 0
    @State private var dragging = false
    /// Where a sideways drag began
    @State private var start: Double?
    /// Whether a finger is on the bar; reset by SwiftUI when a scroll around the bar takes the touch over, which never
    /// ends the drag.
    @GestureState private var touching = false

    /// The bar sits halfway down it
    static let touchHeight: CGFloat = 32
    static let barHeight: CGFloat = 4
    private static let knob: CGFloat = 12
    private static let percentFormat = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))

    var body: some View {
        let shown = min(max(value, 0), 1)
        Group {
            if marks.isEmpty {
                bar(shown)
            } else {
                // Clipped rather than masked, cutting chapter gaps without an offscreen pass
                bar(shown).clipShape(Gaps(marks: marks))
            }
        }
        // So a slider that does nothing doesn't look as if it would.
        .opacity(isEnabled ? 1 : 0.4)
        .animation(Theme.fast, value: isEnabled)
        .overlay(alignment: .leading) {
            Circle()
                .fill(theme.text)
                .shadow(color: dragging ? theme.shadow : .clear, radius: dragging ? 2 : 0)
                .frame(width: Self.knob, height: Self.knob)
                .offset(x: width * shown - Self.knob / 2)
                .opacity(dragging ? 1 : 0)
                .animation(Theme.fast, value: dragging)
        }
        .frame(maxWidth: .infinity, minHeight: Self.touchHeight)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .gesture(drag, isEnabled: isEnabled && !inScrollView)
        .overlay {
            if inScrollView { Color.clear.contentShape(Rectangle()).gesture(sidewaysDrag(from: shown)) }
        }
        // A drag taken over by a scroll is let go where it was, so the bar and its owner never stay mid-drag.
        .onChange(of: touching) { _, touching in
            guard !touching, dragging else { return }
            dragging = false
            committed(shown)
        }
        .accessibilityElement()
        .accessibilityValue(valueText.map { Text($0) } ?? Text(shown, format: Self.percentFormat))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: committed(min(shown + step, 1))
            case .decrement: committed(max(shown - step, 0))
            @unknown default: break
            }
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { gesture in
                dragging = true
                changed(fraction(at: gesture.location.x))
            }
            .onEnded { gesture in
                dragging = false
                committed(fraction(at: gesture.location.x))
            }
    }

    private func sidewaysDrag(from shown: Double) -> SidewaysPan {
        SidewaysPan(
            begins: { _, _ in isEnabled },
            cancelled: {
                start = nil
                dragging = false
                cancelled()
            },
            moved: { x in
                let from = start ?? shown
                start = from
                dragging = true
                changed(fraction(at: from * width + x))
            },
            ended: { x, _ in
                let from = start ?? shown
                start = nil
                dragging = false
                committed(fraction(at: from * width + x))
            }
        )
    }

    private func bar(_ shown: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(theme.ink.opacity(0.19))
            Capsule()
                .fill(theme.ink.opacity(0.16))
                .scaleEffect(x: min(max(buffered, 0), 1), anchor: .leading)
            Capsule()
                .fill(dragging ? theme.accent : theme.text)
                // Scaled rather than resized, so a moving bar never lays out.
                .scaleEffect(x: shown, anchor: .leading)
            if let loop {
                // Over the fill, so the part already played still shows it
                Rectangle()
                    .fill(theme.accent.opacity(0.35))
                    .frame(width: width * (loop.upperBound - loop.lowerBound))
                    .overlay(alignment: .leading) { Rectangle().fill(theme.accent).frame(width: 2) }
                    .overlay(alignment: .trailing) { Rectangle().fill(theme.accent).frame(width: 2) }
                    .offset(x: width * loop.lowerBound)
            }
        }
        .frame(height: Self.barHeight)
    }

    private func fraction(at x: CGFloat) -> Double {
        width > 0 ? min(max(x / width, 0), 1) : 0
    }
}

/// The bar's stretches between marks, the gaps left out
private nonisolated struct Gaps: Shape {
    let marks: [Double]

    private static let gap: CGFloat = 2

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX
        for mark in marks {
            let cut = rect.minX + rect.width * mark - Self.gap / 2
            // Marks closer than a gap share one
            if cut > x { path.addRect(CGRect(x: x, y: rect.minY, width: cut - x, height: rect.height)) }
            x = max(x, cut + Self.gap)
        }
        if rect.maxX > x { path.addRect(CGRect(x: x, y: rect.minY, width: rect.maxX - x, height: rect.height)) }
        return path
    }
}
