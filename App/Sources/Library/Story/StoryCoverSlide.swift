import SwiftUI
import YTMCore

/// Opening Record Crate slide with angled parallax sleeve columns and a luminous orchid Lily Replay lockup
struct StoryCoverSlide: View {
    let story: ReplayYearStory, palette: StorySlidePalette, shown: Bool

    @Environment(\.storyStaticExport) private var staticExport
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.storyCompact) private var compactLayout

    private var regularPad: Bool { !staticExport && Fold.isPad && horizontalSizeClass == .regular }
    private var deepVelvet: Color { palette.mesh.last.map(Color.init(rgb:)) ?? palette.theme.panel }
    private var twilightMid: Color { palette.mesh.indices.contains(9) ? Color(rgb: palette.mesh[9]) : palette.glowColour }

    var body: some View {
        let items = Array(story.artworks(for: .cover).prefix(16))
        ZStack(alignment: .bottom) {
            if items.isEmpty {
                EmptyCrateStage(palette: palette, staticExport: staticExport, compactLayout: compactLayout, regularPad: regularPad).accessibilityHidden(true)
            } else {
                CoverCrateCanvas(urls: items.map(\.url), keys: items.map(\.canonicalKey), palette: palette, staticExport: staticExport).accessibilityHidden(true)
            }
            vignetteOverlay.accessibilityHidden(true)
            lockup
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
    }

    /// Blends the upper sleeve wall into a glowing orchid-violet twilight bloom instead of flat black
    private var vignetteOverlay: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: deepVelvet.opacity(0.48), location: 0), .init(color: twilightMid.opacity(0.06), location: 0.16),
                .init(color: twilightMid.opacity(0.10), location: 0.46), .init(color: twilightMid.opacity(0.64), location: 0.63),
                .init(color: deepVelvet.opacity(0.88), location: 0.78), .init(color: deepVelvet.opacity(0.96), location: 1),
            ], startPoint: .top, endPoint: .bottom)
            RadialGradient(
                colors: [palette.glowColour.opacity(0.46), palette.secondaryAccent.opacity(0.22), palette.glowColour.opacity(0)],
                center: UnitPoint(x: 0.28, y: 0.74), startRadius: 12, endRadius: staticExport ? 250 : 340
            )
        }.ignoresSafeArea()
    }

    private var lockup: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                IconView(icon: .sparkle, size: 11, colour: palette.accent)
                Text("Lily Replay").headerLabel(palette.text)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .storyPillSurface(palette: palette, style: .accent, glow: true).storyEntrance(step: 0, shown: shown)
            Text(verbatim: String(story.year))
                .storyHeroNumber(compactLayout ? 82 : 94, glow: palette.glowColour)
                .foregroundStyle(palette.accentGradient).storyEntrance(step: 1, shown: shown)
            Text("A year of your music")
                .scaledFont(compactLayout ? 18 : 20, weight: .semibold).foregroundStyle(palette.text)
                .lineLimit(2).minimumScaleFactor(0.85)
                .shadow(color: deepVelvet.opacity(0.45), radius: 8, y: 2).storyEntrance(step: 2, shown: shown)
        }
        .frame(maxWidth: !compactLayout && regularPad ? 540 : .infinity, alignment: .leading).padding(.horizontal, 24)
        // Keeps comfortable clearance above the Start Replay pill live and above the footer on exports
        .padding(.bottom, staticExport ? 52 : (compactLayout ? 96 : 120))
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

