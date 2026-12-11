import SwiftUI
import YTMAudio
import YTMCore

struct DownloadSettings: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        @Bindable var settings = app.settings
        let downloads = app.player.downloads
        SettingRow(
            label: "Download quality",
            detail: "High downloads 256 kbps Opus with YouTube Premium. Songs downloaded already keep theirs.",
            stacked: true,
            keywords: "bitrate offline"
        ) {
            ChoicePills(
                choices: [(AudioQuality.low, "Low"), (.normal, "Normal"), (.high, "High")],
                selection: $settings.value.downloadQuality
            )
        }
        ToggleRow(
            label: "Download over Wi-Fi only",
            detail: "Downloads wait for Wi-Fi rather than use mobile data or a hotspot.",
            isOn: $settings.value.downloadOnWiFiOnly
        )
        ToggleRow(
            label: "Smart downloads",
            detail: "Keeps songs you play, and more like them, downloaded, picked afresh each day.",
            isOn: $settings.value.smartDownloads
        )
        if settings.value.smartDownloads {
            SettingRow(label: "Smart downloads keep", stacked: true) {
                ChoicePills(choices: [25, 50, 100, 200].map { ($0, "\($0) songs") }, selection: $settings.value.smartDownloadCount)
            }
        }
        SettingSection(title: "Storage") {
            SettingRow(label: "Downloads", detail: "\(downloads.songCount) songs, \(Formatting.fileSize(downloads.bytes))") {
                PillButton(title: "Remove all", small: true) { confirming = true }
                    .disabled(downloads.isEmpty)
            }
            .confirmationDialog("Remove all downloads?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove all", role: .destructive) { downloads.removeAll() }
            }
            AudioCacheRow()
        }
    }
}

private struct AudioCacheRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.settingPlace) private var indexing
    @State private var size: Int64?

    var body: some View {
        let limit = app.settings.value.audioCacheBytes
        SettingRow(label: "Audio cache", detail: detail, keywords: "storage space") {
            HStack(spacing: 12) {
                ChoiceMenu(
                    label: "Cache size", choices: Settings.audioCacheSizes.map { ($0, "\(Formatting.fileSize($0))") },
                    selection: Binding(get: { limit }, set: setLimit)
                )
                PillButton(title: "Clear", small: true) {
                    Task {
                        await app.audio.clearCache()
                        size = await app.audio.cacheSizeBytes
                        await app.player.downloads.refreshSaved()
                    }
                }
                .disabled(size == 0)
            }
        }
        // Settings search's hidden copy needs no size, so skips the walk
        .task { if indexing == nil { size = await app.audio.cacheSizeBytes } }
    }

    private var detail: LocalizedStringResource {
        guard let size else { return "Songs played lately, kept so they play again without the network." }
        return "\(Formatting.fileSize(size)) of songs played lately, kept so they play again without the network."
    }

    private func setLimit(_ bytes: Int64) {
        app.settings.value.audioCacheBytes = bytes
        // Set here as well as by the player, so the trim is queued ahead of the size read
        app.audio.cacheLimitBytes = bytes
        Task { size = await app.audio.cacheSizeBytes }
    }
}
