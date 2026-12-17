import CoreML
import CryptoKit
import Foundation
import os
import Synchronization

/// A snapshot of the compiled models on disk. An interrupted update can leave a usable subset.
public struct AutomixModels: Equatable, Sendable {
    enum Model: String, CaseIterable, Sendable {
        case beats = "BeatThis-final0-int8"
        case events = "LilyEvents-fmn10-fp16-v1"
        case vocals = "LilyVocals-umxhq-fp16-v1"

        var compiledName: String {
            // Keep the directory from the original beat-only download.
            self == .beats ? "BeatThis-final0-int8-v1.mlmodelc" : rawValue + ".mlmodelc"
        }

        var parts: [Part] {
            switch self {
            case .beats:
                [
                    Part("Manifest.json", 617,
                         "68b480a0b70eed56be7cc568d4f87111490b50ca685a69010f3c7286e7e03331"),
                    Part("Data/com.apple.CoreML/model.mlmodel", 273_330,
                         "cff79633eb85950e09e7bbb9a3759b0c5a94b4346db3357e66092d8b02adc7f8"),
                    Part("Data/com.apple.CoreML/weights/weight.bin", 20_477_504,
                         "87a46d36db06fd8e5ddac80a377af8e47eae5dbde637cedb405000ec95cf8767"),
                ]
            case .events:
                [
                    Part("Manifest.json", 617,
                         "6bc1e87fd88ea9a1adc1222eb291aac33da5118a0ca2fa84a7bc012f2c70df8e"),
                    Part("Data/com.apple.CoreML/model.mlmodel", 114_620,
                         "726a37460e7791a1172c0ebb7d3cf2a1eeebe36ca943ce1378080587d815fdda"),
                    Part("Data/com.apple.CoreML/weights/weight.bin", 5_943_872,
                         "a25a2fb9b68c341a556a910d7035efe2aeb494ae4a15a72aa5f0f2ec1473062d"),
                ]
            case .vocals:
                [
                    Part("Manifest.json", 617,
                         "fbb757e112578aad387d29544d68bfedbbbbf0479fbf9a579f6102e03300f26c"),
                    Part("Data/com.apple.CoreML/model.mlmodel", 15_592,
                         "fb602b994652f7403ec97cfd4a6e939602537ccc3ffc92ee6e1a2f405e47f087"),
                    Part("Data/com.apple.CoreML/weights/weight.bin", 14_288_652,
                         "950f6c9095e92669f060b13c75995e09c7b423e9e405beef133317ce7ac8d600"),
                ]
            }
        }
    }

    struct Part: Sendable {
        let path: String
        let size: Int64
        let sha256: String

        init(_ path: String, _ size: Int64, _ sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    /// Smallest compile last so larger compiles overlap with the next model's download
    static let installOrder: [Model] = [.beats, .vocals, .events]

    private var urls: [Model: URL] = [:]
    public init() {}

    public var beats: URL? { urls[.beats] }
    public var events: URL? { urls[.events] }
    public var vocals: URL? { urls[.vocals] }
    public var isEmpty: Bool { urls.isEmpty }
    public var isComplete: Bool { urls.count == Model.allCases.count }
    var missing: [Model] { Self.installOrder.filter { urls[$0] == nil } }
    public var downloadBytes: Int64 { missing.reduce(0) { total, model in model.parts.reduce(total) { $0 + $1.size } } }

    private static let release = "/Visxoz/Lily-ios/releases/download/models-v1/"
    private static let assetHost = "release-assets.githubusercontent.com"
    static let folder = URL.applicationSupportDirectory.appending(path: "Lily/Models", directoryHint: .isDirectory)

    static let damaged = YTMError(.network, String(localized: "The Automix model download was damaged. Try again."))
    static let noRoom = YTMError(.unavailable, String(localized: "There's no room for the Automix models. Free some space and try again."))
    private static let unusable = YTMError(.unavailable, String(localized: "An Automix model couldn't be set up on this phone."))
    private static let installing = Joined<String, Void>()
    private static let listeners = ProgressListeners()
    private static let log = Logger(subsystem: "Lily", category: "AutomixModels")

    @concurrent
    public static func installed() async -> Self { installed(in: folder) }

    static func installed(in folder: URL) -> Self {
        var result = Self()
        for model in Model.allCases {
            let url = folder.appending(path: model.compiledName, directoryHint: .isDirectory)
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                result.urls[model] = url
            }
        }
        return result
    }

    @concurrent
    public static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await joinInstall(using: installing, listeners: listeners, key: release, progress: progress) { report in
            try await install(in: folder, progress: report)
        }
    }

    static func joinInstall(
        using joined: Joined<String, Void>, listeners: ProgressListeners, key: String,
        progress: @escaping @Sendable (Double) -> Void,
        work: @escaping @Sendable (PercentReport) async throws -> Void
    ) async throws {
        let id = listeners.add(progress)
        defer { listeners.remove(id) }
        try await joined.value(for: key) {
            listeners.reset()
            defer { listeners.reset() }
            try await work(PercentReport { listeners.send($0) })
        }
    }

