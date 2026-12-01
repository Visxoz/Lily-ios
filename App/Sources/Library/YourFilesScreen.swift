import SwiftUI
import UniformTypeIdentifiers
import YTMAudio
import YTMCore

/// Built from what the phone holds, so it opens offline, signed in or out
struct YourFilesScreen: View {
    @Environment(AppModel.self) private var app
    @State private var picking = false
    @State private var confirming = false

    /// Each pick's files are all searched for at once
    private static let maxFiles = 100
    private static let flac = UTType(filenameExtension: "flac") ?? .audio

    var body: some View {
        let files = app.player.files
        let page = files.page
        Group {
            if let page {
                PageContent(page: page, route: .yourFiles)
            } else {
                PageStatus(phase: .empty("Add FLAC files from the Files app, and each plays in place of its song wherever it comes up."), tint: Theme.routeTint(.yourFiles))
                    .navigationTitle("Your files")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { picking = true } label: { Image(icon: .add) }
                    .accessibilityLabel("Add files")
            }
            if page != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Remove all files", role: .destructive) { confirming = true }
                    } label: {
                        Image(icon: .more)
                    }
                    .accessibilityLabel("More options")
                }
            }
        }
        .confirmationDialog("Remove all files?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove all files", role: .destructive) { files.removeAll() }
        } message: {
            Text("Their songs stream again. The files stay in the Files app.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [Self.flac], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty: Task { await open(urls) }
            case .success: break
            case .failure(let error): app.showToast("\(sentence(for: error))")
            }
        }
    }

    private func open(_ urls: [URL]) async {
        if urls.count > Self.maxFiles { app.showToast("Only the first \(Self.maxFiles) files are added at once") }
        let (access, read) = await Self.read(Array(urls.prefix(Self.maxFiles)))
        let files = app.player.files
        let songs = read.map { url, tags in
            PickedSong(url: url, tags: tags, held: tags.map { files.holds(bytes: $0.bytes, seconds: $0.seconds) } ?? false)
        }
        app.sheet = .addFiles(PickedFiles(songs: songs, access: access))
    }

    @concurrent
    private static func read(_ urls: [URL]) async -> (FileAccess, [(URL, FLACTags?)]) {
        let access = FileAccess(urls)
        return (access, urls.map { ($0, try? FLACTags(reading: $0)) })
    }
}

/// Picked files' security scopes, let go once nothing holds them, the sheet or its copying
nonisolated final class FileAccess: Sendable {
    private let urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
        for url in urls { url.stopAccessingSecurityScopedResource() }
    }
}

/// Hashed by `id` alone, so its files never are
nonisolated struct PickedFiles: Hashable {
    let id = UUID()
    let songs: [PickedSong]
    let access: FileAccess

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

nonisolated struct PickedSong {
    let url: URL
    /// Nil for a file the engine won't play
    let tags: FLACTags?
    /// As its tags or name have it
    let track: Track
    /// Nil for one not searched
    let row: ImportRow?
    /// The same file added before
    let held: Bool

    init(url: URL, tags: FLACTags?, held: Bool) {
        let (title, artist) = tags.map { (title: $0.title, artist: $0.artist) } ?? FLACTags.named(url.deletingPathExtension().lastPathComponent)
        self.url = url
        self.tags = tags
        self.held = held
        track = Track(
            id: "", title: title, artists: artist.map { [ArtistRef(id: nil, name: $0)] } ?? [],
            duration: tags?.seconds.flatMap { Int(exactly: $0.rounded()) }
        )
        row = if !held, let tags, let artist, let seconds = tags.seconds {
            ImportRow.file(title: title, artist: artist, album: tags.album ?? "", duration: seconds)
        } else {
            nil
        }
    }
}
