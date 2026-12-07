import CryptoKit
import Foundation
import Testing
@testable import YTMCore

@Suite struct BeatModelTests {
    private static let release = URL(string: "https://github.com/Visxoz/Lily-ios/releases/download/models-v1/BeatThis-final0-int8.weight.bin")
    private static let assets = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x")

    @Test func onlyThePinnedReleaseIsFetched() {
        #expect(BeatModel.isRelease(Self.release))
        for refused in [
            "http://github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://github.com.example.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://www.github.com/Visxoz/Lily-ios/releases/download/models-v1/x",
            "https://github.com/Visxoz/Other/releases/download/models-v1/x",
            "https://github.com/Visxoz/Lily-ios/releases/latest/download/Lily.ipa",
            "https://github.com/Visxoz/Lily-ios/releases/download/models-v1/../v9/x",
        ] {
            #expect(!BeatModel.isRelease(URL(string: refused)), "\(refused)")
        }
    }

    @Test func itsRedirectGoesOneHopToGitHubsAssetHostOnly() {
        #expect(BeatModel.mayRedirect(from: Self.release, to: Self.assets))
        for refused in [
            "https://objects.githubusercontent.com/x",
            "https://raw.githubusercontent.com/x",
            "https://a.release-assets.githubusercontent.com/x",
            "https://release-assets.githubusercontent.com.example.com/x",
            "http://release-assets.githubusercontent.com/x",
        ] {
            #expect(!BeatModel.mayRedirect(from: Self.release, to: URL(string: refused)), "\(refused)")
        }
        #expect(!BeatModel.mayRedirect(from: Self.assets, to: Self.assets), "no onward hop")
        #expect(!BeatModel.mayRedirect(from: URL(string: "https://github.com/Visxoz/Lily-ios/releases/latest/download/x"), to: Self.assets))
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
        try BeatModel.verify(file, size: 5, sha256: hash)
        #expect(kept())
        #expect(throws: BeatModel.damaged) { try BeatModel.verify(file, size: 6, sha256: hash) }
        #expect(!kept(), "a damaged file is deleted")
        try body.write(to: file)
        #expect(throws: BeatModel.damaged) { try BeatModel.verify(file, size: 5, sha256: SHA256.hash(data: Data("other".utf8)).hex) }
        #expect(!kept())
        #expect(throws: BeatModel.damaged, "missing") { try BeatModel.verify(file, size: 5, sha256: hash) }
    }

    @Test func theModelIsFoundVersionedInLilysModelsFolder() throws {
        #expect(BeatModel.folder.lastPathComponent == "Models")
        #expect(BeatModel.folder.deletingLastPathComponent() == URL.applicationSupportDirectory.appending(path: "Lily", directoryHint: .isDirectory))
        let folder = URL.temporaryDirectory.appending(path: "ytm-models-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(BeatModel.installed(in: folder) == nil)
        let compiled = folder.appending(path: "BeatThis-final0-int8-v1.mlmodelc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        #expect(BeatModel.installed(in: folder) == compiled)
    }

    @Test func removingTakesTheWholeFolder() throws {
        let folder = URL.temporaryDirectory.appending(path: "ytm-models-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try BeatModel.remove(in: folder)
        let compiled = folder.appending(path: BeatModel.compiledName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        try BeatModel.remove(in: folder)
        #expect(BeatModel.installed(in: folder) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    @Test func aFullDiskIsSaidSo() {
        #expect(BeatModel.surfaced(URLError(.cannotCreateFile)) as? YTMError == BeatModel.noRoom)
        #expect(BeatModel.surfaced(URLError(.cannotWriteToFile)) as? YTMError == BeatModel.noRoom)
        #expect(BeatModel.surfaced(URLError(.cancelled)) is CancellationError)
    }

    @Test func aDownloadEndsOnceWithItsFirstResult() async {
        let download = ReleaseDownload(to: URL.temporaryDirectory, progress: { _ in })
        download.finish(.failure(CancellationError()))
        download.finish(.success(()))
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { download.wait($0) }
        }
    }
}
