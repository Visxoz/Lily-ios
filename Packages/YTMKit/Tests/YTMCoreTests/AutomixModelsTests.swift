import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct AutomixModelsTests {
    private static let release = URL(string: "https://github.com/Visxoz/Lily-ios/releases/download/models-v1/BeatThis-final0-int8.weight.bin")
    private static let assets = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x")

    @Test func onlyThePinnedReleaseIsFetched() {
        #expect(AutomixModels.isRelease(Self.release))
        #expect(AutomixModels.isRelease(URL(string: "https://github.com:443/Visxoz/Lily-ios/releases/download/models-v1/x")))
        for refused in [
            "http://github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://user@github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://user:pass@github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://github.com:444/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://github.com.example.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://www.github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://github.com/Visxoz/Other/releases/download/models-v1/x",
            "https://github.com/Visxoz/Lily-ios/releases/latest/download/Lily.ipa",
            "https://github.com/Visxoz/Lily-ios/releases/download/models-v1/../v9/x",
        ] {
            #expect(!AutomixModels.isRelease(URL(string: refused)), "\(refused)")
        }
    }

    @Test func itsRedirectGoesOneHopToGitHubsAssetHostOnly() {
        #expect(AutomixModels.mayRedirect(from: Self.release, to: Self.assets))
        #expect(AutomixModels.mayRedirect(from: Self.release, to: URL(string: "https://release-assets.githubusercontent.com:443/x")))
        for refused in [
            "https://objects.githubusercontent.com/x",
            "https://raw.githubusercontent.com/x",
            "https://a.release-assets.githubusercontent.com/x",
            "https://release-assets.githubusercontent.com.example.com/x",
            "http://release-assets.githubusercontent.com/x",
            "https://user@release-assets.githubusercontent.com/x",
            "https://user:pass@release-assets.githubusercontent.com/x",
            "https://release-assets.githubusercontent.com:444/x",
        ] {
            #expect(!AutomixModels.mayRedirect(from: Self.release, to: URL(string: refused)), "\(refused)")
        }
        #expect(!AutomixModels.mayRedirect(from: Self.assets, to: Self.assets), "no onward hop")
        #expect(!AutomixModels.mayRedirect(from: URL(string: "https://github.com/Visxoz/Lily-ios/releases/latest/download/x"), to: Self.assets))
    }

    @Test func onlyTheExactFileIsKept() throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-beat-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "part", directoryHint: .notDirectory)
        let body = Data("beats".utf8)
        let hash = SHA256.hash(data: body).hex
        let kept = { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }

        try body.write(to: file)
        try AutomixModels.verify(file, size: 5, sha256: hash)
        #expect(kept())
        #expect(throws: AutomixModels.damaged) { try AutomixModels.verify(file, size: 6, sha256: hash) }
        #expect(!kept(), "a damaged file is deleted")
        try body.write(to: file)
        #expect(throws: AutomixModels.damaged) { try AutomixModels.verify(file, size: 5, sha256: SHA256.hash(data: Data("other".utf8)).hex) }
        #expect(!kept())
        #expect(throws: AutomixModels.damaged, "missing") { try AutomixModels.verify(file, size: 5, sha256: hash) }
    }

    @Test func theModelIsFoundVersionedInLilysModelsFolder() throws {
        #expect(AutomixModels.folder.lastPathComponent == "Models")
        #expect(AutomixModels.folder.deletingLastPathComponent() == URL.applicationSupportDirectory.appending(path: "Lily", directoryHint: .isDirectory))
        let folder = URL.temporaryDirectory.appending(path: "ytm-models-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AutomixModels.installed(in: folder).isEmpty)
        let compiled = folder.appending(path: "BeatThis-final0-int8-v1.mlmodelc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        #expect(AutomixModels.installed(in: folder).beats == compiled)
    }

    @Test func downloadsOnlyMissingPackagesAndKeepsTheLegacyBeatDirectory() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let all = AutomixModels.installed(in: folder)
        #expect(all.isEmpty && all.downloadBytes == 41_115_421)
        let beat = folder.appending(path: "BeatThis-final0-int8-v1.mlmodelc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: beat, withIntermediateDirectories: true)
        let upgrade = AutomixModels.installed(in: folder)
        #expect(upgrade.beats == beat && upgrade.events == nil && upgrade.vocals == nil)
        #expect(!upgrade.isComplete && upgrade.downloadBytes == 20_363_970)
        for model in [AutomixModels.Model.events, .vocals] {
            let url = folder.appending(path: model.compiledName, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let installed = AutomixModels.installed(in: folder)
            #expect(installed.downloadBytes == (model == .events ? 14_304_861 : 0))
            #expect(installed.beats == beat && installed.events != nil)
        }
        try await AutomixModels.install(in: folder, progress: PercentReport { _ in Issue.record("Already installed") })
        #expect(AutomixModels.installed(in: folder).isComplete)
    }

    @Test func removingTakesTheWholeFolder() throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-models-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try AutomixModels.remove(in: folder)
        let compiled = folder.appending(path: AutomixModels.Model.beats.compiledName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        try AutomixModels.remove(in: folder)
        #expect(AutomixModels.installed(in: folder).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    @Test func aFailedMoveSurvivesDownloadCompletion() async throws {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let download = ReleaseDownload(to: missing.appending(path: "part"), size: 5, progress: { _ in })
        let task = URLSession.shared.downloadTask(with: try #require(Self.release))
        download.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: missing)
        download.finish(.success(()))
        await #expect(throws: CocoaError.self) {
            try await withCheckedThrowingContinuation { _ = download.start($0) }
        }
    }

    @Test func aFullDiskIsSaidSo() {
        #expect(AutomixModels.surfaced(CocoaError(.fileWriteOutOfSpace)) as? YTMError == AutomixModels.noRoom)
        #expect(AutomixModels.surfaced(POSIXError(.ENOSPC)) as? YTMError == AutomixModels.noRoom)
        #expect(AutomixModels.surfaced(URLError(.cannotCreateFile)) as? YTMError == AutomixModels.noRoom)
        #expect(AutomixModels.surfaced(URLError(.cannotWriteToFile)) as? YTMError == AutomixModels.noRoom)
        #expect(AutomixModels.surfaced(URLError(.cancelled)) is CancellationError)
    }

    @Test func aDownloadEndsOnceWithItsFirstResult() async {
        let download = ReleaseDownload(to: URL.temporaryDirectory, size: 5, progress: { _ in })
        download.finish(.failure(CancellationError()))
        download.finish(.success(()))
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                let early = download.start(waiter)
                #expect(early, "already finished before start")
            }
        }
    }

    @Test func installOrderRunsSmallestCompileLast() {
        #expect(AutomixModels.installOrder == [.beats, .vocals, .events])
        let folder = URL.temporaryDirectory.appending(path: "ytm-order-\(UUID().uuidString)", directoryHint: .isDirectory)
        #expect(AutomixModels.installed(in: folder).missing == [.beats, .vocals, .events])
    }

    @Test(.timeLimit(.minutes(1))) func downloadsPartsConcurrentlyPipelinesCompilesAndReportsMonotonicProgress() async throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-pipe-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Pre-install vocals so beats + events exercise the 2-model pipeline
        let preinstalled = folder.appending(path: AutomixModels.Model.vocals.compiledName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: preinstalled, withIntermediateDirectories: true)

        let activeParts = Mutex(0)
        let peakParts = Mutex(0)
        let activeCompiles = Mutex(0)
        let peakCompiles = Mutex(0)
        let overlappedDownloadWithCompile = Mutex(false)
        let compiledOrder = Mutex<[String]>([])
        let percentages = Mutex<[Double]>([])
        let beatsCompileStarted = ModelGate()
        let releaseBeatsCompile = ModelGate()
        let firstModelPartsGate = ModelGate()
        let firstModelArrived = Mutex(0)

        try await AutomixModels.install(
            in: folder,
            progress: PercentReport { value in percentages.withLock { $0.append(value) } },
            fetch: { name, file, size, report in
                activeParts.withLock { count in
                    count += 1
                    peakParts.withLock { $0 = max($0, count) }
                }
                if name.hasPrefix(AutomixModels.Model.beats.rawValue) {
                    let count = firstModelArrived.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if count == 3 { await firstModelPartsGate.open() }
                    await firstModelPartsGate.enter()
                } else {
                    await beatsCompileStarted.waitUntilEntered()
                    if activeCompiles.withLock(\.self) > 0 {
                        overlappedDownloadWithCompile.withLock { $0 = true }
                    }
                    await releaseBeatsCompile.open()
                }
                try Data("ok".utf8).write(to: file)
                report(size / 2)
                report(size)
                activeParts.withLock { $0 -= 1 }
            },
            compile: { package in
                let name = package.deletingPathExtension().lastPathComponent
                activeCompiles.withLock { count in
                    count += 1
                    peakCompiles.withLock { $0 = max($0, count) }
                }
                defer { activeCompiles.withLock { $0 -= 1 } }
                compiledOrder.withLock { $0.append(name) }
                if name == AutomixModels.Model.beats.rawValue {
                    await beatsCompileStarted.open()
                    await beatsCompileStarted.enter()
                    await releaseBeatsCompile.enter()
                }
                let out = package.deletingLastPathComponent().appending(path: name + ".compiled", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                return out
            },
            verifyPart: { _, _, _ in }
        )

        #expect(AutomixModels.installed(in: folder).isComplete)
        let peakPartCount = peakParts.withLock(\.self)
        let peakCompileCount = peakCompiles.withLock(\.self)
        let order = compiledOrder.withLock(\.self)
        #expect(peakPartCount == 3, "all 3 parts of a model download concurrently")
        #expect(peakCompileCount == 1, "at most 1 compile runs at a time")
        let overlapped = overlappedDownloadWithCompile.withLock(\.self)
        #expect(overlapped, "next model downloads while previous model compiles")
        #expect(order == [AutomixModels.Model.beats.rawValue, AutomixModels.Model.events.rawValue])
        let reported = percentages.withLock(\.self)
        #expect(!reported.isEmpty && reported.last == 1.0)
        #expect(zip(reported, reported.dropFirst()).allSatisfy { $0 < $1 }, "progress stays strictly monotonic")
    }

    @Test(.timeLimit(.minutes(1))) func joinedInstallFansOutProgressToAllCallers() async throws {
        let joined = Joined<String, Void>()
        let listeners = ProgressListeners()
        let firstHalf = ModelGate()
        let finishWork = ModelGate()
        let firstSeen = Mutex<[Double]>([])
        let secondSeen = Mutex<[Double]>([])

        let task1 = Task {
            try await AutomixModels.joinInstall(using: joined, listeners: listeners, key: "rel", progress: { value in
                firstSeen.withLock { $0.append(value) }
            }) { report in
                report(25, of: 100)
                await firstHalf.open()
                await firstHalf.enter()
                await finishWork.enter()
                report(100, of: 100)
            }
        }
        await firstHalf.waitUntilEntered()
        let task2 = Task {
            try await AutomixModels.joinInstall(using: joined, listeners: listeners, key: "rel", progress: { value in
                secondSeen.withLock { $0.append(value) }
            }) { _ in
                Issue.record("joined caller should not start a second install")
            }
        }
        while await joined.waiterCount < 2 { await Task.yield() }
        await finishWork.open()
        try await task1.value
        try await task2.value
        let first = firstSeen.withLock(\.self)
        let second = secondSeen.withLock(\.self)
        #expect(first == [0.25, 1.0])
        #expect(second == [0.25, 1.0], "late joiner gets latest progress and subsequent updates")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingLaterModelKeepsEarlierCommittedModel() async throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-cancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vocalsStarted = ModelGate()
        let installTask = Task {
            try await AutomixModels.install(
                in: folder,
                progress: PercentReport { _ in },
                fetch: { name, file, _, _ in
                    if name.hasPrefix(AutomixModels.Model.vocals.rawValue) {
                        await vocalsStarted.open()
                        await vocalsStarted.enter()
                        try await Task.sleep(for: .seconds(10))
                    }
                    try Data("ok".utf8).write(to: file)
                },
                compile: { package in
                    let out = package.deletingLastPathComponent().appending(path: "out.mlmodelc", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                    return out
                },
                verifyPart: { _, _, _ in }
            )
        }
        await vocalsStarted.waitUntilEntered()
        // Give beats' compile task a brief moment to commit before cancelling vocals
        for _ in 0..<200 {
            if AutomixModels.installed(in: folder).beats != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        installTask.cancel()
        await #expect(throws: CancellationError.self) { try await installTask.value }
        let snapshot = AutomixModels.installed(in: folder)
        #expect(snapshot.beats != nil && snapshot.vocals == nil && snapshot.events == nil)
    }

    @Test(.timeLimit(.minutes(1))) func non2xxResponseDoesNotMoveErrorBodyToTargetFile() async throws {
        try await expectNotFoundLeavesNoFile(named: "weight.bin", size: 100)
    }

    /// The 9 byte "not found" body runs past the 4 byte part, the status still wins
    @Test(.timeLimit(.minutes(1))) func non2xxBodyLargerThanSmallPartReportsHTTPStatusInsteadOfDamaged() async throws {
        try await expectNotFoundLeavesNoFile(named: "Manifest.json", size: 4)
    }

    private func expectNotFoundLeavesNoFile(named name: String, size: Int64) async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-err-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appending(path: name)

        let session = ephemeralStubSession(for: AutomixNotFoundProtocol.self)
        defer { session.invalidateAndCancel() }
        let download = ReleaseDownload(to: target, size: size, progress: { _ in })
        let task = session.downloadTask(with: try #require(Self.release))
        task.delegate = download
        await #expect(throws: YTMError(status: 404)) {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                if download.start(waiter) {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)), "404 body is never moved to target")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingDuringFinalCompileCancelsCompileAndDoesNotCommit() async throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-cancel-compile-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Pre-install beats and vocals so only events compiles as the final pendingCompile
        for model in [AutomixModels.Model.beats, .vocals] {
            let url = folder.appending(path: model.compiledName, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let (compileStarted, didStartCompile) = AsyncStream.makeStream(of: Void.self)
        let compileCancelled = Mutex(false)
        let installTask = Task {
            try await AutomixModels.install(
                in: folder,
                progress: PercentReport { _ in },
                fetch: { _, file, _, _ in
                    try Data("ok".utf8).write(to: file)
                },
                compile: { package in
                    didStartCompile.yield()
                    do {
                        try await Task.sleep(for: .seconds(10))
                    } catch {
                        compileCancelled.withLock { $0 = true }
                        throw error
                    }
                    let out = package.deletingLastPathComponent().appending(path: "out.mlmodelc", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                    return out
                },
                verifyPart: { _, _, _ in }
            )
        }
        for await _ in compileStarted { break }
        installTask.cancel()
        await #expect(throws: CancellationError.self) { try await installTask.value }
        let wasCancelled = compileCancelled.withLock(\.self)
        #expect(wasCancelled, "pending compile task receives cancellation")
        #expect(AutomixModels.installed(in: folder).events == nil, "cancelled compile never commits")
    }

    @Test(.timeLimit(.minutes(1))) func compileOutOfSpaceSurfacesAsNoRoom() async throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-enospc-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        for model in [AutomixModels.Model.beats, .vocals] {
            let url = folder.appending(path: model.compiledName, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let wrapped = NSError(domain: "MLModelErrorDomain", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
        await #expect(throws: AutomixModels.noRoom) {
            try await AutomixModels.install(
                in: folder,
                progress: PercentReport { _ in },
                fetch: { _, file, _, _ in try Data("ok".utf8).write(to: file) },
                compile: { _ in throw wrapped },
                verifyPart: { _, _, _ in }
            )
        }
    }

    @Test(.timeLimit(.minutes(1))) func progressListenersStayMonotonicAndNeverReplayStaleCompletion() async throws {
        let listeners = ProgressListeners()
        let seen = Mutex<[Double]>([])
        let id = listeners.add { value in seen.withLock { $0.append(value) } }
        listeners.send(0.5)
        listeners.send(0.2)
        listeners.send(0.5)
        listeners.send(0.75)
        listeners.remove(id)
        let delivered = seen.withLock(\.self)
        #expect(delivered == [0.5, 0.75])

        let joined = Joined<String, Void>()
        try await AutomixModels.joinInstall(using: joined, listeners: listeners, key: "rel", progress: { _ in }) { report in
            report(100, of: 100)
        }
        let nextSeen = Mutex<[Double]>([])
        try await AutomixModels.joinInstall(using: joined, listeners: listeners, key: "rel", progress: { value in
            nextSeen.withLock { $0.append(value) }
        }) { report in
            report(10, of: 100)
        }
        let replayed = nextSeen.withLock(\.self)
        #expect(replayed == [0.1], "new install never gets a stale 1.0 replay")
    }
}

private final class AutomixNotFoundProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("not found".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor ModelGate {
    private var runs = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var entered: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        runs += 1
        for waiter in entered { waiter.resume() }
        entered = []
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitUntilEntered() async {
        guard runs == 0 else { return }
        await withCheckedContinuation { entered.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiting { waiter.resume() }
        waiting = []
    }
}
