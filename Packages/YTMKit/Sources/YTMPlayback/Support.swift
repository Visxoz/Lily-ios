import Foundation
import os
import YTMCore

extension Logger {
    /// Never cookies or stream URLs.
    static let playback = Logger(subsystem: "Lily", category: "Playback")
}

/// Folders of songs held on the phone
extension URL {
    /// Made, and left out of backups as the songs can be had again
    func keepOutOfBackups() {
        try? FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        excludeFromBackups()
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: path(percentEncoded: false))
    }
}

/// One JSON file kept apart from FileStore, saved in order off the caller's thread and read after the saves queued
struct JSONFileQueue: Sendable {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    /// Encoded and written atomically on the queue, nil removing the file
    func save<Value: Encodable & Sendable>(_ value: Value?, to file: URL) {
        queue.async {
            guard let value else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            guard let data = try? JSONEncoder().encode(value) else { return }
            file.save(data, log: .playback)
        }
    }

    /// Decoded and read into `Value` on the queue, nil when absent or unreadable
    @concurrent
    func load<Stored: Decodable, Value: Sendable>(_ file: URL, as stored: Stored.Type, _ read: @Sendable (Stored) -> Value) async -> Value? {
        queue.sync {
            guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(stored, from: data) else { return nil }
            return read(decoded)
        }
    }
}

extension Result where Failure == any Error {
    /// `init(catching:)` for async work.
    init(_ body: @Sendable () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
