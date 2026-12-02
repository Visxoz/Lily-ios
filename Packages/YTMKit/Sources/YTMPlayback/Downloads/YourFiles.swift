import Foundation
import Observation
import YTMAudio
import YTMCore

/// A file picked in the Files app, its tags read, and the song the user confirmed it matched
public struct PickedFLAC: Sendable {
    public let url: URL
    public let tags: FLACTags
    public let song: Track

    public init(url: URL, tags: FLACTags, song: Track) {
        self.url = url
        self.tags = tags
        self.song = song
    }
}

/// One of the user's files, saved in `files.json`
struct YourFile: Codable, Sendable {
    var track: Track
    var bytes: Int64
    var seconds: Double
    /// In YouTube's sense, nil plays as it is
    var loudness: Double?
    var added: Date
}

/// The user's own FLAC files, each playing in place of its song's stream wherever the song comes up, per phone
/// whoever signs in, and saved at once as changes are rare
@MainActor @Observable public final class YourFiles {
    /// By video ID
    var files: [String: YourFile] = [:] {
        didSet { revision += 1 }
    }
    /// Read by the page even when it is kept, so its views see each change
    private var revision = 0
    /// Failed to play this session, so their songs play as if without them
    private var failing: Set<String> = []
    @ObservationIgnored private var builtPage: (revision: Int, page: Page?)?
    /// Until the list is read, so a save never writes over it
    @ObservationIgnored private(set) var loaded = false
    /// Read with no entry lost nor a copy set aside, so what the list doesn't name may be swept
    @ObservationIgnored private(set) var whole = false
    /// Songs whose artwork is still to keep, once songs may download
    @ObservationIgnored var artworkDue: Set<String> = []
    /// Shared by every caller until it ends
    @ObservationIgnored private var loading: Task<Void, Never>?

    @ObservationIgnored private let music: any MusicService
    @ObservationIgnored private let store: FileStore
    @ObservationIgnored private let audio: AudioDownloader
    @ObservationIgnored private let toasts: AsyncStream<String>.Continuation
    /// Counts a file's song as had, and fetches it again once the file goes or fails
    @ObservationIgnored private weak var downloads: Downloads?

    private static let loudnessAtOnce = 3

    init(music: any MusicService, store: FileStore, toasts: AsyncStream<String>.Continuation, downloads: Downloads) {
        self.music = music
        self.store = store
        self.toasts = toasts
        self.downloads = downloads
        // Never downloads, only names, copies and sweeps the files
        audio = AudioDownloader(directory: store.files.appending(path: "Audio", directoryHint: .isDirectory)) { [] }
    }

    /// Plays from its file, not one failing this session
    public func holds(_ videoId: String) -> Bool {
        files[videoId] != nil && !failing.contains(videoId)
    }

    /// Failing or not, so it can be removed
    public func has(_ videoId: String) -> Bool {
        files[videoId] != nil
    }

    /// The same file added before, as far as its length tells, not one failing so it can be added again
    public func holds(bytes: Int64, seconds: Double?) -> Bool {
        files.contains { !failing.contains($0.key) && $0.value.bytes == bytes && $0.value.seconds == seconds }
    }

    /// Newest first, nil without any, kept until the list changes as it sorts every song
    public var page: Page? {
        if let builtPage, builtPage.revision == revision { return builtPage.page }
        let page = buildPage()
        builtPage = (revision, page)
        return page
    }

    private func buildPage() -> Page? {
        guard !files.isEmpty else { return nil }
        let songs = files.values.sorted { $0.added > $1.added }.map(\.track)
        let bytes = files.values.reduce(Int64(0)) { $0 + $1.bytes }
        let meta = "\(Formatting.songs(songs.count)) • \(bytes.formatted(.byteCount(style: .file)))"
        let section = TrackSection(title: String(localized: "Songs"), tracks: songs, mode: .section)
        return Page(header: PageHeader(title: String(localized: "Your files"), meta: meta), sections: [.tracks(section)])
    }

    /// One file at a time, a second for a song replacing the first only once copied whole, each saved as it lands
    public func add(_ picked: [PickedFLAC]) async {
        await load()
        guard loaded else {
            toasts.yield(String(localized: "Couldn't add files. Try again."))
            return
        }
        var added: [String] = []
        var unknown: [String] = []
        var full = false
        for file in picked {
            guard let seconds = file.tags.seconds else { continue }
            let id = file.song.id
            do {
                try await audio.keep(file.url, as: id)
            } catch .storage {
                toasts.yield(String(localized: "There's no room to add more files. Free some space and try again."))
                full = true
                break
            } catch {
                continue
            }
            let loudness = file.tags.gain.map(Self.loudness(replayGain:))
            files[id] = YourFile(track: file.song, bytes: file.tags.bytes, seconds: seconds, loudness: loudness, added: .now)
            failing.remove(id)
            if loudness == nil { unknown.append(id) }
            added.append(id)
            changed()
        }
        // Else the count would replace why the rest weren't added
        if !full {
            let count = added.count
            toasts.yield(count == picked.count ? String(localized: "Added \(count) songs") : String(localized: "Added \(count) of \(picked.count) songs"))
        }
        await fillLoudness(of: unknown)
        artworkDue.formUnion(added)
        // Not waited on, so the picked files' access ends with the copies
        Task { await keepArtwork() }
    }

