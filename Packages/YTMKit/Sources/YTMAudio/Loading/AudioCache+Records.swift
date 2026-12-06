import Foundation

/// A record replays a whole file offline, kept as its extended attribute so removal takes both
extension AudioCache {
    private static let recordName = "local.lily.record"

    /// Set on the part, as the rename keeps it
    static func keep(_ record: Data, on part: URL) {
        let path = part.path(percentEncoded: false)
        _ = record.withUnsafeBytes { setxattr(path, Self.recordName, $0.baseAddress, $0.count, 0, 0) }
    }

    /// A whole file opened again takes the record of the stream that opened it, written only should it differ
    static func restamp(_ record: Data, on file: URL) {
        if Self.record(of: file) != record { keep(record, on: file) }
    }

    func records(prefix: String) -> [Data] {
        Self.cachedFiles(in: directory, prefix: prefix).compactMap(Self.record(of:))
    }

    /// Names of the whole files with a record, the ones that replay offline
    static func recordedKeys(in directory: URL) -> [String] {
        cachedFiles(in: directory, prefix: "").filter { recordSize($0.path(percentEncoded: false)) > 0 }.map(\.lastPathComponent)
    }

    /// Asks the size alone, without reading the record
    private static func recordSize(_ path: String) -> Int {
        getxattr(path, recordName, nil, 0, 0, 0)
    }

    private static func record(of url: URL) -> Data? {
        let path = url.path(percentEncoded: false)
        let size = recordSize(path)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, Self.recordName, $0.baseAddress, size, 0, 0) }
        return read == size ? data : nil
    }
}
