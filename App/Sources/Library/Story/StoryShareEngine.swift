import SwiftUI
import YTMCore

/// Renders any Replay slide to a crisp nine-by-sixteen static card for Save to Photos and Share
enum StoryShareEngine {
    fileprivate static let exportSize = CGSize(width: 360, height: 640)

    /// Asks Photos authorisation first so a refusal wastes no image fetch or render
    static func saveToPhotos(
        slide: ReplayStorySlide,
        story: ReplayYearStory,
        plan: [String: Int],
        paletteCache: StoryPaletteCache,
        fallbackAccent: RGB,
        app: AppModel
    ) async {
        do {
            try await LyricExport.requirePhotosAccess()
            guard let cgImage = await renderCGImage(
                slide: slide,
                story: story,
                plan: plan,
                paletteCache: paletteCache,
                online: app.player.downloads.online != false,
                fallbackAccent: fallbackAccent
            ) else {
                if !Task.isCancelled { app.showToast("\(sentence(for: LyricExport.failed))") }
                return
            }
            try await LyricExport.add(image: cgImage)
            guard !Task.isCancelled else { return }
            app.showToast("Saved to Photos")
            // VoiceOver doesn't automatically announce toast changes over a full-screen cover
            AccessibilityNotification.Announcement(String(localized: "Saved to Photos")).post()
        } catch {
            if !(error is CancellationError) { app.showToast("\(sentence(for: error))") }
        }
    }

    /// Renders the active slide and hands the opaque image straight to the iOS share sheet
    static func share(
        slide: ReplayStorySlide,
        story: ReplayYearStory,
        plan: [String: Int],
        paletteCache: StoryPaletteCache,
        fallbackAccent: RGB,
        app: AppModel
    ) async {
        guard let cgImage = await renderCGImage(
            slide: slide,
            story: story,
            plan: plan,
            paletteCache: paletteCache,
            online: app.player.downloads.online != false,
            fallbackAccent: fallbackAccent
        ) else {
            if !Task.isCancelled { app.showToast("\(sentence(for: LyricExport.failed))") }
            return
        }
        let image = UIImage(cgImage: cgImage, scale: LyricCard.exportScale, orientation: .up)
        app.share(image, title: String(localized: "Lily Replay \(String(story.year))"))
    }

    /// Scopes source artwork bitmaps so they drop before off-main JPEG encoding runs, nil once cancelled
    private static func renderCGImage(
        slide: ReplayStorySlide,
        story: ReplayYearStory,
        plan: [String: Int],
        paletteCache: StoryPaletteCache,
        online: Bool,
        fallbackAccent: RGB
    ) async -> CGImage? {
        let images = await StoryArtworkPrefetcher.resolveExportImages(for: slide, story: story, plan: plan, online: online)
        guard !Task.isCancelled else { return nil }
        let anchor = StorySlidePalette.anchorArtworkURL(for: slide, story: story)
        let anchorImage = anchor.flatMap { images[ImagePipeline.canonicalKey($0)] }
        let palette = await paletteCache.warm(
            slide: slide,
            story: story,
            plan: plan,
            fallbackAccent: fallbackAccent,
            image: anchorImage,
            online: online
        )
        guard !Task.isCancelled else { return nil }
        return LyricExport.renderCGImage(
            StoryExportCanvas(slide: slide, story: story, palette: palette, images: images, plan: plan)
        )
    }
}

/// Fixed static snapshot canvas reusing shareCard so screen size and Dynamic Type never alter exports
private struct StoryExportCanvas: View {
    let slide: ReplayStorySlide
    let story: ReplayYearStory
    let palette: StorySlidePalette
    let images: [String: CGImage]
    let plan: [String: Int]

    var body: some View {
        let isCover = slide == .cover
        ZStack(alignment: .bottom) {
            StorySlideStage(slide: slide, story: story, palette: palette, shown: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(.horizontal, isCover ? 0 : 24)
                .padding(.top, isCover ? 0 : 36)
                .padding(.bottom, isCover ? 0 : 48)
            Text(joining: [
                Text(verbatim: "LILY · "),
                Text("Replay \(String(story.year))"),
            ])
            .textCase(.uppercase)
            .storyTelemetry(10, weight: .bold)
            .tracking(1.6)
            .foregroundStyle(palette.textSecondary.opacity(0.85))
            .padding(.bottom, 18)
        }
        .shareCard(size: StoryShareEngine.exportSize, padding: 0, theme: palette.theme) {
            StoryBackdrop(palette: palette)
        }
        .environment(\.colorScheme, palette.isLightChrome ? .light : .dark)
        .environment(\.storyArtworkTiers, plan)
        .environment(\.storyExportImages, images)
        .environment(\.storyStaticExport, true)
        .environment(\.storyCompactHeight, true)
        .environment(\.storyOnline, false)
    }
}

/// Shared slide dispatcher used by both live ReplayStory and static StoryExportCanvas
struct StorySlideStage: View {
    let slide: ReplayStorySlide
    let story: ReplayYearStory
    let palette: StorySlidePalette
    let shown: Bool

    var body: some View {
        switch slide {
        case .cover:
            StoryCoverSlide(story: story, palette: palette, shown: shown)
        case .totals:
            StoryTotalsSlide(story: story, palette: palette, shown: shown)
        case .firstPlay:
            if let opening = story.openingTrack {
                let monthIndex = opening.month - 1
                let monthName = story.monthWideNames.indices.contains(monthIndex) ? story.monthWideNames[monthIndex] : ""
                StoryFirstPlaySlide(opening: opening, monthName: monthName, palette: palette, shown: shown)
            }
        case .topSongs:
            StoryTopSongsSlide(tracks: story.topSongs, palette: palette, shown: shown)
        case .topArtists:
            StoryTopArtistsSlide(artists: story.topArtists, palette: palette, shown: shown)
        case .topAlbums:
            StoryTopAlbumsSlide(albums: story.topAlbums, palette: palette, shown: shown)
        case .monthlyArc:
            StoryMonthsSlide(story: story, palette: palette, shown: shown)
        case .biggestDay:
            if let binge = story.biggestDay {
                StoryBingeSlide(binge: binge, palette: palette, shown: shown)
            }
        case .rhythm:
            if let rhythm = story.rhythm {
                StoryRhythmSlide(rhythm: rhythm, palette: palette, shown: shown)
            }
        case .consistency:
            if let consistency = story.consistency {
                StoryConsistencySlide(
                    consistency: consistency,
                    monthNarrowNames: story.monthNarrowNames,
                    palette: palette,
                    shown: shown
                )
            }
        case .persona:
            if let persona = story.persona {
                StoryPersonaSlide(persona: persona, year: story.year, palette: palette, shown: shown)
            }
        case .finale:
            StoryWrapSlide(story: story, palette: palette, shown: shown)
        }
    }
}
