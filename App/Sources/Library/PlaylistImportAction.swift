import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// Library's CSV playlist import, signed in only
struct PlaylistImportAction: ViewModifier {
    /// Set by Library's menu
    @Binding var asked: Bool
    @Environment(AppModel.self) private var app
    @State private var picking = false

    /// Far above any real export
    nonisolated private static let maxBytes = 10_000_000

    func body(content: Content) -> some View {
        content
            .onChange(of: asked) { _, now in
                guard now else { return }
                asked = false
                if app.isSignedIn { picking = true } else { app.showToast("Sign in to import a playlist") }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText]) { result in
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
        let (rows, cut) = ImportRow.rows(in: data)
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
