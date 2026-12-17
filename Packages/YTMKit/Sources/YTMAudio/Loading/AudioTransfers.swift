import Foundation
import Synchronization

/// Only the current player's active loads, a new account gets a fresh set
package final class AudioTransfers: Sendable {
    private struct Entry {
        let file: File
        var readers = 1
    }

    private let active = Mutex([String: Entry]())

    package init() {}

    /// A speculative warm-up can use what's here without keeping a download alive
    func activeFile(for item: AudioItem) -> File? {
        guard let file = active.withLock({ $0[item.cacheKey]?.file }), file.matches(item) else { return nil }
        return file
    }

    func join(_ item: AudioItem) -> File? {
        guard item.contentLength > 0, item.fetch == nil, !item.url.isFileURL else { return nil }
        return active.withLock { active in
            if let entry = active[item.cacheKey] {
                guard entry.file.matches(item) else { return nil }
                active[item.cacheKey]?.readers += 1
                return entry.file
            }
            let file = File(item)
            active[item.cacheKey] = Entry(file: file)
            return file
        }
    }

    func leave(_ key: String) {
        active.withLock { active in
            active[key]?.readers -= 1
            if active[key]?.readers == 0 { active[key] = nil }
        }
    }

    /// Each reader owns its own part, only bytes already written from the start can be borrowed
    final class File: Sendable {
        private let url: URL
        private let headers: [String: String]
        private let length: Int64
        private typealias Waiters = [ObjectIdentifier: AsyncStream<Void>.Continuation]

        private struct Prefix {
            var reader: FileHandle?
            var end: Int64 = 0
            var opening: (owner: FileHandle, end: Int64)?
            var waiting: Waiters = [:]
        }
        private let prefix = Mutex(Prefix())
        private let saved = Mutex(false)

        init(_ item: AudioItem) {
            url = item.url
            headers = item.headers
            length = item.contentLength
        }

        func matches(_ item: AudioItem) -> Bool {
            headers == item.headers && item.matchesFile(at: url, length: length)
        }

        /// Simultaneous starts follow whichever request went out first, only while it's in flight
        func waitForStart(
            _ reader: FileHandle, planned: Range<Int64>, until deadline: ContinuousClock.Instant?
        ) -> (event: AsyncStream<Void>, end: Int64)? {
            prefix.withLock { part in
                guard planned.lowerBound == part.end else { return nil }
                guard let opening = part.opening else {
                    part.opening = (reader, planned.upperBound)
                    return nil
                }
                if let deadline, .now >= deadline { return nil }
                let id = ObjectIdentifier(reader)
                let event = AsyncStream.makeStream(of: Void.self)
                event.continuation.onTermination = { [weak self] reason in
                    guard case .cancelled = reason else { return }
                    self?.prefix.withLock { $0.waiting[id] = nil }
                }
                part.waiting[id] = event.continuation
                return (event.stream, opening.end)
            }
        }

        /// A seek or a stalled start lets this reader carry on by itself
        func wake(_ reader: FileHandle) {
            let waiter = prefix.withLock { $0.waiting.removeValue(forKey: ObjectIdentifier(reader)) }
            waiter?.finish()
        }

        /// Release the others before any retries, a failed or cancelled start shouldn't hold them up
        func endOpening(_ reader: FileHandle) {
            update { part in
                guard part.opening?.owner === reader else { return false }
                part.opening = nil
                return true
            }
        }

        func publish(_ reader: FileHandle, through end: Int64, saved: Bool = false) {
            if saved { self.saved.withLock { $0 = true } }
            update { part in
                guard end > part.end || saved else { return false }
                part.reader = reader
                part.end = end
                return true
            }
        }

        private func update(_ change: (inout Prefix) -> Bool) {
            let waiting = prefix.withLock { part -> Waiters in
                guard change(&part), !part.waiting.isEmpty else { return [:] }
                defer { part.waiting = [:] }
                return part.waiting
            }
            for waiter in waiting.values { waiter.finish() }
        }

        /// Once a download finishes, its tidy-up must see every copy the player kept
        func finishPlayback(_ finish: (Bool) -> Void) {
            saved.withLock { finish($0) }
        }

        func read(from start: Int64, upTo end: Int64) -> Data? {
            let (reader, available) = prefix.withLock { ($0.reader, $0.end) }
            guard let reader, start < available, start < end else { return nil }
            // The descriptor follows a rename and survives a cancelled download losing its part
            let count = min(min(available, end) - start, StreamLoader.warmLength)
            return StreamLoader.bytes(in: reader, at: start, count: Int(count))
        }
    }
}
