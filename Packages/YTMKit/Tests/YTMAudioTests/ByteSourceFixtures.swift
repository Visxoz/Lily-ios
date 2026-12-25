import Foundation
import Synchronization
@testable import YTMAudio

private extension AsyncThrowingStream.Continuation where Element == Data, Failure == any Error {
    /// Yields `range` of `file` in pieces, then finishes
    func serve(_ file: Data, _ range: Range<Int64>, piece: Int = 4_096) {
        var offset = Int(range.lowerBound)
        let end = Int(min(range.upperBound, Int64(file.count)))
        while offset < end {
            let next = min(offset + piece, end)
            yield(file.subdata(in: offset..<next))
            offset = next
        }
        finish()
    }
}

/// A source that takes no notice of what else a request asks
protocol PlainByteSource: ByteSource {
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error>
}

extension PlainByteSource {
    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range)
    }
}

extension ByteSource {
    /// A plain request
    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        bytes(of: url, headers: headers, range: range, cheapOnly: false, pinned: nil, onRedirect: nil)
    }
}

/// Fails every request with `error`
struct Failing: ByteSource {
    let error: any Error & Sendable

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }
}

/// Serves a file held in memory, in pieces, as the network would; refuses
/// ranges from `refuseFrom` on at any URL not marked fresh.
struct MemoryByteSource: PlainByteSource {
    let files: [String: Data]
    var piece = 4_096
    var refuseFrom: Int64?

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let file = files.first { url.absoluteString.contains($0.key) }?.value ?? Data()
        let refused = refuseFrom.map { range.lowerBound >= $0 && !url.absoluteString.contains("fresh") } ?? false
        return AsyncThrowingStream { continuation in
            guard !refused else {
                continuation.finish(throwing: ByteSourceError.refused)
                return
            }
            continuation.serve(file, range, piece: piece)
        }
    }
}

/// Serves as the source it wraps, noting something of each request
final class RecordingByteSource<Note: Sendable>: ByteSource {
    private let served: any ByteSource
    private let noting: @Sendable (URL, [String: String], Range<Int64>) -> Note
    private let asked = Mutex<[Note]>([])

    init(_ served: any ByteSource, noting: @escaping @Sendable (URL, [String: String], Range<Int64>) -> Note) {
        self.served = served
        self.noting = noting
    }

    var noted: [Note] { asked.withLock { $0 } }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        asked.withLock { $0.append(noting(url, headers, range)) }
        return served.bytes(of: url, headers: headers, range: range, cheapOnly: cheapOnly, pinned: pinned, onRedirect: onRedirect)
    }
}

/// Stalls the first request for `stalling` after `after` bytes
final class StallingByteSource: PlainByteSource {
    private let served: MemoryByteSource
    private let stalling: String
    private let after: Int
    /// Keeps the held request open
    private let state = Mutex<(ranges: [Range<Int64>], held: AsyncThrowingStream<Data, any Error>.Continuation?)>(([], nil))

    init(files: [String: Data], stalling: String, after: Int) {
        served = MemoryByteSource(files: files)
        self.stalling = stalling
        self.after = after
    }

    var ranges: [Range<Int64>] { state.withLock { $0.ranges } }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        guard url.absoluteString.contains(stalling) else { return served.bytes(of: url, headers: headers, range: range) }
        let first = state.withLock { state -> Bool in
            state.ranges.append(range)
            return state.ranges.count == 1
        }
        guard first, let file = served.files[stalling] else { return served.bytes(of: url, headers: headers, range: range) }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        continuation.yield(file.subdata(in: Int(range.lowerBound)..<after))
        state.withLock { $0.held = continuation }
        return stream
    }
}

/// Holds requests starting at `gated` until `open`
final class GatedByteSource: PlainByteSource {
    private let file: Data
    private let gated: Int64
    private let state = Mutex<(ranges: [Range<Int64>], held: [(Range<Int64>, AsyncThrowingStream<Data, any Error>.Continuation)], isOpen: Bool)>(
        ([], [], false)
    )

    init(file: Data, gated: Int64) {
        self.file = file
        self.gated = gated
    }

    var ranges: [Range<Int64>] { state.withLock { $0.ranges } }

    func bytes(of url: URL, headers: [String: String], range: Range<Int64>) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let held = state.withLock { state in
            state.ranges.append(range)
            let held = range.lowerBound == gated && !state.isOpen
            if held {
                state.held.append((range, continuation))
            }
            return held
        }
        if !held {
            continuation.serve(file, range)
        }
        return stream
    }

    func open() {
        for (range, continuation) in state.withLock({ state in
            state.isOpen = true
            defer { state.held = [] }
            return state.held
        }) {
            continuation.serve(file, range)
        }
    }
}