    @concurrent
    public static func remove() async throws { try remove(in: folder) }

    /// Renamed away first, as a delete cut short would leave a part that looks installed
    static func remove(in folder: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        let trash = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        try files.moveItem(at: folder, to: trash.appending(path: folder.lastPathComponent, directoryHint: .isDirectory))
        // Gone once moved, the system reclaims what a failed delete leaves
        try? files.removeItem(at: trash)
    }

    typealias PartFetcher = @Sendable (
        _ name: String, _ file: URL, _ size: Int64, _ progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Void
    typealias ModelCompiler = @Sendable (_ package: URL) async throws -> URL

    /// Commit each package separately. Cancelling a later download keeps every working model.
    static func install(in folder: URL, progress: PercentReport) async throws {
        try await install(
            in: folder, progress: progress,
            fetch: { name, file, size, report in try await download(name, to: file, size: size, progress: report) },
            compile: { try await MLModel.compileModel(at: $0) }
        )
    }

    static func install(
        in folder: URL, progress: PercentReport, fetch: @escaping PartFetcher, compile: @escaping ModelCompiler,
        verifyPart: @escaping @Sendable (URL, Int64, String) throws -> Void = verify
    ) async throws {
        let current = installed(in: folder)
        guard !current.isComplete else { return }
        let files = FileManager.default
        let models = current.missing
        let total = current.downloadBytes
        let partBytes = Mutex(Array(repeating: Int64(0), count: models.reduce(0) { $0 + $1.parts.count }))

        var pendingCompile: Task<Void, any Error>?
        var slotOffset = 0

        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            for model in models {
                try Task.checkCancellation()
                let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
                var ownsWork = true
                defer { if ownsWork { try? files.removeItem(at: work) } }

                let package = work.appending(path: model.rawValue + ".mlpackage", directoryHint: .isDirectory)
                let parts = model.parts
                let baseSlot = slotOffset
                slotOffset += parts.count

                let targets: [(slot: Int, part: Part, file: URL, name: String)] = try parts.enumerated().map { offset, part in
                    let file = package.appending(path: part.path, directoryHint: .notDirectory)
                    try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    return (baseSlot + offset, part, file, model.rawValue + "." + file.lastPathComponent)
                }

                // Download the 3 parts together so small files overlap behind weight.bin
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for target in targets {
                        group.addTask {
                            try Task.checkCancellation()
                            try await fetch(target.name, target.file, target.part.size) { written in
                                let clamped = min(written, target.part.size)
                                let sum = partBytes.withLock { bytes -> Int64 in
                                    if clamped > bytes[target.slot] { bytes[target.slot] = clamped }
                                    return bytes.reduce(0, +)
                                }
                                progress(sum, of: total)
                            }
                            try Task.checkCancellation()
                            try verifyPart(target.file, target.part.size, target.part.sha256)
                            let sum = partBytes.withLock { bytes -> Int64 in
                                bytes[target.slot] = target.part.size
                                return bytes.reduce(0, +)
                            }
                            progress(sum, of: total)
                        }
                    }
                    try await group.waitForAll()
                }

                // Wait for the prior model's compile so at most 1 compile and 2 temp folders stay live
                if let previous = pendingCompile {
                    pendingCompile = nil
                    try await awaitCompile(previous)
                }

                try Task.checkCancellation()
                ownsWork = false
                pendingCompile = Task {
                    defer { try? FileManager.default.removeItem(at: work) }
                    try await compileAndCommit(model, package: package, work: work, into: folder, compile: compile)
                }
            }
            if let last = pendingCompile {
                pendingCompile = nil
                try await awaitCompile(last)
            }
            try Task.checkCancellation()
        } catch {
            if let previous = pendingCompile {
                previous.cancel()
                _ = try? await previous.value
            }
            throw Self.surfaced(error)
        }
    }

    private static func awaitCompile(_ task: Task<Void, any Error>) async throws {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func compileAndCommit(
        _ model: Model, package: URL, work: URL, into folder: URL, compile: ModelCompiler
    ) async throws {
        let files = FileManager.default
        try Task.checkCancellation()
        let compiled: URL
        do {
            compiled = try await compile(package)
        } catch {
            try Task.checkCancellation()
            if Self.surfaced(error) as? YTMError == noRoom { throw noRoom }
            log.error("Couldn't compile \(model.rawValue, privacy: .public) (\(error.localizedDescription, privacy: .private))")
            throw unusable
        }
        defer { try? files.removeItem(at: compiled) }
        let staged = work.appending(path: model.compiledName, directoryHint: .isDirectory)
        do {
            try files.moveItem(at: compiled, to: staged)
            staged.excludeFromBackups()
            try Task.checkCancellation()
            let target = folder.appending(path: model.compiledName, directoryHint: .isDirectory)
            try files.moveItem(at: staged, to: target)
        } catch {
            throw Self.surfaced(error)
        }
    }

    /// `progress` hears the bytes written so far
    private static func download(_ name: String, to file: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let url = URL(string: "https://github.com\(release)\(name)"), isRelease(url) else {
            throw YTMError.blocked
        }
        let download = ReleaseDownload(to: file, size: size, progress: progress)
        let task = HTTP.clips.downloadTask(with: url)
        // Set before the task can start or be cancelled, so its end always reaches the slot
        task.delegate = download
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                if download.start(waiter) {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            download.finish(.failure(CancellationError()))
            task.cancel()
        }
    }

    /// Out of space is the usual reason a download's file can't be written
    static func surfaced(_ error: any Error) -> any Error {
        if isOutOfSpace(error) { return noRoom }
        guard let error = error as? URLError else { return error }
        return switch error.code {
        case .cannotCreateFile, .cannotWriteToFile: noRoom
        default: HTTP.surfaced(error)
        }
    }

    private static func isOutOfSpace(_ error: any Error, depth: Int = 0) -> Bool {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC { return true }
        guard depth < 4, let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? any Error else { return false }
        return isOutOfSpace(underlying, depth: depth + 1)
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
        guard let url, isPlainHTTPS(url, host: "github.com") else { return false }
        return url.standardized.path(percentEncoded: true).hasPrefix(release)
    }

    /// GitHub's signed asset host over standard HTTPS alone
    static func isAsset(_ url: URL?) -> Bool {
        guard let url else { return false }
        return isPlainHTTPS(url, host: assetHost)
    }

    private static func isPlainHTTPS(_ url: URL, host: String) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443) && url.host()?.lowercased() == host
    }

    /// One hop, from the release to GitHub's signed asset host
    static func mayRedirect(from: URL?, to: URL?) -> Bool {
        isRelease(from) && isAsset(to)
    }
}

