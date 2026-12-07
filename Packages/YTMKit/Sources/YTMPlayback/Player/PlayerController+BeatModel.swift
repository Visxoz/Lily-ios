import Foundation
import YTMCore

public enum BeatModelState: Equatable, Sendable {
    case absent
    /// From 0 to 1
    case downloading(Double)
    case installed(URL)

    var url: URL? {
        if case .installed(let url) = self { url } else { nil }
    }
}

/// Downloaded only when asked, it only seeds Automix's beat grid
extension PlayerController {
    public func installBeatModel() {
        guard beatModelWork == nil, beatModel == .absent else { return }
        beatModel = .downloading(0)
        beatModelWork = Task { [weak self] in
            let (progress, sink) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            async let installing = Self.downloadBeatModel(reporting: sink)
            for await fraction in progress { self?.beatModel = .downloading(fraction) }
            var url: URL?
            do {
                url = try await installing
            } catch where !Task.isCancelled {
                self?.say(sentence(for: error))
            } catch {
                // A cancel can come once the model is in, so the disk decides
                url = await Self.installedBeatModel()
            }
            self?.settleBeatModel(url)
        }
    }

    public func cancelBeatModelInstall() {
        if case .downloading = beatModel { beatModelWork?.cancel() }
    }

    public func removeBeatModel() {
        guard beatModelWork == nil, beatModel.url != nil else { return }
        // The engine lets go async, a load the delete overtakes fails back to onsets
        beatModel = .absent
        followBeatModel()
        beatModelWork = Task { [weak self] in
            do {
                try await Self.deleteBeatModel()
            } catch {
                self?.say(sentence(for: error))
            }
            // A failed removal may leave it whole
            let url = await Self.installedBeatModel()
            self?.settleBeatModel(url)
        }
    }

    /// Once at launch
    func loadBeatModel() {
        beatModelWork = Task { [weak self] in
            let url = await Self.installedBeatModel()
            self?.settleBeatModel(url)
        }
    }

    /// The tracker is freed while Automix is off
    func followBeatModel() {
        let model = applied?.automix == true ? beatModel.url : nil
        if audio.beatModel != model { audio.beatModel = model }
    }

    private func settleBeatModel(_ url: URL?) {
        beatModelWork = nil
        beatModel = url.map(BeatModelState.installed) ?? .absent
        followBeatModel()
    }

    @concurrent
    private static func downloadBeatModel(reporting progress: AsyncStream<Double>.Continuation) async throws -> URL {
        defer { progress.finish() }
        return try await BeatModel.install { progress.yield($0) }
    }

    @concurrent
    private static func installedBeatModel() async -> URL? {
        BeatModel.installed
    }

    @concurrent
    private static func deleteBeatModel() async throws {
        try BeatModel.remove()
    }
}