    public func remove(_ videoId: String) {
        guard files.removeValue(forKey: videoId) != nil else { return }
        changed()
        downloads?.letGo([videoId])
        Task { [audio] in await audio.remove([videoId]) }
    }

    public func removeAll() {
        guard loaded else { return }
        let ids = Array(files.keys)
        files = [:]
        changed()
        downloads?.letGo(ids)
        Task { [audio] in await audio.remove(ids) }
    }

    /// Kept for offline as a download's is, YouTube's else the file's own picture, one song at a time and only where
    /// songs may download, so a phone merely offline never settles for the picture
    func keepArtwork() async {
        guard downloads?.canDownload == true, !artworkDue.isEmpty else { return }
        let songs = artworkDue.compactMap { id in files[id]?.track.thumbnail.map { (art: $0, file: audio.file(for: id)) } }
        artworkDue = []
        await Self.keepArtwork(songs, in: store.downloads)
    }

    @concurrent
    private static func keepArtwork(_ songs: [(art: String, file: URL)], in downloads: URL) async {
        for song in songs {
            await ImagePipeline.shared.keep(song.art, in: downloads) { FLACTags.picture(reading: song.file) }
        }
    }

    /// YouTube's for the songs, kept only for files still without any
    private func fillLoudness(of ids: [String]) async {
        guard !ids.isEmpty, downloads?.online != false else { return }
        var filled = false
        for (id, loudness) in await Self.loudness(of: ids, music: music) {
            guard var file = files[id], file.loudness == nil else { continue }
            file.loudness = loudness
            files[id] = file
            filled = true
        }
        if filled { store.save(files, to: .files) }
    }

    /// A few at a time
    @concurrent
    private static func loudness(of ids: [String], music: any MusicService) async -> [String: Double] {
        var found: [String: Double] = [:]
        await ids.concurrently(loudnessAtOnce) { id in
            // shortcut: no loudness plays as it is, measure the file if users find theirs too loud
            (id: id, loudness: try? await music.stream(videoId: id, quality: .high, itag: nil).loudnessDb)
        } take: { answer in
            found[answer.id] = answer.loudness
            return true
        }
        return found
    }

    /// How far over YouTube's reference the file is, ReplayGain's sitting 4 dB under it
    nonisolated static func loudness(replayGain gain: Double) -> Double {
        -(gain + 4)
    }

    private func changed() {
        store.save(files, to: .files)
        downloads?.filesChanged()
    }

    /// Its file, itag 0 so its key is no download's
    func stream(for videoId: String) -> ResolvedStream? {
        guard !failing.contains(videoId), let file = files[videoId] else { return nil }
        return ResolvedStream(
            url: audio.file(for: videoId), headers: [:], itag: 0, codec: .flac, contentLength: file.bytes,
            bitrate: Int(Double(file.bytes) * 8 / max(file.seconds, 1)), duration: file.seconds, loudnessDb: file.loudness
        )
    }

    func holds(_ url: URL) -> Bool {
        audio.holds(url)
    }

    /// True when the song's file was playing, so the song plays on without it
    func failed(_ videoId: String, at url: URL) -> Bool {
        guard stream(for: videoId)?.url == url else { return false }
        failing.insert(videoId)
        downloads?.filesChanged()
        return true
    }

    /// Before the player restores its song, which may be one of these, and as the app comes back should the list have
    /// been locked
    public func load() async {
        if loading == nil, !loaded {
            let (store, audio) = (store, audio)
            loading = Task { [weak self] in
                let read = await Self.read(store, audio)
                guard let self else { return }
                loading = nil
                guard let read else { return }
                loaded = true
                whole = read.whole
                files = read.files
                // Files added before their artwork was kept, or while it couldn't be fetched, checked once a launch
                artworkDue = Set(read.files.keys)
                downloads?.filesChanged()
            }
        }
        await loading?.value
    }

    /// Nil while locked before first unlock, files gone as after a restore dropped, and files without an entry swept
    /// before it returns, only after the whole list decoded with none set aside, so an entry lost never loses its file
    @concurrent
    private static func read(_ store: FileStore, _ audio: AudioDownloader) async -> (files: [String: YourFile], whole: Bool)? {
        store.files.keepOutOfBackups()
        guard !store.isUnreadable(.files) else { return nil }
        guard let saved = store.load([String: Readable<YourFile>].self, from: .files) else {
            // None yet is whole, unless a copy was set aside before
            let none = !store.exists(.files)
            store.setAside(.files)
            return ([:], none && !store.isSetAside(.files))
        }
        let files = saved.compactMapValues(\.value)
        let whole = files.count == saved.count && !store.isSetAside(.files)
        if files.count < saved.count {
            // Set aside as an undecodable list is, the rest written back at once
            store.setAside(.files)
            store.save(files, to: .files)
        } else if whole {
            await audio.removeAll(except: Set(files.keys))
        }
        return (files.filter { audio.file(for: $0.key).exists }, whole)
    }
}

extension PlayerController {
    public var files: YourFiles { downloads.files }

    /// The user's file steps aside for a download or the stream, each still with its own retry
    func fileStepsAside() -> Bool {
        guard let id = queue.current?.id, let url = stream?.url, files.failed(id, at: url) else { return false }
        prefetcher.remove(id)
        say(String(localized: "Your file of “\(current?.title ?? "")” couldn't play"))
        restartCurrent()
        return true
    }
}

extension Downloads {
    /// What is worked out from the songs had is redone
    func filesChanged() {
        revision += 1
        reconcile()
    }
}
