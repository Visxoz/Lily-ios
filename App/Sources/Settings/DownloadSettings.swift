import SwiftUI
import YTMAudio
import YTMCore
import YTMPlayback

struct DownloadSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var settings = app.settings
        SettingRow(
            label: "Download quality",
            detail: "High downloads 256 kbps Opus with YouTube Premium. Songs downloaded already keep theirs.",
            stacked: true,
            keywords: "bitrate offline"
        ) {
            ChoicePills(choices: SettingChoices<AudioQuality>.quality, selection: $settings.value.downloadQuality)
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
                ChoicePills(choices: Self.smartCountChoices, selection: $settings.value.smartDownloadCount)
            }
        }
        SettingSection(title: "Storage") {
            DownloadsStorageRow()
            CacheRows()
        }
    }

    private static let smartCountChoices = SettingChoices([25, 50, 100, 200].map { ($0, LocalizedStringResource("\($0) songs")) })
}

/// Own view, so download progress and completions redraw only this row
private struct DownloadsStorageRow: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        let downloads = app.player.downloads
        SettingRow(label: "Downloads", detail: "\(downloads.songCount) songs, \(Formatting.fileSize(downloads.bytes))") {
            PillButton(title: "Remove all", small: true) { confirming = true }
                .disabled(downloads.isEmpty)
        }
        .confirmationDialog("Remove all downloads?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove all", role: .destructive) { downloads.removeAll() }
        }
    }
}

/// Each cache with its size and Clear, then all of them together, measured again after any clear
private struct CacheRows: View {
    @Environment(AppModel.self) private var app
    @Environment(\.settingPlace) private var indexing
    @State private var audio: Int64?
    @State private var sizes: [CacheKind: Int64] = [:]
    /// Plain reference box so chaining tasks never invalidates the rows
    @State private var work = TaskBox()

    var body: some View {
        AudioCacheRow(size: audio, clear: { clear([], audio: true) }, measure: { run(audio: true, kinds: []) })
        ForEach(CacheKind.allCases, id: \.self) { kind in
            SettingRow(label: kind.label, detail: sizes[kind].map { "\(Formatting.fileSize($0))" }, keywords: "storage space cache") {
                PillButton(title: "Clear", small: true) { clear([kind]) }
                    .disabled(sizes[kind] == 0)
            }
        }
        SettingRow(label: "All caches", detail: total.map { "\(Formatting.fileSize($0))" }, keywords: "storage space cache") {
            PillButton(title: "Clear all", small: true) { clear(CacheKind.allCases, audio: true) }
                .disabled(total == 0)
        }
        // Settings search's hidden copy needs no sizes, so skips the walks
        .task { if indexing == nil { run() } }
    }

    /// Nil until every cache is measured
    private var total: Int64? {
        guard let audio, sizes.count == CacheKind.allCases.count else { return nil }
        return sizes.values.reduce(audio, +)
    }

    private func measure(audio measuresAudio: Bool = true, kinds: [CacheKind] = CacheKind.allCases) async {
        async let audioBytes: Int64? = measuresAudio ? await app.audio.cacheSizeBytes : nil
        let kindBytes = await withTaskGroup(of: (CacheKind, Int64).self, returning: [CacheKind: Int64].self) { group in
            let player = app.player
            for kind in kinds {
                group.addTask { (kind, await player.cacheBytes(kind)) }
            }
            var found: [CacheKind: Int64] = [:]
            for await (kind, bytes) in group { found[kind] = bytes }
            return found
        }
        if let bytes = await audioBytes { audio = bytes }
        if !kindBytes.isEmpty {
            var updated = sizes
            for (kind, bytes) in kindBytes { updated[kind] = bytes }
            sizes = updated
        }
    }

    /// Chained, so a measure from before a clear never lands after it
    private func run(
        audio measuresAudio: Bool = true,
        kinds: [CacheKind] = CacheKind.allCases,
        _ job: @escaping @MainActor () async -> Void = {}
    ) {
        work.task = Task { [previous = work.task] in
            await previous?.value
            await job()
            await measure(audio: measuresAudio, kinds: kinds)
        }
    }

    private func clear(_ kinds: [CacheKind], audio clearsAudio: Bool = false) {
        run(audio: clearsAudio, kinds: kinds) {
            let audioPlayer = app.audio
            let player = app.player
            let downloads = player.downloads
            await withTaskGroup(of: Void.self) { group in
                if clearsAudio {
                    group.addTask {
                        await audioPlayer.clearCache()
                        await downloads.refreshSaved()
                    }
                }
                for kind in kinds {
                    group.addTask { await player.clearCache(kind) }
                }
            }
        }
    }

    private final class TaskBox {
        var task: Task<Void, Never>?
    }
}

private extension CacheKind {
    var label: LocalizedStringResource {
        switch self {
        case .artwork: "Artwork"
        case .lyrics: "Lyrics"
        case .motion: "Animated artwork"
        case .pages: "Saved pages"
        }
    }
}

private struct AudioCacheRow: View {
    let size: Int64?
    let clear: () -> Void
    let measure: () -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        let limit = app.settings.value.audioCacheBytes
        SettingRow(label: "Audio cache", detail: detail, keywords: "storage space") {
            HStack(spacing: 12) {
                ChoiceMenu(
                    label: "Cache size", choices: Self.sizeChoices,
                    selection: Binding(get: { limit }, set: setLimit)
                )
                PillButton(title: "Clear", small: true, action: clear)
                    .disabled(size == 0)
            }
        }
    }

    private var detail: LocalizedStringResource {
        guard let size else { return "Songs played lately, kept so they play again without the network." }
        return "\(Formatting.fileSize(size)) of songs played lately, kept so they play again without the network."
    }

    private static let sizeChoices: [(value: Int64, title: LocalizedStringResource)] = Settings.audioCacheSizes.map {
        ($0, "\(Formatting.fileSize($0))")
    }

    private func setLimit(_ bytes: Int64) {
        app.settings.value.audioCacheBytes = bytes
        // Set here as well as by the player, so the trim is queued ahead of the size read
        app.audio.cacheLimitBytes = bytes
        measure()
    }
}
