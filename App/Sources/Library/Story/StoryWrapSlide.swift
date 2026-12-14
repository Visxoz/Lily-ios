import SwiftUI
import YTMCore

/// Shareable collector's sleeve finale pairing a lit bento album showcase with frosted liner-notes credits
struct StoryWrapSlide: View {
    private static let heroEdge: CGFloat = 148
    private static let smallEdge: CGFloat = 70
    private static let compactHeroEdge: CGFloat = 124
    private static let compactSmallEdge: CGFloat = 58
    private static let gridGap: CGFloat = 8

    let story: ReplayYearStory
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyStaticExport) private var staticExport
    @Environment(\.storyCompact) private var compact

    var body: some View {
        let sleeves = sleeveItems
        let metrics = telemetryMetrics
        let showPanel = story.topSongs.first != nil || story.topArtists.first != nil || !metrics.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: compact ? 4 : 8)

            if let hero = sleeves.first {
                let tiles = Array(sleeves.dropFirst())
                ViewThatFits(in: .horizontal) {
                    bentoMosaic(
                        hero: hero,
                        tiles: tiles,
                        heroEdge: compact ? Self.compactHeroEdge : Self.heroEdge,
                        tileEdge: compact ? Self.compactSmallEdge : Self.smallEdge
                    )
                    bentoMosaic(hero: hero, tiles: tiles, heroEdge: compact ? 112 : 136, tileEdge: compact ? 52 : 64)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityHidden(true)
                .storyEntrance(step: 0, shown: shown)
            }

            titleAndProfile
                .padding(.top, sleeves.isEmpty ? 0 : (compact ? 12 : 18))
                .storyEntrance(step: 1, shown: shown)

            if showPanel {
                linerNotesPanel(metrics: metrics)
                    .padding(.top, compact ? 12 : 16)
                    .storyEntrance(step: 2, shown: shown)
            }

            // Leave clean breathing room on export for StoryExportCanvas's bottom Lily Replay footer
            Spacer(minLength: staticExport ? 20 : (compact ? 4 : 8))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct SleeveItem {
        let url: String
        let title: String
    }

    private struct TelemetryMetric: Identifiable {
        let id: Int
        let value: Int
        let label: LocalizedStringResource
    }

    /// Pairs finale cover URLs with matching song or album titles for offline monogram fallbacks
    private var sleeveItems: [SleeveItem] {
        var titlesByKey: [String: String] = [:]
        for song in story.topSongs {
            if let url = song.thumbnail {
                let key = ImagePipeline.canonicalKey(url)
                if titlesByKey[key] == nil { titlesByKey[key] = song.track.title }
            }
        }
        for album in story.topAlbums {
            if let url = album.thumbnail {
                let key = ImagePipeline.canonicalKey(url)
                if titlesByKey[key] == nil { titlesByKey[key] = album.name }
            }
        }
        return story.finaleThumbnails.prefix(5).map { url in
            SleeveItem(url: url, title: titlesByKey[ImagePipeline.canonicalKey(url)] ?? "")
        }
    }

    /// Five-cover collector's mosaic: a hero beside one column of two tiles, or a two by two grid past three
    /// sleeves, with gaps filled by the edition stamp
    @ViewBuilder
    private func bentoMosaic(hero: SleeveItem, tiles: [SleeveItem], heroEdge: CGFloat, tileEdge: CGFloat) -> some View {
        if tiles.isEmpty {
            sleeveSlot(hero, size: heroEdge + 16, radius: 16, isHero: true)
        } else {
            let columns = tiles.count > 2 ? 2 : 1
            HStack(spacing: Self.gridGap) {
                sleeveSlot(hero, size: heroEdge, radius: 14, isHero: true)
                VStack(spacing: Self.gridGap) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: Self.gridGap) {
                            ForEach(0..<columns, id: \.self) { column in
                                let index = row * columns + column
                                if index < tiles.count {
                                    sleeveSlot(tiles[index], size: tileEdge, radius: 10, isHero: false)
                                } else {
                                    editionTile(size: tileEdge)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func sleeveSlot(_ item: SleeveItem, size: CGFloat, radius: CGFloat, isHero: Bool) -> some View {
        StoryArtworkSlot(
            url: item.url,
            title: item.title,
            size: size,
            cornerRadius: radius,
            tier: isHero ? ImagePipeline.cardEdge : ImagePipeline.smallEdge,
            shadow: false,
            glow: isHero ? palette.glowColour : nil,
            borderColour: palette.theme.onColour.opacity(isHero ? 0.36 : 0.24),
            borderWidth: isHero ? 0.9 : 0.6
        )
    }

    /// Quiet pressing stamp tile filling an odd fourth bento corner without visual holes
    private func editionTile(size: CGFloat) -> some View {
        VStack(spacing: 4) {
            IconView(icon: .album, size: 20, colour: palette.accent)
            Text(verbatim: String(story.year))
                .storyTelemetry(11, weight: .bold)
                .foregroundStyle(palette.textSecondary)
        }
        .frame(width: size, height: size)
        .storyCardSurface(palette: palette, cornerRadius: 10, accentRim: true)
    }

    private var titleAndProfile: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            replayTitleText
                .pageTitle(compact ? 28 : 32)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)

            if let persona = story.persona {
                personaEmblemPill(persona.primary.kind)
            } else {
                Text(verbatim: catalogueSummary)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    /// Highlights the year in the slide's accent gradient while keeping every locale's word order intact
    private var replayTitleText: Text {
        let yearString = String(story.year)
        let full = String(localized: "Replay \(yearString)")
        guard let range = full.range(of: yearString) else {
            return Text(verbatim: full).foregroundStyle(palette.headlineGradient)
        }
        var parts: [Text] = []
        let prefix = String(full[..<range.lowerBound])
        if !prefix.isEmpty {
            parts.append(Text(verbatim: prefix).foregroundStyle(palette.text))
        }
        parts.append(Text(verbatim: yearString).foregroundStyle(palette.accentGradient))
        let suffix = String(full[range.upperBound...])
        if !suffix.isEmpty {
            parts.append(Text(verbatim: suffix).foregroundStyle(palette.text))
        }
        return Text(joining: parts)
    }

    private func personaEmblemPill(_ kind: ReplayYearStory.PersonaKind) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(palette.accent.opacity(0.24))
                .frame(width: 22, height: 22)
                .overlay {
                    IconView(icon: kind.icon, size: 12, colour: palette.accent)
                }
                .accessibilityHidden(true)

            Text(plain: StoryPersonaCopy.title(for: kind))
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.leading, 6)
        .padding(.trailing, 13)
        .padding(.vertical, 5)
        .storyPillSurface(palette: palette, style: .accent)
        .accessibilityElement(children: .combine)
    }

    private var catalogueSummary: String {
        if story.uniqueArtists > 0, story.uniqueSongs > 0 {
            String(localized: "\(story.uniqueArtists) artists · \(story.uniqueSongs) songs")
        } else if story.uniqueSongs > 0 {
            Formatting.songs(story.uniqueSongs)
        } else if story.totalPlays > 0 {
            Formatting.plays(story.totalPlays)
        } else {
            StoryFormatting.minutes(story.totalMinutes)
        }
    }

    /// Drops zero-value counters so thin histories never render empty telemetry cells
    private var telemetryMetrics: [TelemetryMetric] {
        let thirdValue = story.consistency?.activeDays ?? story.uniqueSongs
        let thirdLabel: LocalizedStringResource = story.consistency != nil ? "Active days" : "Songs"
        let candidates = [
            TelemetryMetric(id: 0, value: story.totalMinutes, label: "Minutes"),
            TelemetryMetric(id: 1, value: story.totalPlays, label: "Plays"),
            TelemetryMetric(id: 2, value: thirdValue, label: thirdLabel),
        ]
        return candidates.filter { $0.value > 0 }
    }

    private func linerNotesPanel(metrics: [TelemetryMetric]) -> some View {
        let topSong = story.topSongs.first
        let topArtist = story.topArtists.first
        let hasCredits = topSong != nil || topArtist != nil

        return VStack(spacing: 0) {
            if hasCredits {
                HStack(alignment: .top, spacing: 0) {
                    if let topSong {
                        creditCell(
                            label: "Top song",
                            value: topSong.track.title,
                            detail: topSong.track.artistNames,
                            detailColour: palette.textSecondary
                        )
                    }
                    if topSong != nil, topArtist != nil {
                        StoryHairline(axis: .vertical, palette: palette)
                    }
                    if let topArtist {
                        creditCell(
                            label: "Top artist",
                            value: topArtist.name,
                            detail: topArtist.minutes > 0 ? StoryFormatting.minutes(topArtist.minutes) : Formatting.plays(topArtist.plays),
                            detailColour: palette.accent
                        )
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                if !metrics.isEmpty {
                    StoryHairline(palette: palette)
                }
            }

            if !metrics.isEmpty {
                telemetryRow(metrics: metrics)
            }
        }
        .storyCardSurface(palette: palette, cornerRadius: 18, accentRim: true)
    }

    private func creditCell(
        label: LocalizedStringResource,
        value: String,
        detail: String,
        detailColour: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            caption(label)
            Text(verbatim: value)
                .scaledFont(15, weight: .bold)
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(detailColour)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 9 : 12)
        .accessibilityElement(children: .combine)
    }

    /// Small uppercase label shared by the credit and telemetry cells
    private func caption(_ label: LocalizedStringResource) -> some View {
        Text(plain: label)
            .scaledFont(11, weight: .bold)
            .tracking(0.4)
            .textCase(.uppercase)
            .foregroundStyle(palette.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.55)
    }

    private func telemetryRow(metrics: [TelemetryMetric]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(metrics.enumerated()), id: \.element.id) { index, metric in
                if index > 0 {
                    StoryHairline(axis: .vertical, palette: palette)
                }
                if index == 0 {
                    telemetryCell(value: metric.value, label: metric.label, style: palette.accentGradient)
                } else {
                    telemetryCell(value: metric.value, label: metric.label, style: palette.text)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func telemetryCell<S: ShapeStyle>(value: Int, label: LocalizedStringResource, style: S) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: value.formatted(.number))
                .storyStat(compact ? 20 : 22)
                .foregroundStyle(style)
            caption(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 9 : 12)
        .accessibilityElement(children: .combine)
    }
}
