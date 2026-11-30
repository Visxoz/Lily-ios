import Foundation

/// A file from the system importer
nonisolated enum PickedFile {
    /// Nil past `limit` bytes, never read whole
    static func data(at url: URL, limit: Int) throws -> Data? {
        // Files outside the container need their security scope held
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        return data.count > limit ? nil : data
    }
}
