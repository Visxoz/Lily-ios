import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// Story-wide single artwork tier per canonical key so live views and export share one download
    @Entry var storyArtworkTiers: [String: Int] = [:]
    /// Pre-resolved slide artwork keyed by canonical artwork key for synchronous share export
    @Entry var storyExportImages: [String: CGImage]? = nil
    /// Freezes motion and hides interactive chrome during ImageRenderer snapshots
    @Entry var storyStaticExport = false
    /// True under Low Power Mode or thermal pressure so one-shot springs settle immediately
    @Entry var storySavingPower = false
    /// False while offline so artwork slots stay on local caches without waiting on the wire
    @Entry var storyOnline = true
    /// True on compact stage heights such as iPhone SE or unfolded Duo halves so slides tighten vertical rhythm
    @Entry var storyCompactHeight = false

    /// Story motion lands immediately for exports, Reduce Motion and power saving
    var storyInstant: Bool {
        StoryMotion.isInstant(
            staticExport: storyStaticExport,
            reduceMotion: accessibilityReduceMotion,
            savingPower: storySavingPower
        )
    }

    /// Tighter slide rhythm on short stages and large text, exports always set storyCompactHeight
    var storyCompact: Bool { storyCompactHeight || dynamicTypeSize >= .xxLarge }
}

extension View {
    /// Monospaced SF Pro stamp for dates, catalogue ranks and dial labels
    func storyTelemetry(_ size: CGFloat = 12, weight: Font.Weight = .semibold) -> some View {
        scaledFont(size, weight: weight)
            .fontDesign(.monospaced)
            .monospacedDigit()
    }

    /// Tabular display figure scaled cleanly with Dynamic Type and gentle single-line shrink
    func storyStat(_ size: CGFloat, weight: Font.Weight = .heavy) -> some View {
        scaledFont(size, weight: weight)
            .tracking(size * -0.02)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.55)
    }

    /// Sculptural tight-tracked display number with an optional soft ambient colour glow
    func storyHeroNumber(_ size: CGFloat, glow: Color? = nil) -> some View {
        scaledFont(size, weight: .heavy)
            .tracking(size * -0.03)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .shadow(color: glow?.opacity(0.42) ?? .clear, radius: glow == nil ? 0 : 18, y: 4)
    }

    /// Lightweight one-shot entrance spring that skips straight to rest when storyInstant is active
    func storyEntrance(step: Int, shown: Bool) -> some View {
        modifier(StoryEntrance(step: step, shown: shown))
    }

    /// Frosted tinted surface panel with a crisp top-lit gradient rim tuned for dark and light slides
    func storyCardSurface(
        palette: StorySlidePalette,
        cornerRadius: CGFloat = 18,
        accentRim: Bool = false
    ) -> some View {
        modifier(StoryCardSurface(palette: palette, cornerRadius: cornerRadius, accentRim: accentRim))
    }

    /// Shared frosted, tinted or accent-gradient capsule backing for Replay badges and telemetry pills
    func storyPillSurface(
        palette: StorySlidePalette,
        style: StoryPillStyle = .translucent,
        glow: Bool = false
    ) -> some View {
        modifier(StoryPillSurface(palette: palette, style: style, glow: glow))
    }

    /// Speaks a padded rank stamp as its plain number, so VoiceOver says "2" rather than "zero two"
    func storyRankAccessibility(_ rank: Int) -> some View {
        accessibilityElement(children: .ignore).accessibilityLabel(rank.formatted())
    }
}

/// Shared visual treatments for decorative Replay capsule pills
enum StoryPillStyle {
    case translucent
    case tinted
    case accent
}

/// Two-tone editorial display headline stacking crisp primary copy over an accented emphasis phrase
struct StoryHeadline: View {
    let primary: LocalizedStringResource
    let emphasis: LocalizedStringResource
    let size: CGFloat
    let palette: StorySlidePalette

