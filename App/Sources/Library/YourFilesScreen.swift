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
                PageStatus(phase: .empty("Add FLAC or M4A files from the Files app, and each plays in place of its song wherever it comes up."), tint: Theme.routeTint(.yourFiles))
                    .navigationTitle("Your files")
            }
        }
        .toolbar {
            if let opening = app.openingFiles {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        Spinner(size: 20)
                        Button("Cancel") {
                            opening.cancel()
                            app.openingFiles = nil
                        }
                    }
                }
            }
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
        .fileImporter(isPresented: $picking, allowedContentTypes: [Self.flac, .mpeg4Audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
                app.openingFiles?.cancel()
                app.openingFiles = Task { [app] in await Self.open(urls, in: app) }
            case .success: break
            case .failure(let error): app.showToast("\(sentence(for: error))")
            }
        }
    }

    /// Given the model, as it may outlast the screen
    private static func open(_ urls: [URL], in app: AppModel) async {
        if urls.count > maxFiles { app.showToast("Only the first \(maxFiles) files are added at once") }
        let (access, read) = await Self.read(Array(urls.prefix(maxFiles)))
        // Never over a sheet opened meanwhile, as Now Playing
        for await open in Observations({ app.sheet != nil }) where !open { break }
        // By Cancel or a new pick
        guard !Task.isCancelled else { return }
        app.openingFiles = nil
        guard !read.isEmpty else { return }
        let files = app.player.files
        let songs = read.map { url, read in
            PickedSong(url: url, read: read, held: (try? read?.get()).map { files.holds(bytes: $0.bytes, seconds: $0.seconds) } ?? false)
        }
        app.sheet = .addFiles(PickedFiles(songs: songs, access: access))
    }

    @concurrent
    private static func read(_ urls: [URL]) async -> (FileAccess, [(URL, Result<FileTags, AudioFailure>?)]) {
        let access = FileAccess(urls)
        return (access, await FileAccess.read(urls) { url, current, fetched in
            (url, fetched ? Result { () throws(AudioFailure) in try FileTags(reading: current) } : nil)
        })
    }
}

/// Picked files' security scopes, let go once nothing holds them, the sheet, its copying or an upload
nonisolated final class FileAccess: Sendable {
    private let urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
        for url in urls { url.stopAccessingSecurityScopedResource() }
    }

    /// One coordinated read, so files not yet on the phone download together, a cancel giving none at once even before it starts
    @concurrent
    static func read<Read: Sendable>(
        _ urls: [URL], _ read: @escaping @Sendable (_ picked: URL, _ current: URL, _ fetched: Bool) -> Read
    ) async -> [Read] {
        // Safe as only cancel crosses threads, which is thread safe
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        let intents = urls.map { NSFileAccessIntent.readingIntent(with: $0) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                coordinator.coordinate(with: intents, queue: OperationQueue()) { error in
                    let cancelled = (error as? CocoaError)?.code == .userCancelled
                    done.resume(returning: cancelled ? [] : zip(urls, intents).map { read($0, $1.url, isFetched($1.url, failed: error != nil)) })
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
    }

    /// After a failure, one still not downloaded goes unread
    private static func isFetched(_ url: URL, failed: Bool) -> Bool {
        !failed || (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus != .notDownloaded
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
    /// Nil for one in iCloud that couldn't be downloaded
    let read: Result<FileTags, AudioFailure>?
    /// As its tags or name have it
    let track: Track
    /// Nil for one not searched
    let row: ImportRow?
    /// The same file added before
    let held: Bool

    /// Nil for a file the engine won't play
    var tags: FileTags? { try? read?.get() }
    var fetched: Bool { read != nil }

    init(url: URL, read: Result<FileTags, AudioFailure>?, held: Bool) {
        let tags = try? read?.get()
        let (title, artist) = tags.map { (title: $0.title, artist: $0.artist) } ?? FileTags.named(url.deletingPathExtension().lastPathComponent)
        self.url = url
        self.read = read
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
