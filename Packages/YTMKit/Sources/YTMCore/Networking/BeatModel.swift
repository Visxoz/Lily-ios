import CoreML
import CryptoKit
import Foundation
import os
import Synchronization

/// Beat This!, the neural beat tracker Automix seeds its grid with, fetched on the user's tap from a pinned release
public enum BeatModel {
    private struct Part {
        /// After the release's file prefix
        let name: String
        /// Within the .mlpackage
        let path: String
        let size: Int64
        let sha256: String
    }

    private static let parts = [
        Part(
            name: "Manifest.json", path: "Manifest.json", size: 617,
            sha256: "68b480a0b70eed56be7cc568d4f87111490b50ca685a69010f3c7286e7e03331"
        ),
        Part(
            name: "model.mlmodel", path: "Data/com.apple.CoreML/model.mlmodel", size: 273_330,
            sha256: "cff79633eb85950e09e7bbb9a3759b0c5a94b4346db3357e66092d8b02adc7f8"
        ),
        Part(
            name: "weight.bin", path: "Data/com.apple.CoreML/weights/weight.bin", size: 20_477_504,
            sha256: "87a46d36db06fd8e5ddac80a377af8e47eae5dbde637cedb405000ec95cf8767"
        ),
    ]
    public static let downloadBytes: Int64 = parts.reduce(0) { $0 + $1.size }

    /// A fixed tag, never latest, so the files always match their hashes
    private static let release = "/Visxoz/Lily-ios/releases/download/models-v1/"
    private static let filePrefix = "BeatThis-final0-int8."
    private static let assetHost = "release-assets.githubusercontent.com"
    /// Versioned with the release so an older copy is never loaded
    static let compiledName = "BeatThis-final0-int8-v1.mlmodelc"
    static let folder = URL.applicationSupportDirectory.appending(path: "Lily/Models", directoryHint: .isDirectory)

    static let damaged = YTMError(.network, String(localized: "The beat model download was damaged. Try again."))
    static let noRoom = YTMError(.unavailable, String(localized: "There's no room for the beat model. Free some space and try again."))
    private static let unusable = YTMError(.unavailable, String(localized: "The beat model couldn't be set up on this phone."))
    private static let installing = Joined<String, URL>()
    private static let log = Logger(subsystem: "Lily", category: "BeatModel")

    /// Only ever moved in whole, so one there is complete
    public static var installed: URL? { installed(in: folder) }

    /// Joins an install already under way, whose caller alone hears its progress
    @concurrent
    public static func install(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let installed { return installed }
        return try await installing.value(for: compiledName) { try await install(in: folder, progress: PercentReport(progress)) }
    }

    /// Older versions go too
    public static func remove() throws { try remove(in: folder) }

    /// Renamed away first, as a delete cut short would leave a part that looks installed
    static func remove(in folder: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        let trash = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        try files.moveItem(at: folder, to: trash.appending(path: folder.lastPathComponent, directoryHint: .isDirectory))
        // Gone once moved, the system reclaims what a failed delete leaves
        try? files.removeItem(at: trash)
    }

    static func installed(in folder: URL) -> URL? {
        let compiled = folder.appending(path: compiledName, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: compiled.path(percentEncoded: false)) ? compiled : nil
    }