/// Shared crate column geometry used by both the live cover wall and empty sleeve stage
private nonisolated struct CrateGridMetrics: Sendable {
    static let tileGap: CGFloat = 10, horizontalInset: CGFloat = 10, cornerRatio: CGFloat = 0.085, wideColumnThreshold: CGFloat = 560
    let columns: Int, tileSize: CGFloat, stride: CGFloat, cornerRadius: CGFloat

    init(width: CGFloat) {
        let count = width >= Self.wideColumnThreshold ? 5 : 3
        let side = (width - Self.horizontalInset * 2 - Self.tileGap * CGFloat(count - 1)) / CGFloat(count)
        (columns, tileSize, stride, cornerRadius) = (count, side, side + Self.tileGap, min(side * Self.cornerRatio, side / 2))
    }

    /// Rounds displayed tile pixel edge up to thirty-two pixel steps so minor resizes avoid re-baking
    func quantisedPixelEdge(scale: CGFloat) -> Int {
        guard tileSize > 8 else { return 0 }
        return min(max(((Int(ceil(tileSize * max(scale, 1))) + 31) / 32) * 32, 32), ImagePipeline.cardEdge)
    }

    static func makeContext(edge: Int) -> CGContext? {
        guard edge > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
    }
}

/// Glowing orchid layered sleeve stage shown when a library has no cover artwork
private struct EmptyCrateStage: View {
    let palette: StorySlidePalette, staticExport: Bool, compactLayout: Bool, regularPad: Bool

    var body: some View {
        let sleeveSize: CGFloat = compactLayout ? 136 : (regularPad ? 182 : 158)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let fill = LinearGradient(colors: [palette.secondaryAccent.opacity(0.30), palette.theme.panel.opacity(0.92)], startPoint: .topLeading, endPoint: .bottomTrailing)
        ZStack {
            Canvas { graphics, size in drawEmptyStage(in: &graphics, size: size) }.ignoresSafeArea()
            RadialGradient(
                colors: [palette.glowColour.opacity(0.38), palette.secondaryAccent.opacity(0.16), palette.glowColour.opacity(0)],
                center: UnitPoint(x: 0.5, y: 0.38), startRadius: 16, endRadius: staticExport ? 190 : 260
            ).ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: compactLayout ? 40 : 88)
                ZStack {
                    wing(shape, size: sleeveSize * 0.90, colour: palette.secondaryAccent, border: 0.28, angle: -8, x: -16, y: 6)
                    wing(shape, size: sleeveSize * 0.90, colour: palette.accent, border: 0.32, angle: 7, x: 16, y: 4)
                    ZStack {
                        shape.fill(fill).shadow(color: palette.glowColour.opacity(0.38), radius: 22, y: 8)
                        IconView(icon: .note, size: sleeveSize * 0.28, colour: palette.accent.opacity(0.90))
                        shape.strokeBorder(palette.accent.opacity(0.46), lineWidth: 0.75)
                    }.frame(width: sleeveSize, height: sleeveSize)
                }
                Spacer(minLength: compactLayout ? 200 : 280)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func wing(_ shape: RoundedRectangle, size: CGFloat, colour: Color, border: Double, angle: Double, x: CGFloat, y: CGFloat) -> some View {
        shape.fill(colour.opacity(0.14)).overlay { shape.strokeBorder(colour.opacity(border), lineWidth: 0.75) }
            .frame(width: size, height: size).rotationEffect(.degrees(angle)).offset(x: x, y: y)
    }

    private func drawEmptyStage(in graphics: inout GraphicsContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let metrics = CrateGridMetrics(width: size.width)
        if metrics.tileSize > 8 {
            let rows = Int(ceil(size.height / metrics.stride)) + 1
            var grid = Path()
            for column in 0..<metrics.columns {
                let x = CrateGridMetrics.horizontalInset + CGFloat(column) * metrics.stride
                let offset = column.isMultiple(of: 2) ? 0 : metrics.stride * 0.45
                for row in -1..<rows {
                    let y = CGFloat(row) * metrics.stride - offset
                    guard y + metrics.tileSize > 0, y < size.height else { continue }
                    grid.addClampedRoundedRect(CGRect(x: x, y: y, width: metrics.tileSize, height: metrics.tileSize), cornerRadius: metrics.cornerRadius)
                }
            }
            graphics.fill(grid, with: .color(palette.secondaryAccent.opacity(0.08)))
            graphics.stroke(grid, with: .color(palette.accent.opacity(0.12)), lineWidth: 0.5)
        }
        let centre = CGPoint(x: size.width * 0.52, y: size.height * 0.36)
        let maxRadius = max(size.width, size.height) * 0.52
        var (primaryRings, outerRings) = (Path(), Path())
        for step in 0..<7 {
            let radius = maxRadius * (0.24 + CGFloat(step) * 0.11)
            if step < 4 { primaryRings.addCircle(center: centre, radius: radius) } else { outerRings.addCircle(center: centre, radius: radius) }
        }
        graphics.stroke(primaryRings, with: .color(palette.accent.opacity(0.22)), lineWidth: 0.9)
        graphics.stroke(outerRings, with: .color(palette.secondaryAccent.opacity(0.13)), lineWidth: 0.75)
    }
}

/// Pixel edge and rim accent baked into the pre-rounded covers
private nonisolated struct CoverBake: Equatable, Sendable {
    let edge: Int, accent: RGB
}

/// Non-observable store holding pre-rounded cover bitmaps and the look they were baked with
private final class CoverWallStore {
    var keys: [String] = [], slots: [(image: CGImage?, rounded: Bool)] = [], baked: CoverBake? = nil, seeded = false

