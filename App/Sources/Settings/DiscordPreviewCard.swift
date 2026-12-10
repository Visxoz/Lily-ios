import SwiftUI
import YTMCore

struct DiscordPreviewCard: View {
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    private static let sampleTrack = DiscordTrack(
        id: "dX3k_QDnzHE",
        title: "Midnight City",
        artists: "M83",
        album: "Hurry Up, We're Dreaming",
        thumbnail: nil,
        duration: 243,
        position: 92,
        speed: 1,
        isPlaying: true,
        isEpisode: false,
        isUpload: false,
        isLocal: false
    )

    var body: some View {
        let liveTrack = app.previewDiscordTrack()
        let track = liveTrack ?? Self.sampleTrack
        let isSample = liveTrack == nil
        let settings = app.settings.value
        // Always build a filled preview even while Rich Presence is still turned off
        let previewPreferences = DiscordPreferences(
            enabled: true,
            displayStyle: settings.discordDisplay,
            showWhenPaused: settings.discordShowWhenPaused,
            showButton: settings.discordShowButton,
            hideEpisodes: settings.discordHideEpisodes,
            status: settings.discordStatus,
            appName: settings.discordAppName
        )
        let preview = DiscordActivity.preview(for: track, preferences: previewPreferences)
        let badge = badgeText(for: track, isSample: isSample, settings: settings)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(theme.discordStatus(settings.discordStatus))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(preview.header)
                    .scaledFont(12, weight: .bold)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let badge {
                    Text(plain: badge)
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                }
            }
            HStack(alignment: .center, spacing: 14) {
                ArtworkView(url: track.thumbnail, size: 72, radius: 10)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.details)
                        .scaledFont(15, weight: .bold)
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    if let state = preview.state {
                        Text(state)
                            .scaledFont(13)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                    if let largeText = preview.largeText {
                        Text(largeText)
                            .scaledFont(12)
                            .foregroundStyle(theme.textDim)
                            .lineLimit(1)
                    }
                    if preview.showsTimestamps, track.duration > 0 {
                        DiscordPreviewProgress(
                            duration: track.duration,
                            position: track.position,
                            isLivePlaying: !isSample && track.isPlaying
                        )
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let buttonLabel = preview.buttonLabel {
                Text(buttonLabel)
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(theme.hover))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.divider, lineWidth: 1))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(theme.elevated))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.divider, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(preview: preview, displayStyle: settings.discordDisplay, badge: badge))
    }

    private func accessibilitySummary(
        preview: DiscordPreview,
        displayStyle: DiscordDisplayStyle,
        badge: LocalizedStringResource?
    ) -> String {
        var parts: [String] = []
        if badge == nil { parts.append(String(localized: "Preview")) }
        parts.append(preview.header)
        if displayStyle != .song { parts.append(preview.details) }
        if displayStyle != .artist, let state = preview.state { parts.append(state) }
        if let largeText = preview.largeText { parts.append(largeText) }
        if let badge { parts.append(String(localized: badge)) }
        return parts.joined(separator: ", ")
    }

    private func badgeText(for track: DiscordTrack, isSample: Bool, settings: Settings) -> LocalizedStringResource? {
        if isSample { return "Preview" }
        if track.isLocal || track.isUpload || (track.isEpisode && settings.discordHideEpisodes) {
            return "Not shared"
        }
        if !track.isPlaying, !settings.discordShowWhenPaused {
            return "Hidden while paused"
        }
        return nil
    }
}

/// Own view so the playback tick redraws only the bar while music plays
private struct DiscordPreviewProgress: View {
    let duration: Double
    let position: Double
    let isLivePlaying: Bool

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !isLivePlaying || scenePhase != .active)) { _ in
            bar(at: isLivePlaying ? app.peekPlaybackTime() : position)
        }
    }

    private func bar(at seconds: Double) -> some View {
        let clamped = min(max(seconds, 0), duration)
        let fraction = duration > 0 ? clamped / duration : 0
        return HStack(spacing: 8) {
            Text(Formatting.duration(Int(clamped)))
                .monospacedDigit()
                .lineLimit(1)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.divider)
                    Capsule()
                        .fill(theme.text)
                        .frame(width: max(proxy.size.width * fraction, 0))
                }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
            Text(Formatting.duration(Int(duration)))
                .monospacedDigit()
                .lineLimit(1)
        }
        .scaledFont(11)
        .foregroundStyle(theme.textDim)
    }
}
