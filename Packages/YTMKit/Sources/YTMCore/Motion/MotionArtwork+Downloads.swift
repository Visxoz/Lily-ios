import AVFoundation
import CoreGraphics
import Foundation
import os

/// Shared clip downloads, stills and on-disk LRU trimming
extension MotionArtwork {
    /// Clips kept on disk, about 25 Apple covers, or 50 Canvases, with stills alongside
    static let diskLimit = 200 << 20
    /// Upper bound on any single clip, so a malformed playlist or an ignored Range never keeps a huge file
    static let maxClipBytes: Int64 = 32 << 20
    /// A still's shorter side, matching Apple's 480x640 and 480x480 stills
    static let stillEdge = 480

    /// Joins the clip's download, or starts it, Canvases cancel immediately when abandoned, album clips linger briefly
    func share(_ file: URL, from cover: MotionCover, shape: MotionShape, canvas: Bool, cellular: Bool) async -> URL? {
        guard !Task.isCancelled else { return nil }
        // One allowed on cellular isn't joined once only Wi-Fi is
        if !cellular, downloads[file]?.cellular == true { stop(file) }
        let download = downloads[file] ?? start(file, from: cover, shape: shape, canvas: canvas, cellular: cellular)
        download.linger?.cancel()
        downloads[file]?.linger = nil
        downloads[file]?.waiters += 1
        return await withTaskCancellationHandler {
            await download.task.value
        } onCancel: {
            Task { await self.leave(file, id: download.id) }
        }
    }

    private func start(_ file: URL, from cover: MotionCover, shape: MotionShape, canvas: Bool, cellular: Bool) -> Download {
        let id = nextID
        nextID += 1
        beginWrite()
        let task = Task { [weak self, directory] in
            let saved = await Self.download(cover, shape: shape, to: file, in: directory, canvas: canvas, cellular: cellular) { [weak self] clip in
                guard let self else { throw CancellationError() }
                try await self.install(clip, at: file, id: id)
            }
            await self?.finish(file, id: id, saved: saved != nil)
            return saved
        }
        let download = Download(id: id, task: task, cellular: cellular, canvas: canvas, waiters: 0)
        downloads[file] = download
        return download
    }

    private func finish(_ file: URL, id: UInt64, saved: Bool) {
        if saved { resetStillTrimCount() }
        endWrite()
        if downloads[file]?.id == id { downloads.removeValue(forKey: file)?.linger?.cancel() }
    }

    func stop(_ file: URL) {
        guard let download = downloads.removeValue(forKey: file) else { return }
        download.linger?.cancel()
        download.task.cancel()
    }