    func ensureSeeded(urls: [String], keys: [String]) {
        guard !seeded || self.keys != keys else { return }
        let cached = StoryArtworkPrefetcher.cachedCoverWallImages(urls: urls)
        (self.keys, slots, baked, seeded) = (keys, keys.map { (cached[$0], false) }, nil, true)
    }

    func clear(count: Int) { (slots, baked, seeded) = (Array(repeating: (nil, false), count: count), nil, false) }

    /// Drops private pre-rounded copies under memory pressure without immediately re-populating from cache
    func releasePreRounded() {
        for index in slots.indices where slots[index].rounded { slots[index] = (nil, false) }
        baked = nil
    }
}

/// Isolated single-Canvas leaf so pause toggles never re-diff the cover lockup or parent story host
private struct CoverCrateCanvas: View {
    private static let tiltDegrees: Double = -3.5, tiltRadians = 3.5 * Double.pi / 180
    /// Alternating column magnitudes in points per second, even columns drift up and odd drift down
    private static let speedsThree: [CGFloat] = [15, 11, 19], speedsFive: [CGFloat] = [15, 11, 19, 13, 17]

    private struct LoadKey: Equatable {
        let online: Bool, canLoad: Bool, bake: CoverBake, keys: [String]
    }

    let urls: [String], keys: [String], palette: StorySlidePalette, staticExport: Bool

    @Environment(StorySessionState.self) private var session: StorySessionState?
    @Environment(\.storyExportImages) private var exportImages
    @Environment(\.storyInstant) private var instant
    @Environment(\.storyOnline) private var online
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    @State private var clock = StoryPhaseClock()
    @State private var store = CoverWallStore()
    @State private var revision = 0
    @State private var targetPixelEdge = 0
    @State private var clearedForBackground = false

    private var canLoad: Bool { !staticExport && scenePhase != .background && (!clearedForBackground || scenePhase == .active) }
    private var bake: CoverBake { CoverBake(edge: targetPixelEdge, accent: palette.theme.accentBlend(1)) }
    private var loadKey: LoadKey { LoadKey(online: online, canLoad: canLoad, bake: bake, keys: keys) }
    /// Hard-pauses on hold, background, Reduce Motion, power saving, export or leaving Cover
    private var marqueePaused: Bool { staticExport || instant || (session?.marqueePaused ?? false) || scenePhase != .active }

