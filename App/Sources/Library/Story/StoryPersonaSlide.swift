import SwiftUI
import YTMCore

/// Luminous iridescent pearl light-mode listener profile with a glass prism emblem
struct StoryPersonaSlide: View {
    let persona: ReplayYearStory.ListenerPersona
    let year: Int
    let palette: StorySlidePalette
    let shown: Bool

    @Environment(\.storyCompact) private var compact

    var body: some View {
        let secondary = Array(persona.secondary.prefix(2))
        let hasSecondary = !secondary.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: compact ? 4 : 8)

            StoryPersonaEmblem(
                size: compact ? 56 : 84,
                accent: palette.accent,
                secondaryAccent: palette.secondaryAccent,
                icon: persona.primary.kind.icon,
                isLight: palette.isLightChrome
            )
            .storyEntrance(step: 0, shown: shown)

            editionKickerPill
                .padding(.top, hasSecondary ? (compact ? 10 : 18) : (compact ? 14 : 22))
                .storyEntrance(step: 1, shown: shown)

            Text(plain: StoryPersonaCopy.title(for: persona.primary.kind))
                .pageTitle(compact ? 30 : 40)
                .foregroundStyle(palette.accentGradient)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, compact ? 5 : 10)
                .storyEntrance(step: 2, shown: shown)

            Text(plain: StoryPersonaCopy.evidence(for: persona.primary.evidence))
                .scaledFont(compact ? 15 : 16, weight: .medium)
                .foregroundStyle(palette.text.opacity(0.9))
                .lineLimit(3)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, compact ? 5 : 10)
                .storyEntrance(step: 3, shown: shown)

            if hasSecondary {
                StoryHairline(palette: palette)
                    .padding(.top, compact ? 10 : 20)
                    .storyEntrance(step: 4, shown: shown)

                StoryKicker(text: "Also in your mix", colour: palette.textSecondary)
                    .padding(.top, compact ? 8 : 14)
                    .storyEntrance(step: 4, shown: shown)

                VStack(alignment: .leading, spacing: compact ? 7 : 10) {
                    ForEach(secondary.indices, id: \.self) { index in
                        secondaryTraitCard(secondary[index], index: index)
                            .storyEntrance(step: 5 + index, shown: shown)
                    }
                }
                .padding(.top, compact ? 7 : 10)
            }

            Spacer(minLength: compact ? 4 : 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editionKickerPill: some View {
        Text(joining: [
            Text("Listener profile").foregroundStyle(palette.accent),
            Text(verbatim: " · ").foregroundStyle(palette.textSecondary),
            Text("\(String(year)) edition").foregroundStyle(palette.textSecondary),
        ])
        .scaledFont(12, weight: .bold)
        .tracking(1.2)
        .textCase(.uppercase)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.62)
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 5 : 6)
        .storyPillSurface(palette: palette)
    }

    private func secondaryTraitCard(_ trait: ReplayYearStory.ListenerPersona.Trait, index: Int) -> some View {
        let tint = palette.chapterTint(index: index)
        let badgeSize: CGFloat = compact ? 28 : 34
        return HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(tint.opacity(palette.isLightChrome ? 0.16 : 0.20))
                .frame(width: badgeSize, height: badgeSize)
                .overlay {
                    IconView(icon: trait.kind.icon, size: compact ? 14 : 17, colour: tint)
                }
                .overlay {
                    Circle().strokeBorder(tint.opacity(0.38), lineWidth: 0.75)
                }
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(plain: StoryPersonaCopy.title(for: trait.kind))
                    .scaledFont(compact ? 14 : 15, weight: .bold)
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(plain: StoryPersonaCopy.evidence(for: trait.evidence))
                    .scaledFont(compact ? 12.5 : 13, weight: .medium)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 7 : 10)
        .storyCardSurface(palette: palette, cornerRadius: 16)
        .accessibilityElement(children: .combine)
    }
}

/// Shared localised listener profile titles and evidence lines so Profile and Finale stay in sync
enum StoryPersonaCopy {
    static func title(for kind: ReplayYearStory.PersonaKind) -> LocalizedStringResource {
        switch kind {
        case .nightOwl: "Midnight Listener"
        case .earlyBird: "Morning Listener"
        case .obsessiveLooper: "Loop Devotee"
        case .streakKeeper: "Daily Listener"
        case .deepDiver: "Deep-Cut Diver"
        case .albumDevotee: "Album Listener"
        case .marathonListener: "Long-Play Listener"
        case .explorer: "Sound Explorer"
        case .loyalist: "True Fan"
        }
    }

    fileprivate static func evidence(for evidence: ReplayYearStory.PersonaEvidence) -> LocalizedStringResource {
        switch evidence {
        case .lateNightShare(let percent, let peakHour):
            "\(percent)% of your plays landed after dark, peaking around \(ReplayExtras.formatHour(peakHour))."
        case .morningShare(let percent, let peakHour):
            "\(percent)% of your listening started in the morning, peaking around \(ReplayExtras.formatHour(peakHour))."
        case .topSongReplay(let title, let plays, let sharePercent):
            "You played “\(title)” \(plays) times, \(sharePercent)% of your year."
        case .longestStreak(let days, let activeDays):
            "You held a \(days)-day streak across \(activeDays) active days."
        case .artistDepth(let artist, let songs, let plays):
            "You explored \(songs) songs by \(artist) across \(plays) plays."
        case .topAlbumShare(let album, let plays, let sharePercent):
            "“\(album)” led your year with \(plays) plays, \(sharePercent)% of your total."
        case .dailyAverage(let minutesPerActiveDay, let bingeMinutes):
            "You averaged \(minutesPerActiveDay) minutes on active days, peaking at \(StoryFormatting.minutes(bingeMinutes))."
        case .variety(let uniqueSongs, let uniqueArtists):
            if uniqueArtists > 0 {
                "You explored \(uniqueSongs) songs across \(uniqueArtists) artists."
            } else {
                "You explored \(uniqueSongs) different songs."
            }
        case .topArtistDominance(let artist, let sharePercent, let eraMonths):
            if eraMonths > 1 {
                "\(artist) led \(eraMonths) months and made up \(sharePercent)% of your plays."
            } else {
                "\(artist) made up \(sharePercent)% of your listening this year."
            }
        }
    }
}
