import SwiftUI
import YTMCore
import YTMPlayback

/// Words tagged to fill as sung, built once not every tick
struct SungText {
    let text: Text
    let end: Double
    private let words: [Lyrics.Word]

    init(_ plain: String, words: [Lyrics.Word]) {
        self.words = words
        if words.isEmpty {
            text = Text(plain)
            end = 0
        } else {
            let tagged = words.map { Text(verbatim: $0.text).customAttribute(SungWord(span: FillSpan(start: $0.start, end: $0.end))) }
            text = Text(joining: tagged).accessibilityLabel(plain)
            end = words.reduce(0.0) { max($0, $1.start, $1.end) }
        }
    }

    /// Capped at `end`, so a sung line holds through a gap. Nil draws nothing but takes the same room.
    /// `turn` draws only the even lines, 0, or the odd ones, 1
    func at(_ time: Double?, turn: Int? = nil) -> some View {
        text.textRenderer(SungFill(time: time.map { min($0, end) }, turn: turn))
    }

    /// Whether any word's fill differs between `previous` and a later `current`
    func changes(from previous: Double, to current: Double) -> Bool {
        let low = min(previous, end), high = min(current, end)
        return words.contains { word in
            if word.end > word.start {
                high > word.start && low < word.end
            } else {
                low < word.start && high >= word.start
            }
        }
    }
}

nonisolated struct SungWord: TextAttribute {
    let span: FillSpan
}

/// Draws each word dim, then lit from its start as far as it has been sung.
nonisolated struct SungFill: TextRenderer {
    static let dim = 0.5
    /// The fill's soft edge as a share of the word, so it neither pops in nor snaps off
    static let edge = 0.06

    let time: Double?
    let turn: Int?

    /// How far along the word the light starts to fade and is gone
    static func edges(at fraction: Double) -> [Double] {
        let lit = fraction * (1 + edge)
        return [max(0, lit - edge), min(1, lit)]
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard let time else { return }
        var unsung = context
        unsung.opacity = Self.dim
        for (index, line) in layout.enumerated() where turn == nil || index % 2 == turn {
            for run in line {
                let fraction = run[SungWord.self]?.span.fraction(at: time) ?? 1
                guard fraction < 1 else {
                    context.draw(run)
                    continue
                }
                unsung.draw(run)
                if fraction > 0 {
                    let bounds = run.typographicBounds.rect
                    // Thrice the run's height so accents are not cut, from the right in right-to-left scripts
                    let tall = CGRect(x: bounds.minX, y: bounds.minY - bounds.height, width: bounds.width, height: bounds.height * 3)
                    let rtl = run.layoutDirection == .rightToLeft
                    let edges = Self.edges(at: fraction)
                    let mask = Gradient(stops: [.init(color: .black, location: edges[0]), .init(color: .clear, location: edges[1])])
                    let box = Path(tall)
                    var sung = context
                    // Clip first so the offscreen mask layer covers only this word
                    sung.clip(to: box)
                    sung.clipToLayer {
                        $0.fill(
                            box,
                            with: .linearGradient(
                                mask, startPoint: CGPoint(x: rtl ? tall.maxX : tall.minX, y: tall.midY),
                                endPoint: CGPoint(x: rtl ? tall.minX : tall.maxX, y: tall.midY)))
                    }
                    sung.draw(run)
                }
            }
        }
    }
}