    var body: some View {
        // Reading revision makes new bitmaps redraw the Canvas even while the timeline is paused
        let (paused, scale, _) = (marqueePaused, displayScale, revision)
        Group {
            if staticExport {
                Canvas { graphics, size in
                    let source = exportImages ?? StoryArtworkPrefetcher.cachedCoverWallImages(urls: urls)
                    drawCrate(in: &graphics, size: size, slots: keys.map { (source[$0], false) }, elapsed: 0)
                }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused)) { _ in
                    let elapsed = instant ? 0 : clock.elapsed(running: !paused)
                    Canvas { graphics, size in
                        if canLoad { store.ensureSeeded(urls: urls, keys: keys) }
                        drawCrate(in: &graphics, size: size, slots: store.slots, elapsed: elapsed)
                    }
                }
            }
        }
        .ignoresSafeArea()
        .onGeometryChange(for: Int.self) { CrateGridMetrics(width: $0.size.width).quantisedPixelEdge(scale: scale) } action: { newEdge in
            if newEdge > 0, newEdge != targetPixelEdge { targetPixelEdge = newEdge }
        }
        .onChange(of: marqueePaused) { _, isPaused in if isPaused { clock.pause() } else { clock.resume() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                clearedForBackground = true
                store.clear(count: urls.count)
                revision &+= 1
            } else if phase == .active { clearedForBackground = false }
        }
        .task(id: loadKey) { await loadCovers() }
        .task {
            guard !staticExport else { return }
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                store.releasePreRounded(); revision &+= 1
            }
        }
        .onDisappear { store.clear(count: urls.count); clock.reset() }
    }

    private func loadCovers() async {
        guard canLoad, !urls.isEmpty, targetPixelEdge > 0 else { return }
        let (bake, scale) = (self.bake, displayScale)
        if store.keys != keys || !store.seeded || (store.baked != nil && store.baked != bake) {
            store.seeded = false; store.ensureSeeded(urls: urls, keys: keys)
        }
        // Pre-round Frame 0 memory hits concurrently and commit them in one batched redraw
        var (toRound, missingUrls) = ([(Int, CGImage)](), [String]())
        for index in urls.indices {
            if let bitmap = store.slots[index].image { if !store.slots[index].rounded { toRound.append((index, bitmap)) } }
            else { missingUrls.append(urls[index]) }
        }
        if !toRound.isEmpty {
            let batch = await withTaskGroup(of: (Int, CGImage).self) { group in
                for (index, bitmap) in toRound { group.addTask { (index, await Self.preRound(bitmap, bake: bake, displayScale: scale)) } }
                var results: [(Int, CGImage)] = []
                for await pair in group { results.append(pair) }
                return results
            }
            guard !Task.isCancelled, canLoad, store.keys == keys else { return }
            for (index, rounded) in batch where store.slots.indices.contains(index) { store.slots[index] = (rounded, true) }
            store.baked = bake; revision &+= 1
        }
        guard !missingUrls.isEmpty, !Task.isCancelled, canLoad else { return }
        let indexByKey = Dictionary(keys.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        await StoryArtworkPrefetcher.loadCoverWallImages(urls: missingUrls, online: online) { @MainActor key, rawImage in
            guard !Task.isCancelled, canLoad, let index = indexByKey[key], store.slots.indices.contains(index), !store.slots[index].rounded else { return }
            let rounded = await Self.preRound(rawImage, bake: bake, displayScale: scale)
            guard !Task.isCancelled, canLoad, store.keys == keys, store.slots.indices.contains(index) else { return }
            store.slots[index] = (rounded, true); store.baked = bake; revision &+= 1
        }
    }

    private func drawCrate(in graphics: inout GraphicsContext, size: CGSize, slots: [(image: CGImage?, rounded: Bool)], elapsed: TimeInterval) {
        let count = slots.count
        guard count > 0, size.width > 0, size.height > 0 else { return }
        let metrics = CrateGridMetrics(width: size.width)
        guard metrics.tileSize > 8 else { return }
        let magnitudes = metrics.columns == 5 ? Self.speedsFive : Self.speedsThree
        let rowStep = Self.coprimeRowStep(for: count, columns: metrics.columns)
        let (cosA, sinA) = (CGFloat(cos(Self.tiltRadians)), CGFloat(sin(Self.tiltRadians)))
        let (halfW, halfH) = (size.width / 2, size.height / 2)
        let (padX, padY) = (halfH * sinA, halfW * sinA)
        let tileHalfExtent = (metrics.tileSize / 2) * (cosA + sinA)
        let firstColumn = Int(floor((-padX - CrateGridMetrics.horizontalInset) / metrics.stride))
        let lastColumn = Int(ceil((size.width + padX - CrateGridMetrics.horizontalInset) / metrics.stride)) - 1
        guard firstColumn <= lastColumn else { return }
        let resolved = slots.map { $0.image.map { graphics.resolve(Image(decorative: $0, scale: displayScale)) } }
        let placeholderFill = palette.mesh.indices.contains(4) ? Color(rgb: palette.mesh[4]) : palette.theme.elevated
        // Baked covers carry their own rim, so only placeholders and not-yet-baked tiles stroke one here
        let rimWidth = max(0.65, 1 / max(displayScale, 1)), rimInset = rimWidth / 2

        var rotated = graphics
        rotated.translateBy(x: halfW, y: halfH); rotated.rotate(by: .degrees(Self.tiltDegrees)); rotated.translateBy(x: -halfW, y: -halfH)
        var (placeholderPath, notePath, unroundedSheenPath, rimPath) = (Path(), Path(), Path(), Path())

        for column in firstColumn...lastColumn {
            let x = CrateGridMetrics.horizontalInset + CGFloat(column) * metrics.stride + (column.isMultiple(of: 2) ? -1.5 : 1.5)
            let speed = (column.isMultiple(of: 2) ? 1 : -1) * magnitudes[((column % metrics.columns) + metrics.columns) % metrics.columns]
            let scroll = CGFloat(elapsed) * speed + (column.isMultiple(of: 2) ? 0 : metrics.stride * 0.48)
            let firstSlot = Int(floor((scroll - padY - metrics.tileSize) / metrics.stride))
            let lastSlot = Int(ceil((scroll + size.height + padY) / metrics.stride))
            guard firstSlot <= lastSlot else { continue }
            let cx = x + metrics.tileSize / 2 - halfW

            for slot in firstSlot...lastSlot {
                let y = CGFloat(slot) * metrics.stride - scroll
                let cy = y + metrics.tileSize / 2 - halfH
                // Cull tiles whose rotated bounds fall outside the visible canvas
                guard abs(cx * cosA + cy * sinA) < halfW + tileHalfExtent, abs(-cx * sinA + cy * cosA) < halfH + tileHalfExtent else { continue }
                let coverIndex = ((slot * rowStep + column) % count + count) % count
                let tileRect = CGRect(x: x, y: y, width: metrics.tileSize, height: metrics.tileSize)
                if let art = resolved[coverIndex] {
                    if slots[coverIndex].rounded {
                        rotated.draw(art, in: tileRect)
                        continue
                    }
                    var clipped = rotated
                    clipped.clip(to: Path(roundedRect: tileRect, cornerRadius: metrics.cornerRadius))
                    clipped.draw(art, in: Self.aspectFillRect(imageSize: art.size, in: tileRect))
                    let sheenWidth = max(0, tileRect.width - metrics.cornerRadius * 2)
                    if sheenWidth > 0 { unroundedSheenPath.addRect(CGRect(x: tileRect.minX + metrics.cornerRadius, y: tileRect.minY + 0.5, width: sheenWidth, height: 1)) }
                } else {
                    placeholderPath.addClampedRoundedRect(tileRect, cornerRadius: metrics.cornerRadius)
                    let iconEdge = metrics.tileSize * 0.28
                    notePath.addPath(Icon.note.path, transform: CGAffineTransform(translationX: tileRect.midX - iconEdge / 2, y: tileRect.midY - iconEdge / 2).scaledBy(x: iconEdge / 24, y: iconEdge / 24))
                }
                rimPath.addClampedRoundedRect(tileRect.insetBy(dx: rimInset, dy: rimInset), cornerRadius: metrics.cornerRadius - rimInset)
            }
        }
        if !rimPath.isEmpty { rotated.stroke(rimPath, with: .color(Color(rgb: palette.theme.accentBlend(1)).opacity(0.30)), lineWidth: rimWidth) }
        if !placeholderPath.isEmpty { rotated.fill(placeholderPath, with: .color(placeholderFill.opacity(0.85))) }
        if !notePath.isEmpty { rotated.fill(notePath, with: .color(palette.accent.opacity(0.55))) }
        if !unroundedSheenPath.isEmpty { rotated.fill(unroundedSheenPath, with: .color(palette.theme.onColour.opacity(0.18))) }
    }

    /// Smallest row step at or above columns that is coprime to count so every cover appears across columns
    private nonisolated static func coprimeRowStep(for count: Int, columns: Int) -> Int {
        guard count > 1 else { return 1 }
        var step = columns
        while true {
            var (x, y) = (abs(step), abs(count))
            while y != 0 { (x, y) = (y, x % y) }
            if x == 1 { return step }
            step += 1
        }
    }

    /// Crops to a square and bakes rounded corners, top sheen and accent rim once off-main so live frames skip per-tile work
    @concurrent
    private static func preRound(_ image: CGImage, bake: CoverBake, displayScale: CGFloat) async -> CGImage {
        let (sourceWidth, sourceHeight) = (image.width, image.height)
        guard sourceWidth > 0, sourceHeight > 0 else { return image }
        let targetEdge = max(1, min(bake.edge, ImagePipeline.cardEdge))
        let edge = min(min(sourceWidth, sourceHeight), targetEdge)
        guard let context = CrateGridMetrics.makeContext(edge: edge) else { return image }
        let target = CGRect(x: 0, y: 0, width: edge, height: edge)
        let radius = min(CGFloat(edge) * CrateGridMetrics.cornerRatio, CGFloat(edge) / 2)
        context.addPath(CGPath(roundedRect: target, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.interpolationQuality = sourceWidth == edge && sourceHeight == edge ? .none : .medium
        context.draw(image, in: aspectFillRect(imageSize: CGSize(width: sourceWidth, height: sourceHeight), in: target))
        let scale = max(displayScale, 1)
        let sheenWidth = max(0, CGFloat(edge) - radius * 2)
        if sheenWidth > 0 {
            let sheenHeight = max(1, scale)
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
            context.fill(CGRect(x: radius, y: CGFloat(edge) - 0.5 * scale - sheenHeight, width: sheenWidth, height: sheenHeight))
        }
        // Scaled by edge over target so a small source drawn up to tile size keeps a hairline rim
        let lineWidth = max(1, 0.65 * scale * CGFloat(edge) / CGFloat(targetEdge)), inset = lineWidth / 2
        let rim = target.insetBy(dx: inset, dy: inset)
        if rim.width > 0 {
            let rimRadius = max(0, min(radius - inset, rim.width / 2))
            context.setStrokeColor(CGColor(srgbRed: bake.accent.r, green: bake.accent.g, blue: bake.accent.b, alpha: 0.30))
            context.setLineWidth(lineWidth)
            context.addPath(CGPath(roundedRect: rim, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil))
            context.strokePath()
        }
        return context.makeImage() ?? image
    }

    private nonisolated static func aspectFillRect(imageSize: CGSize, in target: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, imageSize.width != imageSize.height else { return target }
        let scale = max(target.width / imageSize.width, target.height / imageSize.height)
        let (w, h) = (imageSize.width * scale, imageSize.height * scale)
        return CGRect(x: target.midX - w / 2, y: target.midY - h / 2, width: w, height: h)
    }
}