    var body: some View {
        Text(joining: [
            Text(plain: primary).foregroundStyle(palette.text),
            Text(verbatim: "\n"),
            Text(plain: emphasis).foregroundStyle(palette.accent),
        ])
        .pageTitle(size)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Kicker over a gradient page title, shared by the Top Songs, Artists and Albums slides
struct StorySlideTitle: View {
    let icon: Icon
    let kicker: LocalizedStringResource
    let title: LocalizedStringResource
    let palette: StorySlidePalette
    var centred = false

    @Environment(\.storyCompact) private var compact

    var body: some View {
        VStack(alignment: centred ? .center : .leading, spacing: compact ? 4 : 6) {
            StoryKicker(icon: icon, text: kicker, colour: palette.accent)
            Text(plain: title)
                .pageTitle(compact ? 30 : 34)
                .foregroundStyle(palette.headlineGradient)
                .multilineTextAlignment(centred ? .center : .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.52)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

/// Lays items out in rows of two so odd counts never leave an empty corner gap
struct StoryPairGrid<Item, Cell: View>: View {
    let items: [Item]
    let spacing: CGFloat
    @ViewBuilder let cell: (Int, Item) -> Cell

    var body: some View {
        VStack(spacing: spacing) {
            ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { start in
                HStack(spacing: spacing) {
                    ForEach(start..<min(start + 2, items.count), id: \.self) { index in
                        cell(index, items[index])
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Solid tint dot inside a soft halo, used as a colour key
struct StoryGlowDot: View {
    let tint: Color
    let dot: CGFloat
    let glowRadius: CGFloat
    let glowOpacity: Double

    var body: some View {
        ZStack {
            StoryRadialGlow(color: tint, radius: glowRadius, opacity: glowOpacity)
            Circle().fill(tint).frame(width: dot, height: dot)
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

/// Non-observable box holding one baked chart, rebuilt only when its size or data key changes
final class StoryBakeCache<Key: Equatable, Value> {
    private var baked: (key: Key, value: Value)?

    func resolve(_ key: Key, build: (Key) -> Value) -> Value {
        if let baked, baked.key == key { return baked.value }
        let value = build(key)
        baked = (key, value)
        return value
    }
}

/// Frosted surface modifier with top-lit border, respecting Reduce Transparency and Increase Contrast
private struct StoryCardSurface: ViewModifier {
    let palette: StorySlidePalette
    var cornerRadius: CGFloat = 18
    var accentRim = false

    @Environment(\.storyStaticExport) private var staticExport
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let opaque = !staticExport && reduceTransparency
        let highContrast = !staticExport && contrast == .increased
        content
            .background {
                shape
                    .fill(surfaceFill(opaque: opaque))
                    .shadow(
                        color: palette.isLightChrome ? palette.text.opacity(0.08) : .clear,
                        radius: palette.isLightChrome ? 14 : 0,
                        y: palette.isLightChrome ? 6 : 0
                    )
                    .overlay {
                        shape.strokeBorder(borderGradient(highContrast: highContrast), lineWidth: highContrast ? 1 : 0.5)
                    }
            }
    }

    private func surfaceFill(opaque: Bool) -> LinearGradient {
        if opaque {
            let solid = palette.isLightChrome ? palette.theme.panel : palette.theme.elevated.opacity(0.92)
            return LinearGradient(colors: [solid, solid], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if palette.isLightChrome {
            return LinearGradient(
                colors: [palette.theme.onColour.opacity(0.84), palette.theme.onColour.opacity(0.64)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        let topTint = accentRim ? palette.accent.opacity(0.14) : palette.theme.onColour.opacity(0.14)
        return LinearGradient(
            colors: [topTint, palette.theme.onColour.opacity(0.06)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func borderGradient(highContrast: Bool) -> LinearGradient {
        if highContrast {
            let edge = accentRim ? palette.accent.opacity(0.78) : palette.text.opacity(palette.isLightChrome ? 0.36 : 0.48)
            return LinearGradient(colors: [edge, edge], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if palette.isLightChrome {
            let lead = accentRim ? palette.accent.opacity(0.42) : palette.theme.onColour.opacity(0.95)
            return LinearGradient(colors: [lead, palette.text.opacity(0.14)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        let lead = accentRim ? palette.accent.opacity(0.55) : palette.theme.onColour.opacity(0.32)
        return LinearGradient(colors: [lead, palette.theme.onColour.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// Decorative capsule backing unifying translucent, tinted and accent-gradient pills
private struct StoryPillSurface: ViewModifier {
    let palette: StorySlidePalette
    let style: StoryPillStyle
    let glow: Bool

    @Environment(\.storyStaticExport) private var staticExport
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let opaque = !staticExport && reduceTransparency
        let highContrast = !staticExport && contrast == .increased
        content
            .background {
                Capsule()
                    .fill(fillStyle(opaque: opaque))
                    .shadow(
                        color: glow ? palette.glowColour.opacity(0.34) : .clear,
                        radius: glow ? 8 : 0,
                        y: glow ? 2 : 0
                    )
                    .overlay {
                        Capsule().strokeBorder(borderStyle(highContrast: highContrast), lineWidth: highContrast ? 1 : 0.5)
                    }
            }
    }

    private func fillStyle(opaque: Bool) -> LinearGradient {
        if opaque {
            let solid = palette.isLightChrome ? palette.theme.panel : palette.theme.elevated.opacity(0.92)
            return LinearGradient(colors: [solid, solid], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        switch style {
        case .translucent:
            return LinearGradient(colors: [palette.cardSurface, palette.cardSurface], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .tinted:
            let fill = palette.accent.opacity(0.16)
            return LinearGradient(colors: [fill, fill], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .accent:
            return LinearGradient(
                colors: [palette.accent.opacity(0.24), palette.secondaryAccent.opacity(0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func borderStyle(highContrast: Bool) -> LinearGradient {
        if highContrast {
            let edge = style == .translucent ? palette.text.opacity(palette.isLightChrome ? 0.36 : 0.48) : palette.accent.opacity(0.80)
            return LinearGradient(colors: [edge, edge], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        switch style {
        case .translucent:
            return LinearGradient(colors: [palette.hairline, palette.hairline], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .tinted:
            let edge = palette.accent.opacity(0.38)
            return LinearGradient(colors: [edge, edge], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .accent:
            return LinearGradient(colors: [palette.accent.opacity(0.52), palette.hairline], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// One-shot staggered opacity and vertical lift gated on storyInstant for zero idle frames
private struct StoryEntrance: ViewModifier {
    let step: Int
    let shown: Bool

    @Environment(\.storyInstant) private var instant

    func body(content: Content) -> some View {
        let visible = instant || shown
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : 14)
            .animation(StoryMotion.entrance(step: step, instant: instant), value: shown)
    }
}

/// Subtle half-point horizontal or vertical divider shared across Replay story slides
struct StoryHairline: View {
    let colour: Color
    var axis: Axis = .horizontal

    var body: some View {
        Rectangle()
            .fill(colour)
            .frame(width: axis == .vertical ? 0.5 : nil, height: axis == .horizontal ? 0.5 : nil)
            .accessibilityHidden(true)
    }
}

extension StoryHairline {
    init(axis: Axis = .horizontal, palette: StorySlidePalette) {
        colour = palette.hairline
        self.axis = axis
    }
}

/// Reusable uppercase section kicker with an optional Material Symbol icon
struct StoryKicker: View {
    var icon: Icon? = nil
    let text: LocalizedStringResource
    let colour: Color

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                IconView(icon: icon, size: 12, colour: colour)
            }
            Text(plain: text)
                .headerLabel(colour)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Cached locale-aware formatters shared across Replay Story slides
nonisolated enum StoryFormatting {
    private static let shortDateStyle = Date.FormatStyle().day().month(.abbreviated)
    private static let wideDateStyle = Date.FormatStyle().month(.wide).day()
    private static let minutesStyle = Duration.UnitsFormatStyle(
        allowedUnits: [.minutes],
        width: .abbreviated,
        zeroValueUnits: .show(length: 1)
    )
    private static let percentStyle: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
    private static let rankStyle: IntegerFormatStyle<Int> = .number.precision(.integerLength(2...))

    static func minutes(_ minutes: Int) -> String {
        Duration.seconds(max(minutes, 0) * 60).formatted(minutesStyle)
    }

    /// Compact uppercase date stamp such as 3 JAN
    static func shortDate(_ date: Date) -> String {
        date.formatted(shortDateStyle).localizedUppercase
    }

    /// Wide month and day stamp such as January 3
    static func wideDate(_ date: Date) -> String {
        date.formatted(wideDateStyle)
    }

    /// Zero-padded two-digit catalogue rank stamp such as 01, in the locale's digits
    static func rank(_ position: Int) -> String {
        position.formatted(rankStyle)
    }

    static func percent(_ share: Double) -> String {
        share.formatted(percentStyle)
    }

    /// Highlights play count in the slide accent and appends minutes only when listening time is recorded
    @MainActor
    static func playsAndMinutes(plays: Int, minutes: Int, palette: StorySlidePalette) -> Text {
        let playText = Text(verbatim: Formatting.plays(plays))
            .foregroundStyle(palette.accent)
        guard minutes > 0 else { return playText }
        let minuteText = Text(verbatim: " · \(Self.minutes(minutes))")
            .foregroundStyle(palette.textSecondary)
        return Text(joining: [playText, minuteText])
    }
}
