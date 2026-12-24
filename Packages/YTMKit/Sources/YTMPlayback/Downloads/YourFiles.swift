import CoreAudioTypes
import Foundation
import Observation
import YTMAudio
import YTMCore

/// A file picked in the Files app, its tags read, and the song the user confirmed it matched
public struct PickedAudio: Sendable {
    public let url: URL
    public let tags: FileTags
    public let song: Track

    public init(url: URL, tags: FileTags, song: Track) {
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
    /// Nil from versions that took FLAC alone
    var codec: AudioCodec?
}

/// The user's own FLAC, ALAC and AAC files, each playing in place of its song's stream wherever the song comes up, per phone
/// whoever signs in, and saved at once as changes are rare
@MainActor @Observable public final class YourFiles {
    /// By video ID
    @ObservationIgnored private var filesStorage: [String: YourFile] = [:]
    /// Failed to play this session, so their songs play as if without them
    @ObservationIgnored private var failingStorage: Set<String> = []
    @ObservationIgnored private let fileSlots = StripedObservation()
    var files: [String: YourFile] {
        get { filesStorage }
        set {
            let old = filesStorage
            filesStorage = newValue
            revision += 1
            if old.isEmpty {
                fileSlots.notify(newValue.keys)
            } else if newValue.isEmpty {
                fileSlots.notify(old.keys)
            } else {
                var changed: [String] = []
                for id in newValue.keys where old[id] == nil { changed.append(id) }
                for id in old.keys where newValue[id] == nil { changed.append(id) }
                if !changed.isEmpty { fileSlots.notify(changed) }
            }
        }
    }
    /// Read by the page even when it is kept, so its views see each change
    private var revision = 0
    @ObservationIgnored private var builtPage: (revision: Int, page: Page?)?
    /// Until the list is read, so a save never writes over it
    @ObservationIgnored private(set) var loaded = false
    /// Read with no entry lost nor a copy set aside, so what the list doesn't name may be swept
    @ObservationIgnored private(set) var whole = false
    /// Songs whose artwork is still to keep, once songs may download
    @ObservationIgnored var artworkDue: Set<String> = []
    /// Files already checked for embedded art so offline returns skip re-parsing tags
    @ObservationIgnored var embeddedChecked: Set<String> = []
    /// Shared by every caller until it ends
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Songs whose new copies are under way, once per add as adds may overlap, which a removal meanwhile leaves
    @ObservationIgnored private var copying: [String] = []
    /// Chained, and waited on by each copy, so none deletes a newer one
    @ObservationIgnored private var removing: Task<Void, Never>?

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
        audio = AudioDownloader(directory: store.files.appending(path: "Audio", directoryHint: .isDirectory)) { _ in }
    }

    /// Plays from its file, not one failing this session
    public func holds(_ videoId: String) -> Bool {
        fileSlots.observe(videoId)
        return filesStorage[videoId] != nil && !failingStorage.contains(videoId)
    }

    /// Failing or not, so it can be removed
    public func has(_ videoId: String) -> Bool {
        fileSlots.observe(videoId)
        return filesStorage[videoId] != nil
    }

    /// The same file added before, as far as its length tells, not one failing so it can be added again
    public func holds(bytes: Int64, seconds: Double?) -> Bool {
        filesStorage.contains { !failingStorage.contains($0.key) && $0.value.bytes == bytes && $0.value.seconds == seconds }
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
        let meta = "\(Formatting.songs(songs.count)) • \(Formatting.fileSize(bytes))"
        let section = TrackSection(title: String(localized: "Songs"), tracks: songs, mode: .section)
        return Page(header: PageHeader(title: String(localized: "Your files"), meta: meta), sections: [.tracks(section)])
    }

