import SwiftUI
import YTMCore

/// Words tagged to fill as sung, built once not every tick
struct SungText {
    let text: Text
    let end: Double

    init(_ plain: String, words: [Lyrics.Word]) {
        if words.isEmpty {
            text = Text(plain)
        } else {
            let tagged = words.map { Text(verbatim: $0.text).customAttribute(SungWord(start: $0.start, end: $0.end)) }
            text = Text(joining: tagged).accessibilityLabel(plain)
        }
        end = words.reduce(0.0) { max($0, $1.start, $1.end) }
    }

    /// Capped at `end`, so a sung line holds through a gap
    func at(_ time: Double) -> some View {
        text.textRenderer(SungFill(time: min(time, end)))
    }
}

nonisolated struct SungWord: TextAttribute {
    let start: Double
    let end: Double

    /// How much of the word has been sung by `time`; one without length lights once it starts.
    func fraction(at time: Double) -> Double {
        end > start ? min(max((time - start) / (end - start), 0), 1) : time >= start ? 1 : 0
    }
}

/// Draws each word dim, then lit from its start as far as it has been sung.
nonisolated struct SungFill: TextRenderer {
    static let dim = 0.5

    let time: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                let fraction = run[SungWord.self]?.fraction(at: time) ?? 1
                guard fraction < 1 else {
                    context.draw(run)
                    continue
                }
                var unsung = context
                unsung.opacity = Self.dim
                unsung.draw(run)
                if fraction > 0 {
                    let bounds = run.typographicBounds.rect
                    let width = bounds.width * fraction
                    // From the right in right-to-left scripts; thrice the run's height, so accents are not cut.
                    let lit = CGRect(
                        x: run.layoutDirection == .rightToLeft ? bounds.maxX - width : bounds.minX, y: bounds.minY - bounds.height,
                        width: width, height: bounds.height * 3)
                    var sung = context
                    sung.clip(to: Path(lit))
                    sung.draw(run)
                }
            }
        }
    }
}
