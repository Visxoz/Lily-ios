import SwiftUI
import YTMCore

struct StoryMasthead: View {
    let year: Int
    let showSubtitle: Bool
    let palette: StorySlidePalette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "LILY")
                .scaledFont(12, weight: .heavy)
                .tracking(1.4)
                .foregroundStyle(palette.text)
                .fixedSize(horizontal: true, vertical: false)
            if showSubtitle {
                Text("Replay \(String(year))")
                    .scaledFont(14, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.text.opacity(palette.isLightChrome ? 0.66 : 0.76))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct StoryGlassPill: View {
    let icon: Icon
    let title: LocalizedStringResource
    var busy = false
    var tint: Color?
    let ink: Color
    var feedback: SensoryFeedback? = .skip
    var prominent = false
    let action: () -> Void

    var body: some View {
        let iconSize: CGFloat = prominent ? 17 : 16
        FeedbackButton(feedback: feedback, action: action) {
            HStack(spacing: prominent ? 8 : 7) {
                if busy {
                    ProgressView()
                        .tint(ink)
                        .controlSize(.small)
                        .frame(width: iconSize, height: iconSize)
                } else {
                    IconView(icon: icon, size: iconSize, colour: ink)
                }
                Text(plain: title)
                    .scaledFont(prominent ? 15 : 14, weight: prominent ? .bold : .semibold)
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, prominent ? 6 : 0)
            .storyGlassCapsule(tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(plain: title))
    }
}

struct StoryGlassCircle: View {
    let icon: Icon
    let accessibilityLabel: LocalizedStringResource
    let iconSize: CGFloat
    let ink: Color
    let feedback: SensoryFeedback?
    let action: () -> Void

    var body: some View {
        FeedbackButton(feedback: feedback, action: action) {
            IconView(icon: icon, size: iconSize, colour: ink)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(plain: accessibilityLabel))
    }
}

extension View {
    func storyGlassCapsule(tint: Color? = nil) -> some View {
        modifier(StoryGlassCapsuleModifier(tint: tint))
    }
}

private struct StoryGlassCapsuleModifier: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        let base = content
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        if let tint {
            base.glassEffect(.regular.tint(tint.opacity(0.28)).interactive(), in: Capsule())
        } else {
            base.glassEffect(.regular.interactive(), in: Capsule())
        }
    }
}

/// Offline-safe cover slot showing export bitmaps, cached or live artwork, or a theme-tinted monogram fallback
struct StoryArtworkSlot: View {
    let url: String?
    var title = ""
    let size: CGFloat
    var cornerRadius: CGFloat = 12
    var circular = false
    var tier: Int = ImagePipeline.cardEdge
    var shadow = true
    var glow: Color?
    var borderColour: Color?
    var borderWidth: CGFloat = 0.5

