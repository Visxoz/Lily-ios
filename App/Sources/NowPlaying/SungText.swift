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
    /// The fill's soft edge as a share of the word, so it neither pops in nor snaps off
    private static let edge = 0.06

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
                    // Thrice the run's height, so accents are not cut; from the right in right-to-left scripts.
                    let tall = CGRect(x: bounds.minX, y: bounds.minY - bounds.height, width: bounds.width, height: bounds.height * 3)
                    let rtl = run.layoutDirection == .rightToLeft
                    let lit = fraction * (1 + Self.edge)
                    let mask = Gradient(stops: [.init(color: .black, location: max(0, lit - Self.edge)), .init(color: .clear, location: min(1, lit))])
                    var sung = context
                    sung.clipToLayer {
                        $0.fill(
                            Path(tall),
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
