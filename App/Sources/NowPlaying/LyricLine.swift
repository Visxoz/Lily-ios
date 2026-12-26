import SwiftUI
import YTMCore
import YTMPlayback

struct LyricLine: View, Equatable {
    let text: String
    /// Filled in as sung on the line being sung word by word, empty on the others
    let words: [Lyrics.Word]
    /// Each shown beneath the line unless empty.
    let romanised: String, translation: String
    /// Background vocals beneath the line, filled as it is
    let background: String, backgroundWords: [Lyrics.Word]
    /// A duet's second singer, on the trailing edge
    let trailing: Bool
    /// A synced break's span, drawn as dots that fill across it
    let interlude: Range<Double>?
    let lit: Bool
    /// Seconds the words fill later, earlier below zero
    let offset: Double
    let seekHold: SeekHold

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.words == rhs.words && lhs.romanised == rhs.romanised
            && lhs.translation == rhs.translation && lhs.background == rhs.background
            && lhs.backgroundWords == rhs.backgroundWords && lhs.trailing == rhs.trailing
            && lhs.interlude == rhs.interlude && lhs.lit == rhs.lit && lhs.offset == rhs.offset
            && lhs.seekHold === rhs.seekHold
    }

    var body: some View {
        let edge: Alignment = trailing ? .trailing : .leading
        VStack(alignment: edge.horizontal, spacing: 4) {
            Group {
                if let interlude {
                    // Only the lit break fills, and without motion it simply lights
                    Group {
                        if lit, !reduceMotion {
                            InterludeDots()
                                .hidden()
                                .overlay {
                                    filling(
                                        [InterludeDots.cells(over: interlude, rightToLeft: layoutDirection == .rightToLeft)],
                                        until: interlude.upperBound, edge: edge
                                    ) { _ in InterludeDots() }
                                }
                        } else {
                            InterludeDots()
                        }
                    }
                    // One element for the dots outside the clock so VoiceOver can still reach the break to seek
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Instrumental")
                } else if words.isEmpty, backgroundWords.isEmpty {
                    texts(Text(text), Text(background), alignment: edge.horizontal)
                } else {
                    sung(edge: edge)
                }
            }
            // Swapped at once as a line starts or ends, so its two forms never stand together mid-fade.
            .transition(.identity)
            if !romanised.isEmpty { extra(romanised) }
            if !translation.isEmpty { extra(translation) }
        }
        .multilineTextAlignment(trailing ? .trailing : .leading)
        .opacity(lit ? 1 : SungFill.dim)
        // A line filling in word by word dims its own unsung words, so it lights at once.
        .animation(words.isEmpty ? Theme.normal : nil, value: lit)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: edge)
        .contentShape(Rectangle())
    }

    private func sung(edge: Alignment) -> some View {
        let line = SungText(text, words: words)
        let behind = SungText(background, words: backgroundWords)
        // An unseen copy keeps the room and speaks to VoiceOver
        return texts(line.at(nil), behind.at(nil), alignment: edge.horizontal)
            .frame(maxWidth: .infinity, alignment: edge)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { space in
                    let sets = FillCell.words(layouts, in: space)
                    // The background's lines count on from the main text's
                    let above = layouts.first?.layout.count ?? 0
                    filling(sets, until: max(line.end, behind.end), edge: edge) { turn in
                        texts(
                            line.at(.infinity, turn: sets.count > 1 ? turn : nil),
                            behind.at(.infinity, turn: sets.count > 1 ? (above + turn) % 2 : nil), alignment: edge.horizontal
                        )
                    }
                }
            }
    }

    private func filling(
        _ sets: [[FillCell]], until end: Double, edge: Alignment, @ViewBuilder content: @escaping (Int) -> some View
    ) -> some View {
        LyricFill(sets: sets, end: end, offset: offset, seekHold: seekHold) { turn in
            content(turn)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func texts(_ line: some View, _ behind: some View, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            line
                .scaledFont(22, weight: .bold)
                .foregroundStyle(theme.text)
            if !background.isEmpty {
                behind
                    .scaledFont(18, weight: .bold)
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    private func extra(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(theme.textSecondary)
    }
}

/// Three dots, which light in turn across a break
private struct InterludeDots: View {
    @Environment(\.theme) private var theme

    private static let size: CGFloat = 10, spacing: CGFloat = 8, height: CGFloat = 28

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(0..<3, id: \.self) { _ in
                Circle()
                    .fill(theme.text)
                    .frame(width: Self.size, height: Self.size)
            }
        }
        .frame(height: Self.height)
    }

    static func cells(over span: Range<Double>, rightToLeft: Bool) -> [FillCell] {
        let third = (span.upperBound - span.lowerBound) / 3
        return (0..<3).map { dot in
            let start = span.lowerBound + Double(dot) * third
            return FillCell(
                box: CGRect(x: CGFloat(rightToLeft ? 2 - dot : dot) * (size + spacing), y: 0, width: size, height: height),
                span: FillSpan(start: start, end: start + third), style: .whole
            )
        }
    }
}
