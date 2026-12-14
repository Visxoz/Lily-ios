import SwiftUI
import YTMCore

/// Layered zero-hertz stage backdrop combining a four by four mesh, spotlight bloom, vector motif and micro-grain
struct StoryBackdrop: View {
    private static let meshEdge = ArtworkPalette.meshEdge
    private static let meshPoints = (0..<(meshEdge * meshEdge)).map { cell in
        SIMD2(Float(cell % meshEdge), Float(cell / meshEdge)) / Float(meshEdge - 1)
    }

    let palette: StorySlidePalette
    var showTexture = true

    @Environment(\.storyInstant) private var instant

    var body: some View {
        ZStack {
            MeshGradient(
                width: Self.meshEdge,
                height: Self.meshEdge,
                points: Self.meshPoints,
                colors: resolvedMesh.map(Color.init(rgb:))
            )
            stageBloom
            if showTexture {
                StoryBackdropMotif(palette: palette)
                    .id(palette.motifStyle)
                    .transition(.opacity)
                StoryMicroGrain(isLight: palette.isLightChrome)
            }
        }
        .animation(instant ? nil : .easeInOut(duration: StoryMotion.backdropDuration), value: palette)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var stageBloom: some View {
        if palette.isLightChrome {
            RadialGradient(
                colors: [palette.theme.onColour.opacity(0.42), palette.theme.onColour.opacity(0.14), palette.theme.onColour.opacity(0)],
                center: UnitPoint(x: 0.5, y: 0.28), startRadius: 12, endRadius: 340
            )
            RadialGradient(
                colors: [palette.glowColour.opacity(0.22), palette.glowColour.opacity(0.06), palette.glowColour.opacity(0)],
                center: UnitPoint(x: 0.85, y: 0.14), startRadius: 8, endRadius: 280
            )
        } else {
            RadialGradient(
                colors: [palette.glowColour.opacity(0.28), palette.glowColour.opacity(0.09), palette.glowColour.opacity(0)],
                center: UnitPoint(x: 0.52, y: 0.30), startRadius: 14, endRadius: 350
            )
            LinearGradient(
                stops: [
                    .init(color: palette.theme.panel.opacity(0.22), location: 0),
                    .init(color: palette.theme.panel.opacity(0.02), location: 0.38),
                    .init(color: palette.theme.panel.opacity(0.32), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
    }

    /// Guarantees sixteen stops even if a custom palette hands over fewer cells
    private var resolvedMesh: [RGB] {
        let count = Self.meshEdge * Self.meshEdge
        return palette.mesh.count == count ? palette.mesh : StorySlidePalette.fallbackMesh(for: palette.theme)
    }
}

/// Pre-baked music-native ambient vector motif cached lazily inside Canvas for zero invalidation churn
private struct StoryBackdropMotif: View {
    private nonisolated struct Key: Equatable, Sendable {
        let style: StoryMotifStyle
        let width: Int
        let height: Int
    }

    private nonisolated struct Baked {
        let key: Key
        let primary: Path
        let secondary: Path
        let accent: Path
    }

    /// Reference cache box avoids writing @State during draw while keeping Frame 0 synchronous for export
    private final class MotifCache {
        var baked: Baked?
    }

    let palette: StorySlidePalette

    @State private var cache = MotifCache()

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let key = Key(style: palette.motifStyle, width: Int(size.width.rounded()), height: Int(size.height.rounded()))
            let paths: Baked
            if let cached = cache.baked, cached.key == key {
                paths = cached
            } else {
                let built = Self.bake(key: key, size: size)
                cache.baked = built
                paths = built
            }
            let ink = palette.text
            context.stroke(paths.primary, with: .color(ink.opacity(palette.isLightChrome ? 0.08 : 0.085)), lineWidth: 0.9)
            context.stroke(paths.secondary, with: .color(ink.opacity(palette.isLightChrome ? 0.045 : 0.048)), lineWidth: 0.7)
            context.stroke(paths.accent, with: .color(palette.accent.opacity(palette.isLightChrome ? 0.16 : 0.15)), lineWidth: 1.0)
        }
    }

    private nonisolated static func bake(key: Key, size: CGSize) -> Baked {
        switch key.style {
        case .acousticArcs: bakeAcousticArcs(key: key, in: size)
        case .soundwaves: bakeSoundwaves(key: key, in: size)
        case .spectrumGrid: bakeSpectrumGrid(key: key, in: size)
        case .prismHalo: bakePrismHalo(key: key, in: size)
        }
    }

    private nonisolated static func bakeAcousticArcs(key: Key, in size: CGSize) -> Baked {
        var primary = Path()
        var secondary = Path()
        var accent = Path()
        let span = max(size.width, size.height)
        let topRight = CGPoint(x: size.width * 1.06, y: size.height * 0.12)
        for index in 0..<8 {
            let radius = span * (0.24 + Double(index) * 0.052)
            if index == 2 {
                accent.addCircle(center: topRight, radius: radius)
            } else if index.isMultiple(of: 2) {
                primary.addCircle(center: topRight, radius: radius)
            } else {
                secondary.addCircle(center: topRight, radius: radius)
            }
        }
        let bottomLeft = CGPoint(x: -size.width * 0.12, y: size.height * 0.92)
        for index in 0..<5 {
            secondary.addCircle(center: bottomLeft, radius: span * (0.20 + Double(index) * 0.055))
        }
        return Baked(key: key, primary: primary, secondary: secondary, accent: accent)
    }

    private nonisolated static func bakeSoundwaves(key: Key, in size: CGSize) -> Baked {
        var primary = Path()
        var secondary = Path()
        var accent = Path()
        let bands: [(yFrac: Double, amp: Double, cycles: Double, phase: Double, bucket: Int)] = [
            (0.16, 16, 1.5, 0.3, 1), (0.20, 24, 1.2, 1.2, 0), (0.24, 18, 1.7, 2.4, 2),
            (0.76, 22, 1.3, 0.8, 0), (0.81, 15, 1.8, 1.9, 1), (0.86, 20, 1.1, 3.1, 2),
        ]
        let steps = 48
        for band in bands {
            var wave = Path()
            let baseY = size.height * band.yFrac
            for step in 0...steps {
                let frac = Double(step) / Double(steps)
                let angle = frac * band.cycles * Double.pi * 2 + band.phase
                let point = CGPoint(x: size.width * frac, y: baseY + sin(angle) * band.amp + cos(angle * 0.5) * (band.amp * 0.35))
                if step == 0 { wave.move(to: point) } else { wave.addLine(to: point) }
            }
            if band.bucket == 2 {
                accent.addPath(wave)
            } else if band.bucket == 0 {
                primary.addPath(wave)
            } else {
                secondary.addPath(wave)
            }
        }
        return Baked(key: key, primary: primary, secondary: secondary, accent: accent)
    }

    private nonisolated static func bakeSpectrumGrid(key: Key, in size: CGSize) -> Baked {
        var primary = Path()
        var secondary = Path()
        var accent = Path()
        let centre = CGPoint(x: size.width * 0.5, y: size.height * 0.44)
        let baseRadius = min(size.width, size.height) * 0.24
        for ring in 0..<6 {
            let radius = baseRadius * (0.75 + Double(ring) * 0.36)
            if ring == 2 {
                accent.addCircle(center: centre, radius: radius)
            } else if ring.isMultiple(of: 2) {
                primary.addCircle(center: centre, radius: radius)
            } else {
                secondary.addCircle(center: centre, radius: radius)
            }
        }
        let inner = baseRadius * 0.72
        let outer = baseRadius * 2.55
        for ray in 0..<12 {
            let angle = Double(ray) * (Double.pi / 6)
            secondary.move(to: CGPoint(x: centre.x + cos(angle) * inner, y: centre.y + sin(angle) * inner))
            secondary.addLine(to: CGPoint(x: centre.x + cos(angle) * outer, y: centre.y + sin(angle) * outer))
        }
        return Baked(key: key, primary: primary, secondary: secondary, accent: accent)
    }

    private nonisolated static func bakePrismHalo(key: Key, in size: CGSize) -> Baked {
        var primary = Path()
        var secondary = Path()
        var accent = Path()
        let minEdge = min(size.width, size.height)
        let crown = CGPoint(x: size.width * 0.5, y: size.height * 0.34)
        accent.addCircle(center: crown, radius: minEdge * 0.44)
        primary.addCircle(center: crown, radius: minEdge * 0.60)
        secondary.addCircle(center: crown, radius: minEdge * 0.78)
        let orbital = CGPoint(x: size.width * 0.86, y: size.height * 0.16)
        primary.addCircle(center: orbital, radius: minEdge * 0.30)
        secondary.addCircle(center: orbital, radius: minEdge * 0.42)
        return Baked(key: key, primary: primary, secondary: secondary, accent: accent)
    }
}

/// Static tiled monochrome micro-grain texture in native BGRA8888 for direct Metal upload
private struct StoryMicroGrain: View {
    private static let tileImage: CGImage? = makeTile(edge: 128)

    let isLight: Bool

    var body: some View {
        if let tile = Self.tileImage {
            Image(decorative: tile, scale: 1)
                .resizable(resizingMode: .tile)
                .opacity(isLight ? 0.022 : 0.032)
        }
    }

    /// Generates a deterministic power-of-two monochrome stipple tile once per app session
    private nonisolated static func makeTile(edge: Int) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: edge * edge * 4)
        var seed: UInt64 = 0x517cc1b727220a95
        for index in 0..<(edge * edge) {
            seed ^= seed >> 12
            seed ^= seed << 25
            seed ^= seed >> 27
            let value = UInt8((seed &* 2_685_821_657_736_338_717) >> 56)
            let offset = index * 4
            bytes[offset] = value
            bytes[offset + 1] = value
            bytes[offset + 2] = value
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        return CGImage(
            width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: edge * 4,
            space: space, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

/// Soft circular radial halo whose falloff matches its frame radius so edges never hard-clip
struct StoryRadialGlow: View {
    let color: Color
    let radius: CGFloat
    var opacity: Double = 0.28
    var secondary: Color? = nil
    var startRadius: CGFloat = 0

    var body: some View {
        let diameter = radius * 2
        let stops: [Color] = if let secondary {
            [color.opacity(opacity), secondary.opacity(opacity * 0.4), color.opacity(0)]
        } else {
            [color.opacity(opacity), color.opacity(opacity * 0.35), color.opacity(0)]
        }
        Circle()
            .fill(
                RadialGradient(
                    colors: stops,
                    center: .center,
                    startRadius: min(startRadius, radius),
                    endRadius: radius
                )
            )
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)
    }
}

/// Luminous glass prism medallion framing each listener profile icon
struct StoryPersonaEmblem: View {
    var size: CGFloat = 80
    let accent: Color
    var secondaryAccent: Color? = nil
    let icon: Icon
    var isLight = false

    var body: some View {
        let trailingAccent = secondaryAccent ?? accent
        ZStack {
            StoryRadialGlow(
                color: accent,
                radius: size * 0.62,
                opacity: isLight ? 0.24 : 0.34,
                secondary: trailingAccent,
                startRadius: size * 0.15
            )
            Canvas { context, canvasSize in
                let edge = min(canvasSize.width, canvasSize.height)
                guard edge > 1 else { return }
                let centre = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let radius = edge / 2

                let outerRadius = radius * 0.94
                let outerRect = CGRect(x: centre.x - outerRadius, y: centre.y - outerRadius, width: outerRadius * 2, height: outerRadius * 2)
                let surface = isLight ? StorySlidePalette.lightEmblemSurface : StorySlidePalette.darkEmblemSurface
                context.fill(Path(ellipseIn: outerRect), with: .color(surface.opacity(isLight ? 0.72 : 0.64)))
                context.stroke(
                    Path(ellipseIn: outerRect),
                    with: .linearGradient(
                        Gradient(colors: [accent.opacity(isLight ? 0.50 : 0.62), trailingAccent.opacity(isLight ? 0.26 : 0.34)]),
                        startPoint: CGPoint(x: outerRect.minX, y: outerRect.minY),
                        endPoint: CGPoint(x: outerRect.maxX, y: outerRect.maxY)
                    ),
                    lineWidth: 1.1
                )
                var innerRing = Path()
                innerRing.addCircle(center: centre, radius: radius * 0.78)
                context.stroke(innerRing, with: .color(accent.opacity(isLight ? 0.22 : 0.28)), lineWidth: 0.75)

                let coreRadius = radius * 0.62
                let coreRect = CGRect(x: centre.x - coreRadius, y: centre.y - coreRadius, width: coreRadius * 2, height: coreRadius * 2)
                context.fill(
                    Path(ellipseIn: coreRect),
                    with: .linearGradient(
                        Gradient(colors: [accent, trailingAccent]),
                        startPoint: CGPoint(x: coreRect.minX, y: coreRect.minY),
                        endPoint: CGPoint(x: coreRect.maxX, y: coreRect.maxY)
                    )
                )
                var coreRim = Path()
                coreRim.addCircle(center: centre, radius: coreRadius - 0.6)
                context.stroke(coreRim, with: .color(StorySlidePalette.darkInk.opacity(0.40)), lineWidth: 0.8)
            }
            IconView(icon: icon, size: size * 0.29, colour: StorySlidePalette.darkInk)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

nonisolated extension Path {
    /// Adds a rounded rectangle clamping radius to half the shorter edge so thin bars never distort
    mutating func addClampedRoundedRect(_ rect: CGRect, cornerRadius: CGFloat) {
        let clamped = max(0, min(cornerRadius, min(rect.width, rect.height) / 2))
        addRoundedRect(in: rect, cornerSize: CGSize(width: clamped, height: clamped))
    }

    /// Adds a circle centred at the given point without repeating bounding-box arithmetic
    mutating func addCircle(center: CGPoint, radius: CGFloat) {
        guard radius > 0 else { return }
        addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}

extension ReplayYearStory.PersonaKind {
    /// Native Lily Material Symbol icon matching each listener profile
    nonisolated var icon: Icon {
        switch self {
        case .nightOwl: .bedtime
        case .earlyBird: .sparkle
        case .obsessiveLooper: .repeatOne
        case .streakKeeper: .replay
        case .deepDiver: .radar
        case .albumDevotee: .album
        case .marathonListener: .clock
        case .explorer: .explore
        case .loyalist: .thumbUpFilled
        }
    }
}