    private func leave(_ file: URL, id: UInt64) {
        guard downloads[file]?.id == id else { return }
        downloads[file]?.waiters -= 1
        guard let download = downloads[file], download.waiters == 0 else { return }
        if download.canvas {
            // A Canvas belongs to one song alone, so no next song can reuse it
            stop(file)
            return
        }
        // Give the next song on this album a chance to join, a join cancels the timer without waking the actor
        downloads[file]?.linger = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            await self?.endLinger(file, id: id)
        }
    }

    private func endLinger(_ file: URL, id: UInt64) {
        guard !Task.isCancelled, downloads[file]?.id == id, downloads[file]?.waiters == 0 else { return }
        stop(file)
    }

    /// Keep the final rename on the actor so a sign out or replacement can't slip between checking and saving
    func install(_ clip: URL, at file: URL, id: UInt64) throws {
        guard !Task.isCancelled, downloads[file]?.id == id else { throw CancellationError() }
        try Self.place(clip, at: file)
    }

    /// A rename replaces a kept clip atomically
    static func place(_ clip: URL, at file: URL) throws {
        guard rename(clip.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func mediaRequest(for media: HLSPlaylist.MediaFile, cellular: Bool) -> URLRequest {
        var request = MotionLookup.request(media.url, cellular: cellular)
        if let byteEnd = media.byteEnd, byteEnd > 0 {
            let capped = min(byteEnd, maxClipBytes)
            request.setValue("bytes=0-\(capped - 1)", forHTTPHeaderField: "Range")
        }
        return request
    }

    /// Rejects empty clips or downloads larger than the clip cap
    static func validateDownloadedClip(_ file: URL, expectedMaxBytes: Int64 = maxClipBytes) throws {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0 else { throw YTMError.unreadable }
        guard size <= expectedMaxBytes else { throw YTMError(status: 413) }
    }

    /// A Canvas's file cut to the tall shape, Tidal's 640px file, or the one file an Apple cover's segments are ranges
    /// of, moved into place so it's whole or absent
    @concurrent
    private static func download(
        _ cover: MotionCover, shape: MotionShape, to file: URL, in directory: URL, canvas: Bool, cellular: Bool,
        install: @Sendable (URL) async throws -> Void
    ) async -> URL? {
        do {
            let playlist = cover.video.pathExtension == "m3u8"
            let media = playlist
                ? try await mediaFile(of: cover.video, shape: shape, cellular: cellular)
                : HLSPlaylist.MediaFile(url: cover.video, byteEnd: nil)
            if let byteEnd = media.byteEnd, byteEnd > maxClipBytes {
                throw YTMError(status: 413)
            }
            try Task.checkCancellation()
            let downloaded = try await ThirdParty.shared.download(for: mediaRequest(for: media, cellular: cellular))
            // Gone once moved or cut into another file
            defer { try? FileManager.default.removeItem(at: downloaded) }
            try validateDownloadedClip(downloaded)
            try Task.checkCancellation()
            // Only a Canvas is cut, as Apple's and Tidal's come in their shape already
            let clip = try (canvas ? CleanAperture.tall(downloaded) : nil) ?? downloaded
            defer { if clip != downloaded { try? FileManager.default.removeItem(at: clip) } }
            // Recreated each time, as the system may empty Caches
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await install(clip)
            trim(directory, keeping: file)
            return file
        } catch is CancellationError {
            return nil
        } catch {
            Logger.motion.error("A moving cover couldn't be downloaded: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }

    private static func mediaFile(of master: URL, shape: MotionShape, cellular: Bool) async throws -> HLSPlaylist.MediaFile {
        // Playlists sit on the clip host, so keeping them on `HTTP.clips` reuses its TLS connection for the clip
        let masterText = String(decoding: try await MotionLookup.fetch(master, cellular: cellular, session: HTTP.clips), as: UTF8.self)
        guard let variant = HLSPlaylist.variant(inMaster: masterText, at: master, shape: shape, cellular: cellular) else {
            throw YTMError(.parse, "The cover's playlist has no video.")
        }
        let variantText = String(decoding: try await MotionLookup.fetch(variant, cellular: cellular, session: HTTP.clips), as: UTF8.self)
        guard let media = HLSPlaylist.mediaFile(inVariant: variantText, at: variant) else {
            throw YTMError(.parse, "The cover's video isn't one file.")
        }
        return media
    }

    @concurrent
    static func decode(_ file: URL) async -> CGImage? {
        (try? Data(contentsOf: file)).flatMap { ImagePipeline.decode($0, edge: stillEdge) }
    }

    /// For a clip with no still beside it, as a Canvas or Tidal's, or where Apple has none or the clip landed first
    @concurrent
    static func still(of clip: URL, savingTo file: URL) async -> CGImage? {
        let frames = AVAssetImageGenerator(asset: AVURLAsset(url: clip))
        frames.maximumSize = CGSize(width: stillEdge, height: stillEdge * 4 / 3)
        frames.appliesPreferredTrackTransform = true
        guard let still = try? await frames.image(at: .zero).image else { return nil }
        try? ImagePipeline.jpeg(still)?.write(to: file, options: .atomic)
        return still
    }

    /// Kept only if it decodes, so a bad answer isn't kept for good
    @concurrent
    static func fetch(_ still: URL, to file: URL, in directory: URL, cellular: Bool) async -> CGImage? {
        do {
            let data = try await MotionLookup.fetch(still, cellular: cellular)
            guard let image = ImagePipeline.decode(data, edge: stillEdge) else { throw YTMError(.parse, "The cover's still isn't an image.") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return image
        } catch is CancellationError {
            return nil
        } catch {
            Logger.motion.error("A moving cover's still couldn't be had: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }

    /// Clips and stills only, as the misses and sign-ins beside them are no cache to clear
    public func clipBytes() -> Int64 {
        directory.folderBytes(counting: Self.isCover)
    }

    /// One playing keeps going, as its open file outlives the removal
    public func clearClips() {
        beginWrite()
        defer { endWrite() }
        directory.removeFiles(where: Self.isCover)
    }

    private static func isCover(_ file: URL) -> Bool {
        ["mp4", "jpg"].contains(file.pathExtension)
    }

    /// Deletes the clips and stills used longest ago until the rest fit the limit, never the cover just kept
    static func trim(_ directory: URL, keeping kept: URL, limit: Int = diskLimit) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        let entries = files.filter(isCover).compactMap { file -> (file: URL, used: Date, size: Int)? in
            guard let values = try? file.resourceValues(forKeys: keys), let used = values.contentModificationDate,
                  let size = values.fileSize
            else { return nil }
            return (file, used, size)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > limit else { return }
        // A cover's clip and still go together, so neither is left without the other
        let kept = kept.deletingPathExtension().lastPathComponent
        let covers = Dictionary(grouping: entries) { $0.file.deletingPathExtension().lastPathComponent }
            .compactMap { name, group -> (used: Date, entries: [(file: URL, used: Date, size: Int)])? in
                guard name != kept else { return nil }
                let latest = group.reduce(Date.distantPast) { max($0, $1.used) }
                return (latest, group)
            }
            .sorted { $0.used < $1.used }
        for cover in covers {
            guard total > limit else { break }
            for entry in cover.entries where (try? FileManager.default.removeItem(at: entry.file)) != nil { total -= entry.size }
        }
    }
}
