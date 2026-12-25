import Foundation
@testable import YTMAudio

/// Runs a non-Sendable StreamLoader on one actor, matching how PlaybackEngine drives it
actor LoaderDriver {
    private let directory: URL
    private let cache: AudioCache
    private let loader: StreamLoader
    private var task: Task<AudioFailure?, Never>?

    init(
        item: AudioItem, directory: URL, limit: Int64 = 1 << 20, paced: Bool = true,
        baseRetryDelay: Duration = StreamLoader.retryDelay
    ) throws {
        self.directory = directory
        cache = AudioCache(.init(directory: directory, limit: limit))
        loader = try StreamLoader(item: item, cache: cache, baseRetryDelay: baseRetryDelay)
        loader.pace.setPaced(paced)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func start(
        source: any ByteSource,
        saving: Bool = false,
        onBytes: @escaping @Sendable (Data) -> Void = { _ in }
    ) {
        task = Task {
            await loader.run(source: source, saving: saving, onBytes: onBytes)
        }
    }

    func setPaused(_ paused: Bool) { loader.pace.setPaused(paused) }
    func setPlaybackByte(_ byte: Int64) { loader.pace.setPlaybackByte(byte) }
    func setUpcomingCap(_ cap: Int64?) { loader.pace.setUpcomingCap(cap) }
    func setReadPosition(_ position: Int64) { loader.readPosition = position }
    func demand(upTo byte: Int64) { loader.pace.demand(upTo: byte) }
    func available() -> Int64 { loader.available }
    func isComplete() -> Bool { loader.isComplete }
    func runEnd(from offset: Int64) -> Int64 { loader.runEnd(from: offset) }
    func completeFile(for key: String, length: Int64) -> URL? { cache.completeFile(for: key, length: length) }
    func cancel() { task?.cancel() }
    func finish() async -> AudioFailure? { await task?.value }
}
