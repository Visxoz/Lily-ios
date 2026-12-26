import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// Imports a CSV, M3U or text file, or a Spotify or Apple Music playlist
struct ImportPlaylistButton: View {
    @Environment(AppModel.self) private var app
    @State private var hasSpotify = false
    @State private var choosing = false
    @State private var picking = false

    /// Far above any real export
    nonisolated private static let maxBytes = 10_000_000
    /// M3U8 may have no type of its own, so it's asked for by extension
    private static let types: [UTType] = [.commaSeparatedText, .m3uPlaylist, .plainText] + [UTType(filenameExtension: "m3u8")].compactMap(\.self)

    var body: some View {
        PillButton(title: "Import", small: true) {
            Task {
                hasSpotify = await MotionArtwork.shared.isSignedInToSpotify
                choosing = true
            }
        }
        .accessibilityLabel("Import playlist")
        // So the choice points at it
        .confirmationDialog("Import playlist", isPresented: $choosing, titleVisibility: .visible) {
            Button("From a file") { picking = true }
            if hasSpotify {
                Button("From Spotify") { app.sheet = .importFromService(spotify: true) }
            }
            Button("From Apple Music") { app.sheet = .importFromService(spotify: false) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types) { result in
            Task { await open(result) }
        }
    }

    private func open(_ picked: Result<URL, any Error>) async {
        do {
            let file = try await Self.read(picked.get())
            guard !file.rows.isEmpty else { return app.showToast("Found no songs in \u{201C}\(file.name)\u{201D}") }
            app.sheet = .importPlaylist(file)
        } catch {
            app.showToast("\(sentence(for: error))")
        }
    }

    @concurrent
    private static func read(_ url: URL) async throws -> PlaylistFile {
        guard let data = try PickedFile.data(at: url, limit: maxBytes) else {
            throw YTMError(.refused, String(localized: "The file is too big to be a playlist."))
        }
        let (rows, cut) = switch url.pathExtension.lowercased() {
        case "csv": ImportRow.rows(in: data)
        case "m3u", "m3u8": ImportRow.lines(in: data, m3u: true)
        default: ImportRow.lines(in: data, m3u: false)
        }
        return PlaylistFile(name: url.deletingPathExtension().lastPathComponent, rows: rows, cut: cut)
    }
}

/// Hashed by `id` alone, so its thousands of rows never are
nonisolated struct PlaylistFile: Hashable {
    let id = UUID()
    let name: String
    let rows: [ImportRow]
    /// Longer than a playlist allows
    let cut: Bool

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
