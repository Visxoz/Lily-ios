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
        var folder = self
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: path(percentEncoded: false))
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
