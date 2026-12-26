import Foundation
import os

extension Duration {
    /// Zero without `start`, or for one ahead of `now` from a clock since put right
    static func left(of interval: Duration, since start: Date?, now: Date) -> Duration {
        guard let start, start <= now else { return .zero }
        return max(interval - .seconds(now.timeIntervalSince(start)), .zero)
    }
}

/// Files written whole
extension URL {
    /// Zero without a file
    func timeLeft(under age: Duration) -> Duration {
        let modified = try? resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return .left(of: age, since: modified, now: .now)
    }

    package func excludeFromBackups() {
        var url = self
        url.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Bytes on disk of the folder's own files `counts` takes, zero without the folder
    package func folderBytes(counting counts: (URL) -> Bool = { _ in true }) -> Int64 {
        let key = URLResourceKey.totalFileAllocatedSizeKey
        let files = (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [key])) ?? []
        return files.reduce(0) { total, file in
            guard counts(file) else { return total }
            return total + Int64((try? file.resourceValues(forKeys: [key]))?.totalFileAllocatedSize ?? 0)
        }
    }

    /// Deletes the folder's own files `matches` takes, leaving any that won't go
    package func removeFiles(where matches: (URL) -> Bool = { _ in true }) {
        let files = (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)) ?? []
        for file in files where matches(file) { try? FileManager.default.removeItem(at: file) }
    }

    /// Marks the file as just used, for a trim's order, false when there is none
    @discardableResult
    package func touch(at date: Date = .now) -> Bool {
        (try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path(percentEncoded: false))) != nil
    }

    /// Failures only logged, as a copy is fetched or saved again
    @discardableResult
    package func save(_ data: Data, log: Logger) -> Bool {
        do {
            try data.write(to: self, options: .atomic)
            return true
        } catch {
            do {
                try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: self, options: .atomic)
                return true
            } catch {
                log.error("\(self.lastPathComponent, privacy: .public) could not be saved: \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
    }
}