/// A release file's own delegate, so its redirect alone may leave the app's hosts
final class ReleaseDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    private enum Slot {
        case empty
        case waiting(CheckedContinuation<Void, any Error>)
        case finished(Result<Void, any Error>)
    }

    private let size: Int64
    private let file: URL
    private let progress: @Sendable (Int64) -> Void
    /// The waiter and the result may arrive in either order, the first result alone is kept
    private let slot = Mutex(Slot.empty)

    init(to file: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.size = size
        self.file = file
        self.progress = progress
    }

    /// True if already finished before registration so callers skip resuming the task
    func start(_ waiter: CheckedContinuation<Void, any Error>) -> Bool {
        let early = slot.withLock { state -> Result<Void, any Error>? in
            guard case .finished(let result) = state else {
                state = .waiting(waiter)
                return nil
            }
            return result
        }
        if let early { waiter.resume(with: early) }
        return early != nil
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
        AutomixModels.mayRedirect(from: response.url, to: request.url) ? request : nil
    }

    private var isFinished: Bool {
        slot.withLock {
            if case .finished = $0 { true } else { false }
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(YTMError(status: http.statusCode)))
            downloadTask.cancel()
            return
        }
        guard totalBytesWritten <= size, totalBytesExpectedToWrite <= size else {
            finish(.failure(AutomixModels.damaged))
            downloadTask.cancel()
            return
        }
        progress(totalBytesWritten)
    }

    /// The session removes its temporary file when this callback returns.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard !isFinished else { return }
        if let url = downloadTask.response?.url, !AutomixModels.isRelease(url), !AutomixModels.isAsset(url) {
            finish(.failure(YTMError.blocked))
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(YTMError(status: http.statusCode)))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: file)
        } catch {
            finish(.failure(AutomixModels.surfaced(error)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        finish(Result {
            if let error { throw AutomixModels.surfaced(error) }
            guard (200..<300).contains(status) else { throw YTMError(status: status) }
        })
    }
}

/// Fans out download progress to every caller sharing an active install
final class ProgressListeners: Sendable {
    private final class Listener: Sendable {
        private let report: @Sendable (Double) -> Void
        private let lastSent = Mutex(-Double.infinity)

        init(_ report: @escaping @Sendable (Double) -> Void) {
            self.report = report
        }

        func deliver(_ value: Double) {
            lastSent.withLock { last in
                guard value > last else { return }
                last = value
                report(value)
            }
        }
    }

    private struct State {
        var nextID: UInt64 = 0
        var observers: [UInt64: Listener] = [:]
        var latest: Double?
    }

    private let state = Mutex(State())

    func add(_ observer: @escaping @Sendable (Double) -> Void) -> UInt64 {
        let listener = Listener(observer)
        let (id, latest) = state.withLock { state -> (UInt64, Double?) in
            let id = state.nextID
            state.nextID += 1
            state.observers[id] = listener
            return (id, state.latest)
        }
        if let latest { listener.deliver(latest) }
        return id
    }

    func remove(_ id: UInt64) {
        state.withLock { state in
            state.observers.removeValue(forKey: id)
            if state.observers.isEmpty { state.latest = nil }
        }
    }

    func reset() {
        state.withLock { $0.latest = nil }
    }

    func send(_ value: Double) {
        let observers = state.withLock { state -> [Listener] in
            guard value > (state.latest ?? -1) else { return [] }
            state.latest = value
            return Array(state.observers.values)
        }
        for observer in observers { observer.deliver(value) }
    }
}