    private static func install(in folder: URL, progress: PercentReport) async throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // On the folder's volume so the last move is a rename, and reclaimed by the system after a crash
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? files.removeItem(at: work) }
        let package = work.appending(path: "BeatThis.mlpackage", directoryHint: .isDirectory)
        var done: Int64 = 0
        for part in parts {
            let file = package.appending(path: part.path, directoryHint: .notDirectory)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let before = done
            try await download(part.name, to: file) { progress(before + $0, of: downloadBytes) }
            try verify(file, size: part.size, sha256: part.sha256)
            done += part.size
        }
        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: package)
        } catch {
            log.error("The beat model couldn't compile: \(error.localizedDescription, privacy: .private)")
            throw unusable
        }
        defer { try? files.removeItem(at: compiled) }
        let staged = work.appending(path: compiledName, directoryHint: .isDirectory)
        try files.moveItem(at: compiled, to: staged)
        // Before the move, so a kill between never leaves it backed up
        staged.excludeFromBackups()
        try Task.checkCancellation()
        let target = folder.appending(path: compiledName, directoryHint: .isDirectory)
        try files.moveItem(at: staged, to: target)
        // Older versions
        for item in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != compiledName {
            try? files.removeItem(at: item)
        }
        return target
    }

    /// `progress` hears the bytes written so far
    private static func download(_ name: String, to file: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let url = URL(string: "https://github.com\(release)\(filePrefix)\(name)"), isRelease(url) else {
            throw YTMError.blocked
        }
        let download = ReleaseDownload(to: file, progress: progress)
        let task = HTTP.clips.downloadTask(with: url)
        // Set before the task can start or be cancelled, so its end always reaches the slot
        task.delegate = download
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                download.wait(waiter)
                task.resume()
            }
        } onCancel: {
            task.cancel()
            download.finish(.failure(CancellationError()))
        }
    }

    /// Out of space is the usual reason a download's file can't be written
    static func surfaced(_ error: URLError) -> any Error {
        switch error.code {
        case .cannotCreateFile, .cannotWriteToFile: noRoom
        default: HTTP.surfaced(error)
        }
    }

    /// Deletes a file of the wrong size or hash so a retry starts clean
    static func verify(_ file: URL, size: Int64, sha256: String) throws {
        let actual = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard actual.map({ Int64($0) }) == size, (try? digest(of: file)) == sha256 else {
            try? FileManager.default.removeItem(at: file)
            throw damaged
        }
    }

    private static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        // Each chunk freed once hashed, not when the task ends
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().hex
    }

    /// The pinned release on github.com, nowhere else
    static func isRelease(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.host()?.lowercased() == "github.com" else { return false }
        return url.standardized.path(percentEncoded: true).hasPrefix(release)
    }

    /// One hop, from the release to GitHub's signed asset host
    static func mayRedirect(from: URL?, to: URL?) -> Bool {
        isRelease(from) && to?.scheme?.lowercased() == "https" && to?.host()?.lowercased() == assetHost
    }
}

/// A release file's own delegate, so its redirect alone may leave the app's hosts
final class ReleaseDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    private enum Slot {
        case empty
        case waiting(CheckedContinuation<Void, any Error>)
        case finished(Result<Void, any Error>)
    }

    private let file: URL
    private let progress: @Sendable (Int64) -> Void
    /// The waiter and the result may arrive in either order, the first result alone is kept
    private let slot = Mutex(Slot.empty)

    init(to file: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.progress = progress
    }

    func wait(_ waiter: CheckedContinuation<Void, any Error>) {
        let early = slot.withLock { state -> Result<Void, any Error>? in
            guard case .finished(let result) = state else {
                state = .waiting(waiter)
                return nil
            }
            return result
        }
        if let early { waiter.resume(with: early) }
    }

    func finish(_ result: Result<Void, any Error>) {
        let waiter = slot.withLock { state -> CheckedContinuation<Void, any Error>? in
            switch state {
            case .empty:
                state = .finished(result)
                return nil
            case .waiting(let waiter):
                state = .finished(result)
                return waiter
            case .finished:
                return nil
            }
        }
        waiter?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        BeatModel.mayRedirect(from: response.url, to: request.url) ? request : nil
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        progress(totalBytesWritten)
    }

    /// Moved whatever the status, as a failed one throws below and its folder goes, the file is gone once this returns
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        try? FileManager.default.moveItem(at: location, to: file)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        finish(Result {
            if let error = error as? URLError { throw BeatModel.surfaced(error) }
            if let error { throw error }
            guard (200..<300).contains(status) else { throw YTMError(status: status) }
        })
    }
}
