import SwiftUI
import YTMCore

/// A playlist's menu items to send it as a file, `tracks` fetched only once one is picked
struct PlaylistExportItems: View {
    let title: String
    let tracks: @Sendable () async throws -> [Track]

    @Environment(AppModel.self) private var app

    var body: some View {
        if app.exportingPlaylist {
            Text("Exporting…")
        } else {
            Button("Export as CSV") { export(.csv) }
            Button("Export as M3U8") { export(.m3u8) }
        }
    }

    private func export(_ format: PlaylistExport) {
        guard !app.exportingPlaylist else { return }
        app.exportingPlaylist = true
        Task {
            defer { app.exportingPlaylist = false }
            do {
                let file = try await Self.write(format, of: tracks, title: title)
                app.share(file: file, title: title)
            } catch {
                app.showToast("\(sentence(for: error))")
            }
        }
    }

    /// Fetched and written off the main actor, the folder gone again should the write fail
    @concurrent
    private static func write(_ format: PlaylistExport, of tracks: @Sendable () async throws -> [Track], title: String) async throws -> URL {
        let songs: [Track]
        do {
            songs = try await tracks()
        } catch let cut as PlaylistCutShort {
            // All YouTube gives of some of its own playlists, and all the page shows
            songs = cut.tracks
        }
        let data = format.data(of: songs)
        let url = try URL.sharedFile(named: title, extension: format.fileExtension)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            LyricVideo.discard(url)
            throw error
        }
        return url
    }
}