    /// One file at a time, a second for a song replacing the first only once copied whole, each saved as it lands
    public func add(_ picked: [PickedAudio]) async {
        await load()
        guard loaded else {
            toasts.yield(String(localized: "Couldn't add files. Try again."))
            return
        }
        if !picked.isEmpty { store.files.keepOutOfBackups() }
        var added: [String] = []
        var unknown: [String] = []
        var full = false
        for file in picked {
            guard let seconds = file.tags.seconds else { continue }
            let id = file.song.id
            copying.append(id)
            defer { if let at = copying.firstIndex(of: id) { copying.remove(at: at) } }
            await removing?.value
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
            let codec: AudioCodec = switch file.tags.format {
            case kAudioFormatFLAC: .flac
            case kAudioFormatAppleLossless: .alac
            default: .aac
            }
            filesStorage[id] = YourFile(track: file.song.unrated, bytes: file.tags.bytes, seconds: seconds, loudness: loudness, added: .now, codec: codec)
            failingStorage.remove(id)
            revision += 1
            fileSlots.notify(id)
            embeddedChecked.remove(id)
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
        guard filesStorage.removeValue(forKey: videoId) != nil else { return }
        failingStorage.remove(videoId)
        revision += 1
        fileSlots.notify(videoId)
        artworkDue.remove(videoId)
        embeddedChecked.remove(videoId)
        changed()
        downloads?.letGo([videoId])
        removeCopies([videoId])
    }

    public func removeAll() {
        // Never a list that won't read written over with nothing
        guard !filesStorage.isEmpty else { return }
        let ids = Array(filesStorage.keys)
        filesStorage.removeAll()
        failingStorage.removeAll()
        revision += 1
        fileSlots.notify(ids)
        artworkDue.removeAll()
        embeddedChecked.removeAll()
        changed()
        downloads?.letGo(ids)
        removeCopies(ids)
    }

    /// A copy under way replaces its song's old one, left a stray till the next sweep should the copy fail
    private func removeCopies(_ ids: [String]) {
        let ids = ids.filter { !copying.contains($0) }
        guard !ids.isEmpty else { return }
        removing = Task { [audio, removing] in
            await removing?.value
            await audio.remove(ids)
        }
    }

    /// Keeps embedded file artwork locally first at zero wire cost, falling back to YouTube only when missing and allowed
    func keepArtwork() async {
        guard !artworkDue.isEmpty else { return }
        let canFetch = downloads?.canDownload == true
        // Offline or cellular, skip files already known to have no embedded artwork
        let due = canFetch ? Array(artworkDue) : artworkDue.filter { !embeddedChecked.contains($0) }
        guard !due.isEmpty else { return }
        let checked = embeddedChecked
        let songs = due.compactMap { id in
            files[id]?.track.thumbnail.map { (id: id, art: $0, file: audio.file(for: id), checkEmbedded: !checked.contains(id)) }
        }
        artworkDue.subtract(due)
        let result = await Self.keepArtwork(songs, in: store.downloads, fetching: canFetch)
        if !result.checked.isEmpty {
            embeddedChecked.formUnion(result.checked.filter { files[$0] != nil })
        }
        if !result.remaining.isEmpty {
            artworkDue.formUnion(result.remaining.filter { files[$0] != nil })
        }
    }

    @concurrent
    private static func keepArtwork(
        _ songs: [(id: String, art: String, file: URL, checkEmbedded: Bool)], in downloads: URL, fetching: Bool
    ) async -> (remaining: [String], checked: [String]) {
        var remaining: [String] = []
        var checked: [String] = []
        for song in songs {
            if ImagePipeline.shared.hasKept(song.art, in: downloads) { continue }
            if song.checkEmbedded {
                checked.append(song.id)
                if let picture = FileTags.picture(reading: song.file),
                   ImagePipeline.shared.keepEmbedded(picture, for: song.art, in: downloads) != nil {
                    continue
                }
            }
            if fetching {
                await ImagePipeline.shared.keep(song.art, in: downloads)
            } else {
                remaining.append(song.id)
            }
        }
        return (remaining, checked)
    }

    /// The lyrics tagged in the file, read off the main actor
    @concurrent
    static func lyrics(in file: URL) async -> Lyrics? {
        Lyrics(embedded: FileTags.lyrics(reading: file))
    }

    /// YouTube's for the songs, kept only for files still without any
    private func fillLoudness(of ids: [String]) async {
        guard !ids.isEmpty, downloads?.online != false else { return }
        var filled = false
        for (id, loudness) in await Self.loudness(of: ids, music: music) {
            guard var file = filesStorage[id], file.loudness == nil else { continue }
            file.loudness = loudness
            filesStorage[id] = file
            filled = true
        }
        // After an add, whose own save this may overtake
        if filled { store.save(filesStorage, to: .files, droppingSetAside: !whole) }
    }

    /// A few at a time, fetching only loudness metadata without stream format lists
    @concurrent
    private static func loudness(of ids: [String], music: any MusicService) async -> [String: Double] {
        var found: [String: Double] = [:]
        await ids.concurrently(loudnessAtOnce) { id in
            // Shortcut, no loudness plays as it is, measure the file if users find theirs too loud
            (id: id, loudness: try? await music.loudness(videoId: id))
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

    /// The user's own change, which alone lets the next launch sweep
    private func changed() {
        store.save(filesStorage, to: .files, droppingSetAside: !whole)
        downloads?.filesChanged()
    }

    /// Its file, itag 0 so its key is no download's
    func stream(for videoId: String) -> ResolvedStream? {
        guard !failingStorage.contains(videoId), let file = filesStorage[videoId] else { return nil }
        return ResolvedStream(
            url: audio.file(for: videoId), headers: [:], itag: 0, codec: file.codec ?? .flac, contentLength: file.bytes,
            bitrate: Int(Double(file.bytes) * 8 / max(file.seconds, 1)), duration: file.seconds, loudnessDb: file.loudness
        )
    }

    func holds(_ url: URL) -> Bool {
        audio.holds(url)
    }

    /// True when the song's file was playing, so the song plays on without it
    func failed(_ videoId: String, at url: URL) -> Bool {
        guard stream(for: videoId)?.url == url else { return false }
        failingStorage.insert(videoId)
        fileSlots.notify(videoId)
        downloads?.filesChanged()
        return true
    }

    /// Before the player restores its song, which may be one of these, and as the app comes back should the list have
    /// been locked
    public func load() async {
        guard !loaded else { return }
        if loading == nil {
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

    /// Nil while locked, a list that won't read whole left as it is, as a newer version may have written it
    @concurrent
    private static func read(_ store: FileStore, _ audio: AudioDownloader) async -> (files: [String: YourFile], whole: Bool)? {
        guard let status = store.readStatus([String: Readable<YourFile>].self, from: .files) else { return nil }
        if status.exists {
            store.files.keepOutOfBackups()
            store.excludeFromBackups(.files)
        }
        guard let saved = status.value else {
            // None yet is whole, unless an older build set one aside
            return ([:], !status.exists && !status.setAside)
        }
        let files = saved.compactMapValues(\.value)
        let whole = files.count == saved.count && !status.setAside
        if whole { await audio.removeAll(except: Set(files.keys)) }
        let names = audio.directory.fileNames()
        return (files.filter { names.contains($0.key) || audio.file(for: $0.key).exists }, whole)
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
        nextWantedIndex = 0
        reconcile()
    }
}
