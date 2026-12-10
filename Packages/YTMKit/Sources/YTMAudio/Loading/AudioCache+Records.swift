import Foundation

/// A record replays a whole file offline, kept as its extended attribute so removal takes both
extension AudioCache {
    private static let recordName = "local.lily.record"

    enum RecordLookup: Equatable {
        case found(Data)
        case noRecord
        case missingFile
    }

    /// Set on the part, as the rename keeps it
    static func keep(_ record: Data, on part: URL) {
        let path = part.path(percentEncoded: false)
        _ = record.withUnsafeBytes { setxattr(path, Self.recordName, $0.baseAddress, $0.count, 0, 0) }
    }

    /// A whole file opened again takes the record of the stream that opened it, written only should it differ
    static func restamp(_ record: Data, on file: URL) {
        if Self.record(of: file) != .found(record) { keep(record, on: file) }
    }

    /// Reads from the in-memory index, touching disk only for files matching `prefix`
    func records(prefix: String) -> [Data] {
        index.records(prefix: prefix) ?? []
    }

    /// Names of the whole files with a record, the ones that replay offline
    static func recordedKeys(in directory: URL) -> [String] {
        cachedFiles(in: directory, prefix: "").filter { recordSize($0.path(percentEncoded: false)) > 0 }.map(\.lastPathComponent)
    }

    /// Asks the size alone, without reading the record
    private static func recordSize(_ path: String) -> Int {
        getxattr(path, recordName, nil, 0, 0, 0)
    }

    /// Tells a missing file apart from a missing xattr so callers only prune gone files
    static func record(of url: URL) -> RecordLookup {
        url.path(percentEncoded: false).withCString { path -> RecordLookup in
            let size = getxattr(path, Self.recordName, nil, 0, 0, 0)
            if size < 0 {
                return errno == ENOENT ? .missingFile : .noRecord
            }
            guard size > 0 else { return .noRecord }
            var data = Data(count: size)
            let (read, error) = data.withUnsafeMutableBytes { buffer -> (Int, Int32) in
                let read = getxattr(path, Self.recordName, buffer.baseAddress, size, 0, 0)
                return (read, read < 0 ? errno : 0)
            }
            if read < 0 {
                return error == ENOENT ? .missingFile : .noRecord
            }
            return read == size ? .found(data) : .noRecord
        }
    }
}
