import Foundation

/// A whole file's record, which replays it offline, is an extended attribute of the file, so the two go together
/// however the cache removes it and never disagree
extension AudioCache {
    private static let recordName = "local.lily.record"

    /// Set on the part before it becomes the cached file, as the rename keeps it
    static func keep(_ record: Data, on part: URL) {
        let path = part.path(percentEncoded: false)
        _ = record.withUnsafeBytes { setxattr(path, Self.recordName, $0.baseAddress, $0.count, 0, 0) }
    }

    func records(prefix: String) -> [Data] {
        let prefix = Self.safeName(prefix)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.compactMap { name in
            guard name.hasPrefix(prefix), !name.hasSuffix("." + Self.partExtension) else { return nil }
            return Self.record(of: directory.appending(path: name))
        }
    }

    private static func record(of url: URL) -> Data? {
        let path = url.path(percentEncoded: false)
        let size = getxattr(path, recordName, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, Self.recordName, $0.baseAddress, size, 0, 0) }
        return read == size ? data : nil
    }
}
