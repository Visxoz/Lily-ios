import SwiftUI
import YTMCore
import YTMPlayback

/// Non-observable scroll tracker so touching, scrolling and releasing never redraw the lyrics list
final class ScrollFollow {
    var phase = ScrollPhase.idle
    var following = true
    var resume: Task<Void, Never>?

    func scrolled(_ new: ScrollPhase, after delay: Duration, onResume: @escaping @MainActor () -> Void) {
        let byHand = phase == .interacting || phase == .decelerating
        phase = new
        switch new {
        case .interacting:
            following = false
            cancel()
        case .idle where byHand:
            resume?.cancel()
            resume = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, phase == .idle else { return }
                following = true
                onResume()
            }
        default:
            break
        }
    }

    func cancel() {
        resume?.cancel()
        resume = nil
    }
}

/// Cached per-song layout details so line advances never rescan Unicode scalars
final class LyricsMetaCache {
    struct Meta {
        let rightToLeft: Bool
        let breaks: [Bool]
        let interludes: [Range<Double>?]
        let translatedHere: Bool
    }

    /// Hebrew, Arabic, Syriac, Thaana, N'Ko and their presentation forms
    private static let rightToLeftScripts: [ClosedRange<UInt32>] = [0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC]
    /// Seconds a break must last for dots, as many files put a brief blank line between stanzas
    private static let minimumInterlude = 4.0

    private var cached: (lyrics: Lyrics, translatedOnly: Bool, translations: [String], meta: Meta)?

    func meta(for lyrics: Lyrics, translations: [String], translatedOnly: Bool) -> Meta {
        if let cached, cached.lyrics == lyrics, cached.translatedOnly == translatedOnly, cached.translations == translations {
            return cached.meta
        }
        let shown = translatedOnly && !translations.isEmpty ? translations : lyrics.lines
        let breaks = lyrics.lines.map(Lyrics.isBreak)
        let interludes: [Range<Double>?] = lyrics.lines.indices.map { index in
            guard lyrics.isSynced, breaks[index],
                  !lyrics.hasBackground || Lyrics.isBreak(lyrics.background[index])
            else { return nil }
            let start = lyrics.starts[index]
            let end = index + 1 < lyrics.starts.count ? lyrics.starts[index + 1] : lyrics.lineEnd(index)
            return end - start >= Self.minimumInterlude ? start..<end : nil
        }
        let built = Meta(
            rightToLeft: Self.readsRightToLeft(shown),
            breaks: breaks,
            interludes: interludes,
            translatedHere: !lyrics.hasTranslations && translations.contains { !$0.isEmpty }
        )
        cached = (lyrics, translatedOnly, translations, built)
        return built
    }

    /// Whether most lines' first letter is in a right-to-left script
    private static func readsRightToLeft(_ lines: [String]) -> Bool {
        var lettered = 0, rightToLeft = 0
        for line in lines {
            guard let letter = line.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { continue }
            lettered += 1
            if rightToLeftScripts.contains(where: { $0.contains(letter.value) }) { rightToLeft += 1 }
        }
        return rightToLeft * 2 > lettered
    }
}

/// Isolated so crossing the top edge during a 120 Hz scroll redraws only the top fade
struct LyricsFadeMask: ViewModifier {
    let margin: CGFloat

    @State private var underTop = false

    /// Taller than a line, so lines fade before the edge
    private static let topFadeHeight: CGFloat = 48
    private static let topFade = LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

    func body(content: Content) -> some View {
        content
            // Past the top padding, where the first line meets the edge
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > margin } action: {
                underTop = $1
            }
            // Only the lines fade, not the options or header
            .mask {
                VStack(spacing: 0) {
                    // Solid at rest, so the first line is clear
                    Self.topFade
                        .overlay { Color.black.opacity(underTop ? 0 : 1) }
                        .animation(Theme.normal, value: underTop)
                        .frame(height: Self.topFadeHeight)
                    SidePanel.fade
                }
            }
    }
}