    @Environment(\.theme) private var theme
    @Environment(\.storyArtworkTiers) private var artworkTiers
    @Environment(\.storyExportImages) private var exportImages
    @Environment(\.storyStaticExport) private var staticExport
    @Environment(\.storyOnline) private var online
    @Environment(\.displayScale) private var displayScale
    @State private var offlineLoaded: (key: String, image: CGImage)?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: circular ? size / 2 : cornerRadius, style: .continuous)
        let effectiveTier = resolvedTier
        let offlineKey = offlineLoadKey(effectiveTier: effectiveTier)
        Group {
            if let image = staticOrOfflineImage(effectiveTier: effectiveTier, offlineKey: offlineKey) {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .scaledToFill()
            } else if let url, !staticExport, online {
                // Single live online branch keeps ArtworkImage mounted so palette warming never snaps a fade-in
                ArtworkImage(url: url, edge: size, pixelEdge: effectiveTier)
                    .background(theme.highlight)
            } else {
                monogram
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay { shape.strokeBorder(borderColour ?? theme.ink.opacity(0.16), lineWidth: borderWidth) }
        .background { backingShadow(shape: shape) }
        .task(id: offlineKey) { await loadOfflineCover(effectiveTier: effectiveTier, key: offlineKey) }
        .onDisappear { offlineLoaded = nil }
        .accessibilityHidden(true)
    }

    private var resolvedTier: Int {
        url.flatMap { artworkTiers[ImagePipeline.canonicalKey($0)] } ?? tier
    }

    private func offlineLoadKey(effectiveTier: Int) -> String? {
        guard !staticExport, !online, let url else { return nil }
        return "\(effectiveTier):\(ImagePipeline.canonicalKey(url))"
    }

    /// Resolves export and offline bitmaps synchronously without swapping out the live online branch
    private func staticOrOfflineImage(effectiveTier: Int, offlineKey: String?) -> CGImage? {
        guard let url else { return nil }
        if let image = exportImages?[ImagePipeline.canonicalKey(url)] { return image }
        if staticExport {
            return ImagePipeline.shared.cachedImage(for: url, atLeast: effectiveTier, orSmaller: true)
        }
        guard !online else { return nil }
        if let offlineLoaded, offlineLoaded.key == offlineKey {
            return offlineLoaded.image
        }
        return ImagePipeline.shared.cachedImage(for: url, atLeast: effectiveTier, orSmaller: true)
    }

    private func loadOfflineCover(effectiveTier: Int, key: String?) async {
        guard let key, let url else {
            offlineLoaded = nil
            return
        }
        if offlineLoaded?.key != key { offlineLoaded = nil }
        if ImagePipeline.shared.cachedImage(for: url, atLeast: effectiveTier, orSmaller: false) != nil { return }
        var decoded = await ImagePipeline.shared.cachedOnDisk(for: url, pixelEdge: effectiveTier, allowStale: true)
        if decoded == nil, effectiveTier > ImagePipeline.smallEdge, !Task.isCancelled,
            ImagePipeline.shared.cachedImage(for: url, atLeast: effectiveTier, orSmaller: true) == nil
        {
            decoded = await ImagePipeline.shared.cachedOnDisk(for: url, pixelEdge: ImagePipeline.smallEdge, allowStale: true)
        }
        guard !Task.isCancelled, let decoded else { return }
        offlineLoaded = (key: key, image: decoded)
    }

    @ViewBuilder
    private func backingShadow(shape: RoundedRectangle) -> some View {
        ZStack {
            if let glow {
                StoryRadialGlow(color: glow, radius: size * 0.72, opacity: 0.30)
            }
            if shadow {
                shape
                    .fill(theme.elevated)
                    .shadow(color: theme.shadowSoft, radius: min(14, size * 0.1), y: min(8, size * 0.06))
                    // The glow is wider than the cover, and the shape would otherwise grow to match it
                    .frame(width: size, height: size)
            }
        }
    }

    private var monogram: some View {
        let gradient = LinearGradient.diagonal(theme.accent.opacity(0.65), theme.elevated)
        return ZStack {
            gradient
            if let initial = fallbackInitial {
                Text(verbatim: initial)
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(theme.onColour.opacity(0.92))
            } else {
                IconView(icon: .note, size: size * 0.36, colour: theme.onColour.opacity(0.85))
            }
        }
    }

    private var fallbackInitial: String? {
        guard let character = title.first(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return String(character).localizedUppercase
    }
}

/// Accent-gradient number one pill shared by hero spotlights across Top Songs, Artists and Albums
struct StoryRankBadge: View {
    let palette: StorySlidePalette
    let size: CGFloat
    var icon: Icon?

    var body: some View {
        let fontSize = max(10, size * 0.46)
        HStack(spacing: 4) {
            if let icon {
                IconView(icon: icon, size: max(9, fontSize - 1), colour: palette.theme.textInverse)
            }
            Text(verbatim: StoryFormatting.rank(1))
                .storyTelemetry(fontSize, weight: .bold)
                .foregroundStyle(palette.theme.textInverse)
        }
        .padding(.horizontal, max(8, size * 0.38))
        .frame(minHeight: size)
        .background {
            Capsule()
                .fill(palette.accentGradient)
                .shadow(color: palette.glowColour.opacity(0.45), radius: 7, y: 2)
                .overlay {
                    Capsule().strokeBorder(palette.text.opacity(0.32), lineWidth: 0.5)
                }
        }
        .storyRankAccessibility(1)
    }
}

/// Frosted offset sleeve card tucked behind hero artwork for layered depth with RTL-aware tilt
struct StoryEchoSleeve: View {
    let size: CGFloat
    let cornerRadius: CGFloat
    let palette: StorySlidePalette
    let offsetX: CGFloat
    let offsetY: CGFloat
    let rotation: Double
    let shown: Bool
    var fade = false

    @Environment(\.storyInstant) private var instant
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        let settled = instant || shown
        let direction: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(palette.cardSurface)
            .overlay {
                shape.strokeBorder(palette.accent.opacity(0.34), lineWidth: 0.75)
            }
            .frame(width: size, height: size)
            .rotationEffect(.degrees(settled ? rotation * Double(direction) : 0))
            .offset(x: settled ? offsetX * direction : 0, y: settled ? offsetY : 0)
            .opacity(fade && !settled ? 0 : 1)
            .animation(instant ? nil : .spring(duration: 0.64, bounce: 0.14).delay(0.14), value: shown)
            .accessibilityHidden(true)
    }
}

extension ReplayStorySlide {
    var menuTitle: LocalizedStringResource {
        switch self {
        case .cover: "Cover"
        case .totals: "Time listened"
        case .firstPlay: "First spin"
        case .topSongs: "Top songs"
        case .topArtists: "Top artists"
        case .topAlbums: "Top albums"
        case .monthlyArc: "Month by month"
        case .biggestDay: "Longest session"
        case .rhythm: "Listening clock"
        case .consistency: "Consistency"
        case .persona: "Listener profile"
        case .finale: "Replay summary"
        }
    }
}
