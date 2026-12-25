import SwiftUI
import YTMPlayback

/// One box of a `LyricFill`, a word or a dot
struct FillCell: Equatable {
    enum Style {
        case leftToRight, rightToLeft
        /// Brightens as one
        case whole
    }

    /// Room for glyphs reaching past the text's own bounds
    static let overhang: CGFloat = 32

    let box: CGRect
    let span: FillSpan
    let style: Style

    /// Every other line in a set of its own, as marks above and below neighbouring lines can share the same rows.
    /// Text on one line needs just the one
    static func words(_ layouts: Text.LayoutKey.Value, in space: GeometryProxy) -> [[FillCell]] {
        let lines = layouts.flatMap { text in
            // The last digits change as the list glides, which would build the fill again each frame
            let at = space[text.origin], origin = CGPoint(x: (at.x * 100).rounded() / 100, y: (at.y * 100).rounded() / 100)
            return text.layout.map { line in (box: line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y), x: origin.x, line: line) }
        }
        guard lines.count > 1 else { return [words(lines)] }
        return (0..<2).map { turn in words(stride(from: turn, to: lines.count, by: 2).map { lines[$0] }) }
    }

    /// Each run's box takes its share of the room between these lines, for accents, never reaching into another
    private static func words(_ lines: [(box: CGRect, x: CGFloat, line: Text.Layout.Line)]) -> [FillCell] {
        lines.indices.flatMap { i in
            let (box, x, line) = lines[i]
            let top = i > 0 ? (lines[i - 1].box.maxY + box.minY) / 2 : box.minY - box.height
            let bottom = i + 1 < lines.count ? (box.maxY + lines[i + 1].box.minY) / 2 : box.maxY + box.height
            let cells = line.map { run in
                let bounds = run.typographicBounds.rect
                return FillCell(
                    box: CGRect(x: x + bounds.minX, y: top, width: bounds.width, height: bottom - top),
                    span: run[SungWord.self]?.span ?? .lit,
                    style: run.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
                )
            }
            guard let left = cells.min(by: { $0.box.minX < $1.box.minX }), let right = cells.max(by: { $0.box.maxX < $1.box.maxX })
            else { return cells }
            // A glyph can reach past the line's ends, there it lights once its word is sung
            let margins = [(left.box.minX - overhang, left), (right.box.maxX, right)].map { x, cell in
                FillCell(box: CGRect(x: x, y: top, width: overhang, height: bottom - top), span: cell.span.after, style: .whole)
            }
            return cells + margins
        }
    }
}

/// Lights `content` as sung. Core Animation moves the fill, so the text isn't drawn again for each step.
struct LyricFill<Content: View>: View {
    /// Each lights a copy of the content with only its own lines drawn
    let sets: [[FillCell]]
    let end: Double
    let offset: Double
    let seekHold: SeekHold
    @ViewBuilder let content: (Int) -> Content

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var run = FillClock.Run.held(at: 0)

    private nonisolated struct Key: Equatable {
        let running: Bool
        let speed: Double
        let seek: Seek
        let presentations: Int
        let loop: ClosedRange<Double>?
        let remote: Bool
        let end: Double
    }

    var body: some View {
        let player = app.player
        let remote = player.casting != nil
        let key = Key(
            running: !offPage && !isBackgrounded && player.isPlaying && (remote || !player.isBuffering),
            // The receiver plays at 1x. Until it's joined the phone goes on at its own speed, and a rejoin only costs
            // one small correction
            speed: player.casting?.connected == true ? 1 : player.playbackSpeed, seek: player.lastSeek, presentations: player.presentations,
            loop: player.loop, remote: remote, end: end + offset
        )
        ZStack {
            ForEach(sets.indices, id: \.self) {
                MaskedFill(cells: sets[$0], run: run, offset: offset, content: content($0))
                    // Lines move between copies at once, even as a rotation animates
                    .transition(.identity)
            }
        }
        .onChange(of: key, initial: true) { run = .held(at: seekHold.time(for: player)) }
        .task(id: key) {
            guard key.running else { return }
            await FillClock.track(
                speed: key.speed, song: { seekHold.time(for: player) },
                isDone: { $0 >= key.end && TimedRows.canHoldFill(until: key.end, loop: key.loop, remote: remote) },
                show: { run = $0 }
            )
        }
    }
}

private struct MaskedFill<Content: View>: UIViewRepresentable {
    let cells: [FillCell]
    let run: FillClock.Run
    let offset: Double
    let content: Content

    func makeUIView(context: Context) -> FillView {
        FillView(content: configuration(context).makeContentView())
    }

    func updateUIView(_ view: FillView, context: Context) {
        (view.content as? any UIContentView)?.configuration = configuration(context)
        view.show(FillView.Fill(cells: cells, run: run, offset: offset))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FillView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    /// A hosting view that keeps the environment around it
    private func configuration(_ context: Context) -> some UIContentConfiguration {
        UIHostingConfiguration { content.environment(\.self, context.environment) }.margins(.all, 0)
    }
}

private final class FillView: UIView {
    struct Fill: Equatable {
        let cells: [FillCell]
        let run: FillClock.Run
        let offset: Double
    }

    let content: UIView
    /// Dim all over, with a solid layer for each cell sung
    private let dimmed = CALayer()
    private var fill: Fill?

    init(content: UIView) {
        self.content = content
        super.init(frame: .zero)
        addSubview(content)
        dimmed.backgroundColor = UIColor.black.withAlphaComponent(SungFill.dim).cgColor
        layer.mask = dimmed
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        content.frame = bounds
        let room = bounds.insetBy(dx: -FillCell.overhang, dy: -FillCell.overhang)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimmed.frame = room
        dimmed.bounds.origin = room.origin
        CATransaction.commit()
    }

    /// Animations go as a view leaves its window
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { apply() }
    }

    func show(_ next: Fill) {
        guard next != fill else { return }
        fill = next
        apply()
    }

    private func apply() {
        guard let fill else { return }
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimmed.sublayers = fill.cells.map { layer(for: $0, in: fill, at: now) }
        CATransaction.commit()
    }

    private func layer(for cell: FillCell, in fill: Fill, at now: Double) -> CALayer {
        let sweeps = cell.style != .whole, rtl = cell.style == .rightToLeft
        let property = sweeps ? "locations" : "opacity"
        func value(_ fraction: Double) -> Any { sweeps ? SungFill.edges(at: fraction) : fraction }

        let lit = CAGradientLayer()
        lit.frame = cell.box
        lit.colors = [UIColor.black.cgColor, (sweeps ? UIColor.clear : .black).cgColor]
        lit.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
        lit.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
        // The nudge moves the words, not the song
        let run = fill.run.later(by: -fill.offset)
        lit.setValue(value(cell.span.fraction(at: run.time(at: now))), forKey: property)
        guard let motion = cell.span.motion(in: run, at: now) else { return lit }
        let sweep = CAKeyframeAnimation(keyPath: property)
        // Where the soft edge has come in whole and where it starts to leave
        let turns = [0, SungFill.edge / (1 + SungFill.edge), 1 / (1 + SungFill.edge), 1]
        sweep.keyTimes = turns.map { NSNumber(value: $0) }
        sweep.values = turns.map(value)
        sweep.beginTime = dimmed.convertTime(motion.begin, from: nil)
        // None would mean the default quarter second
        sweep.duration = max(motion.length, 0.001)
        // Stays once done, as the layer itself only knows where the fill was when built
        sweep.fillMode = .both
        sweep.isRemovedOnCompletion = false
        sweep.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        lit.add(sweep, forKey: property)
        return lit
    }
}
