import SwiftUI
import YTMCore

/// Music-native ambient backdrop motif paired with each Replay slide
nonisolated enum StoryMotifStyle: Equatable, Sendable {
    case acousticArcs
    case soundwaves
    case spectrumGrid
    case prismHalo
}

/// Curated jewel-tone and iridescent light-mode colour worlds for Replay story slides
nonisolated struct StorySlidePalette: Equatable, Sendable {
    /// Deep charcoal-indigo ink shared across light-mode Replay chrome and Listener Profile
    private static let lightInk = Color(rgb: RGB(r: 0.11, g: 0.08, b: 0.20))
    static let darkInk = Color(rgb: .white)
    static let lightEmblemSurface = Color(rgb: RGB(r: 0.99, g: 0.97, b: 1.00))
    private static let lightSecondary = Color(rgb: RGB(r: 0.30, g: 0.25, b: 0.42))

    private static let defaultChapterRamp: [RGB] = [
        RGB(r: 0.36, g: 0.95, b: 0.80), RGB(r: 1.00, g: 0.50, b: 0.58),
        RGB(r: 1.00, g: 0.80, b: 0.36), RGB(r: 0.54, g: 0.74, b: 1.00),
    ]

    /// True on the iridescent pearl light-mode Listener Profile slide
    let isLightChrome: Bool
    let theme: Theme
    /// Sixteen row-major sRGB stops driving the four by four stage mesh
    let mesh: [RGB]
    let motifStyle: StoryMotifStyle

    private let secondaryAccentRGB: RGB
    private let glowRGB: RGB
    private let chapterRamp: [RGB]

    var accent: Color { theme.accent }
    var secondaryAccent: Color { Color(rgb: secondaryAccentRGB) }

    var accentGradient: LinearGradient {
        LinearGradient(stops: [.init(color: accent, location: 0.08), .init(color: secondaryAccent, location: 0.92)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var headlineGradient: LinearGradient {
        LinearGradient(stops: [.init(color: text, location: 0), .init(color: text, location: 0.42), .init(color: accent, location: 1)], startPoint: .leading, endPoint: .trailing)
    }

    var text: Color { isLightChrome ? Self.lightInk : theme.text }
    var textSecondary: Color { isLightChrome ? Self.lightSecondary : theme.ink.opacity(0.76) }
    var hairline: Color { isLightChrome ? text.opacity(0.14) : theme.ink.opacity(0.18) }
    var cardSurface: Color { isLightChrome ? Color(rgb: .white).opacity(0.72) : Color(rgb: .white).opacity(0.09) }
    var barTrack: Color { isLightChrome ? text.opacity(0.12) : theme.ink.opacity(0.16) }
    var glowColour: Color { Color(rgb: glowRGB) }

    /// Vivid four-hue harmonic tint for listening chapters, dayparts and trait badges
    func chapterTint(index: Int) -> Color {
        Color(rgb: chapterRamp[index % chapterRamp.count])
    }

    /// Resolves the curated jewel-tone or pearl world with a subtle artwork accent infusion
    fileprivate static func resolved(for slide: ReplayStorySlide, artwork: ArtworkColours?, fallbackAccent: RGB) -> StorySlidePalette {
        let world = World.forSlide(slide)
        let vividArtwork = artwork?.vivid
        // Gently blend real artwork chroma without washing out each slide's signature hue
        let artworkHint = vividArtwork ?? (slide == .cover ? fallbackAccent : nil)
        let look: Look = world.isLightChrome ? .light : .black
        return StorySlidePalette(
            isLightChrome: world.isLightChrome, theme: Theme(look: look, accent: infuseAccent(world.accent, with: artworkHint, light: world.isLightChrome)),
            mesh: infuseMesh(world.mesh, with: vividArtwork, light: world.isLightChrome), motifStyle: world.motifStyle,
            secondaryAccentRGB: infuseAccent(world.secondaryAccent, with: artworkHint, light: world.isLightChrome, weight: 0.14),
            glowRGB: infuseGlow(world.glow, with: vividArtwork, light: world.isLightChrome), chapterRamp: world.chapterRamp
        )
    }

    /// Canonical cover URL driving each slide's subtle artwork colour infusion
    static func anchorArtworkURL(for slide: ReplayStorySlide, story: ReplayYearStory) -> String? {
        switch slide {
        case .cover, .totals, .consistency, .rhythm, .persona, .finale: yearAnchor(in: story)
        case .firstPlay: story.openingTrack?.thumbnail ?? yearAnchor(in: story)
        case .topSongs: story.topSongs.first?.thumbnail ?? yearAnchor(in: story)
        case .topArtists: story.topArtists.first?.thumbnail ?? yearAnchor(in: story)
        case .topAlbums: story.topAlbums.first?.thumbnail ?? yearAnchor(in: story)
        case .monthlyArc: busiestMonthAnchor(in: story) ?? yearAnchor(in: story)
        case .biggestDay: story.biggestDay?.topTrack?.thumbnail ?? yearAnchor(in: story)
        }
    }

    private static func yearAnchor(in story: ReplayYearStory) -> String? {
        story.topSongs.first?.thumbnail ?? story.topAlbums.first?.thumbnail ?? story.collageThumbnails.first
    }

    private static func busiestMonthAnchor(in story: ReplayYearStory) -> String? {
        story.busiestMonthIndex.flatMap { story.months[$0].topTrack?.thumbnail }
    }

    /// Blends up to eighteen percent of vibrant cover colour into the accent while guarding contrast
    private static func infuseAccent(_ base: RGB, with artwork: RGB?, light: Bool, weight: Double = 0.18) -> RGB {
        guard let artwork else { return base }
        let target = light ? ArtworkPalette.readable(artwork, look: .light) : artwork.mixed(with: .white, weight: 0.68)
        let mixed = base.mixed(with: target, weight: 1 - weight)
        return light ? ArtworkPalette.readable(mixed, look: .light) : mixed
    }

    /// Nudges stage spotlight bloom gently towards the artwork hue on dark jewel slides
    private static func infuseGlow(_ base: RGB, with artwork: RGB?, light: Bool) -> RGB {
        guard let artwork else { return base }
        let weight = light ? 0.14 : 0.22
        let tinted = light ? artwork.mixed(with: .white, weight: 0.45) : artwork
        return base.mixed(with: tinted, weight: 1 - weight)
    }

    /// Infuses focal mesh cells with roughly twenty percent artwork warmth while keeping corners rich
    private static func infuseMesh(_ mesh: [RGB], with artwork: RGB?, light: Bool) -> [RGB] {
        guard let artwork else { return mesh }
        let tint = light ? artwork.mixed(with: .white, weight: 0.18) : artwork.mixed(with: .black, weight: 0.56)
        return mesh.enumerated().map { index, cell in
            let row = index / ArtworkPalette.meshEdge
            let col = index % ArtworkPalette.meshEdge
            let isFocal = (row == 1 || row == 2) && (col == 1 || col == 2)
            let weight = light ? (isFocal ? 0.08 : 0.04) : (isFocal ? 0.20 : 0.12)
            return cell.mixed(with: tint, weight: 1 - weight)
        }
    }

    private struct World {
        let isLightChrome: Bool
        let motifStyle: StoryMotifStyle
        let accent: RGB
        let secondaryAccent: RGB
        let glow: RGB
        let chapterRamp: [RGB]
        let mesh: [RGB]

        private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> RGB { RGB(r: r, g: g, b: b) }

        private static func dark(
            motif: StoryMotifStyle, accent: RGB, secondary: RGB, glow: RGB,
            ramp: [RGB] = StorySlidePalette.defaultChapterRamp,
            tl: RGB, tr: RGB, bloom: RGB, mid: RGB, deep: RGB
        ) -> World {
            let row0 = [tl, tl.mixed(with: bloom, weight: 0.48), tr.mixed(with: bloom, weight: 0.52), tr]
            let row1 = [tl.mixed(with: mid, weight: 0.45), bloom, bloom.mixed(with: mid, weight: 0.62), tr.mixed(with: deep, weight: 0.55)]
            let row2 = [mid.mixed(with: deep, weight: 0.62), mid, bloom.mixed(with: deep, weight: 0.42), deep.mixed(with: mid, weight: 0.72)]
            let row3 = [deep.mixed(with: mid, weight: 0.68), deep.mixed(with: bloom, weight: 0.74), deep, deep.mixed(with: tl, weight: 0.80)]
            return World(isLightChrome: false, motifStyle: motif, accent: accent, secondaryAccent: secondary, glow: glow, chapterRamp: ramp, mesh: row0 + row1 + row2 + row3)
        }

        static func forSlide(_ slide: ReplayStorySlide) -> World {
            switch slide {
            case .cover:
                dark(motif: .prismHalo, accent: rgb(0.96, 0.58, 0.88), secondary: rgb(0.68, 0.50, 1.00), glow: rgb(0.88, 0.28, 0.72), tl: rgb(0.14, 0.06, 0.30), tr: rgb(0.36, 0.10, 0.44), bloom: rgb(0.58, 0.14, 0.48), mid: rgb(0.34, 0.10, 0.52), deep: rgb(0.06, 0.04, 0.16))
            case .totals:
                dark(motif: .soundwaves, accent: rgb(0.36, 0.88, 1.00), secondary: rgb(0.48, 0.68, 1.00), glow: rgb(0.14, 0.66, 0.96), tl: rgb(0.05, 0.16, 0.48), tr: rgb(0.05, 0.34, 0.62), bloom: rgb(0.08, 0.40, 0.74), mid: rgb(0.05, 0.30, 0.52), deep: rgb(0.03, 0.08, 0.24))
            case .firstPlay:
                dark(motif: .acousticArcs, accent: rgb(1.00, 0.66, 0.62), secondary: rgb(1.00, 0.46, 0.64), glow: rgb(0.90, 0.28, 0.42), tl: rgb(0.30, 0.05, 0.16), tr: rgb(0.48, 0.14, 0.24), bloom: rgb(0.62, 0.18, 0.30), mid: rgb(0.46, 0.14, 0.22), deep: rgb(0.16, 0.03, 0.10))
            case .topSongs:
                dark(motif: .soundwaves, accent: rgb(0.94, 0.56, 1.00), secondary: rgb(1.00, 0.42, 0.80), glow: rgb(0.76, 0.24, 0.94), tl: rgb(0.18, 0.07, 0.50), tr: rgb(0.42, 0.10, 0.58), bloom: rgb(0.54, 0.14, 0.68), mid: rgb(0.30, 0.10, 0.56), deep: rgb(0.09, 0.04, 0.26))
            case .topArtists:
                dark(motif: .spectrumGrid, accent: rgb(1.00, 0.82, 0.42), secondary: rgb(1.00, 0.62, 0.26), glow: rgb(0.92, 0.56, 0.14), tl: rgb(0.22, 0.11, 0.05), tr: rgb(0.40, 0.20, 0.06), bloom: rgb(0.54, 0.30, 0.08), mid: rgb(0.36, 0.18, 0.06), deep: rgb(0.13, 0.07, 0.04))
            case .topAlbums:
                dark(motif: .acousticArcs, accent: rgb(0.44, 0.96, 0.76), secondary: rgb(0.24, 0.84, 0.68), glow: rgb(0.12, 0.74, 0.52), tl: rgb(0.03, 0.22, 0.16), tr: rgb(0.06, 0.36, 0.28), bloom: rgb(0.08, 0.44, 0.34), mid: rgb(0.05, 0.30, 0.24), deep: rgb(0.02, 0.12, 0.10))
            case .monthlyArc:
                dark(motif: .soundwaves, accent: rgb(0.40, 0.96, 0.88), secondary: rgb(0.36, 0.78, 1.00), glow: rgb(0.14, 0.78, 0.76), tl: rgb(0.03, 0.20, 0.30), tr: rgb(0.06, 0.38, 0.44), bloom: rgb(0.08, 0.44, 0.48), mid: rgb(0.05, 0.28, 0.40), deep: rgb(0.03, 0.11, 0.20))
            case .biggestDay:
                dark(motif: .acousticArcs, accent: rgb(1.00, 0.70, 0.44), secondary: rgb(1.00, 0.42, 0.42), glow: rgb(0.94, 0.32, 0.20), tl: rgb(0.40, 0.05, 0.13), tr: rgb(0.54, 0.16, 0.12), bloom: rgb(0.64, 0.20, 0.14), mid: rgb(0.46, 0.11, 0.14), deep: rgb(0.20, 0.04, 0.08))
            case .rhythm:
                dark(motif: .spectrumGrid, accent: rgb(0.62, 0.80, 1.00), secondary: rgb(0.72, 0.62, 1.00), glow: rgb(0.34, 0.52, 0.98), ramp: [rgb(0.66, 0.62, 1.00), rgb(1.00, 0.80, 0.44), rgb(0.42, 0.88, 1.00), rgb(0.98, 0.54, 0.82)], tl: rgb(0.07, 0.09, 0.28), tr: rgb(0.12, 0.18, 0.46), bloom: rgb(0.18, 0.26, 0.58), mid: rgb(0.12, 0.14, 0.42), deep: rgb(0.05, 0.06, 0.20))
            case .consistency:
                dark(motif: .soundwaves, accent: rgb(0.86, 0.66, 1.00), secondary: rgb(0.98, 0.50, 0.82), glow: rgb(0.68, 0.28, 0.86), tl: rgb(0.22, 0.06, 0.34), tr: rgb(0.38, 0.10, 0.46), bloom: rgb(0.48, 0.15, 0.54), mid: rgb(0.34, 0.10, 0.42), deep: rgb(0.12, 0.04, 0.22))
            case .persona:
                // Iridescent pearl light-mode world for Listener Profile
                World(
                    isLightChrome: true, motifStyle: .prismHalo,
                    accent: rgb(0.58, 0.15, 0.62), secondaryAccent: rgb(0.34, 0.20, 0.78), glow: rgb(0.84, 0.56, 0.94),
                    chapterRamp: [rgb(0.66, 0.16, 0.64), rgb(0.18, 0.40, 0.82), rgb(0.82, 0.26, 0.36), rgb(0.08, 0.56, 0.48)],
                    mesh: [
                        rgb(0.98, 0.95, 0.99), rgb(0.93, 0.87, 0.99), rgb(0.98, 0.91, 0.95), rgb(0.99, 0.95, 0.92),
                        rgb(0.93, 0.91, 0.99), rgb(0.99, 0.97, 1.00), rgb(0.95, 0.88, 0.98), rgb(0.99, 0.92, 0.94),
                        rgb(0.90, 0.94, 0.99), rgb(0.96, 0.92, 0.99), rgb(0.99, 0.94, 0.95), rgb(0.98, 0.92, 0.89),
                        rgb(0.93, 0.95, 0.99), rgb(0.94, 0.90, 0.98), rgb(0.97, 0.92, 0.96), rgb(0.99, 0.96, 0.93),
                    ]
                )
            case .finale:
                World(
                    isLightChrome: false, motifStyle: .prismHalo,
                    accent: rgb(0.98, 0.64, 0.92), secondaryAccent: rgb(1.00, 0.74, 0.58), glow: rgb(0.88, 0.30, 0.74),
                    chapterRamp: StorySlidePalette.defaultChapterRamp,
                    mesh: [
                        rgb(0.10, 0.07, 0.28), rgb(0.36, 0.12, 0.48), rgb(0.56, 0.14, 0.50), rgb(0.24, 0.08, 0.38),
                        rgb(0.20, 0.09, 0.44), rgb(0.58, 0.16, 0.52), rgb(0.60, 0.20, 0.42), rgb(0.38, 0.12, 0.36),
                        rgb(0.14, 0.08, 0.34), rgb(0.42, 0.14, 0.46), rgb(0.56, 0.22, 0.34), rgb(0.30, 0.11, 0.28),
                        rgb(0.07, 0.05, 0.20), rgb(0.18, 0.07, 0.28), rgb(0.28, 0.10, 0.26), rgb(0.12, 0.06, 0.20),
                    ]
                )
            }
        }
    }
}

/// Off-main artwork palette cache providing instant Frame 0 fallbacks without lookahead invalidation
@Observable
final class StoryPaletteCache {
    private var activeVersion = 0
    @ObservationIgnored private var activeAnchorKey: String?
    @ObservationIgnored private var entries: [String: ArtworkColours] = [:]
    @ObservationIgnored private var generation: UInt64 = 0

    /// Marks which canonical cover URL drives the active slide so lookahead warming never invalidates the stage
    func setActiveAnchor(_ url: String?) {
        activeAnchorKey = url.flatMap { $0.isEmpty ? nil : ImagePipeline.canonicalKey($0) }
    }

    func colours(for url: String?) -> ArtworkColours? {
        guard let url, !url.isEmpty else { return nil }
        return entries[ImagePipeline.canonicalKey(url)]
    }

    /// Returns extracted slide colours if warm, else a deterministic fallback so Frame 0 never stalls
    func palette(for slide: ReplayStorySlide, story: ReplayYearStory, fallbackAccent: RGB) -> StorySlidePalette {
        _ = activeVersion
        let anchor = StorySlidePalette.anchorArtworkURL(for: slide, story: story)
        return StorySlidePalette.resolved(for: slide, artwork: colours(for: anchor), fallbackAccent: fallbackAccent)
    }

    /// Extracts colours off-main, from the caller's bitmap when it already decoded one
    private func warm(url: String, preferredEdge: Int, image: CGImage?, online: Bool) async {
        let key = ImagePipeline.canonicalKey(url)
        guard !url.isEmpty, entries[key] == nil, !Task.isCancelled else { return }
        let currentGeneration = generation
        let edge = min(ImagePipeline.canonicalEdge(for: preferredEdge), ImagePipeline.cardEdge)
        // Sampling needs only a sixteen-pixel grid, so any size in memory will do
        var cover = image ?? ImagePipeline.shared.cachedImage(for: url, atLeast: edge, orSmaller: true)
        if cover == nil {
            cover = await StoryArtworkPrefetcher.resolveSingleBitmap(url: url, pixelEdge: edge, online: online)
        }
        guard let bitmap = cover, !Task.isCancelled else { return }
        let colours = await ArtworkColours.of(bitmap)
        // First result wins, so another tier finishing later never shifts the tint
        guard !Task.isCancelled, generation == currentGeneration, entries[key] == nil else { return }
        entries[key] = colours
        if key == activeAnchorKey { activeVersion &+= 1 }
    }

    /// Warms a slide's anchor cover using its single-tier story budget and returns the resolved palette
    @discardableResult
    func warm(
        slide: ReplayStorySlide, story: ReplayYearStory, plan: [String: Int],
        fallbackAccent: RGB = Theme.lily, image: CGImage? = nil, online: Bool
    ) async -> StorySlidePalette {
        if let anchor = StorySlidePalette.anchorArtworkURL(for: slide, story: story) {
            let edge = plan[ImagePipeline.canonicalKey(anchor)] ?? ImagePipeline.smallEdge
            await warm(url: anchor, preferredEdge: edge, image: image, online: online)
        }
        return palette(for: slide, story: story, fallbackAccent: fallbackAccent)
    }

    /// Drops cached colours and any extraction still pending when the story closes
    func clear() {
        generation &+= 1
        entries.removeAll()
        activeAnchorKey = nil
        activeVersion &+= 1
    }
}
