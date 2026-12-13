import Foundation
import os

/// Persists an HTTP ETag as an extended attribute on a cached file so removal clears both
enum ETagStore {
    private static let name = "local.lily.etag"
    static let maxLength = 4096

    static func load(for file: URL) -> String? {
        let path = file.path(percentEncoded: false)
        // One syscall on the stack handles typical ETags, falling back to two calls only past 256 bytes
        let fast = withUnsafeTemporaryAllocation(byteCount: 256, alignment: 1) { buffer -> String?? in
            let read = getxattr(path, name, buffer.baseAddress, buffer.count, 0, 0)
            if read > 0 {
                let value = String(decoding: buffer.prefix(read), as: UTF8.self)
                return .some(isValid(value) ? value : nil)
            }
            return read < 0 && errno == ERANGE ? nil : .some(nil)
        }
        if let fast { return fast }
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0, size <= maxLength else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, 0) }
        guard read == size else { return nil }
        let value = String(decoding: data, as: UTF8.self)
        return isValid(value) ? value : nil
    }

    static func save(_ etag: String?, for file: URL) {
        let path = file.path(percentEncoded: false)
        guard let etag, isValid(etag) else {
            _ = removexattr(path, name, 0)
            return
        }
        let bytes = Data(etag.utf8)
        _ = bytes.withUnsafeBytes { setxattr(path, name, $0.baseAddress, $0.count, 0, 0) }
    }

    static func isValid(_ value: String) -> Bool {
        // Check UTF-8 bytes so a "\r\n" grapheme cluster or control byte cannot reach a header
        !value.isEmpty && value.utf8.count <= maxLength && !value.utf8.contains { ($0 < 0x20 && $0 != 0x09) || $0 == 0x7F }
    }

    /// The response's ETag, nil unless fit to send back
    static func etag(of response: HTTPURLResponse) -> String? {
        response.value(forHTTPHeaderField: "ETag").flatMap { isValid($0) ? $0 : nil }
    }
}

extension HTTP {
    /// Revalidates `file` from `url` with its stored ETag, touching on 304 and saving atomically on 200
    package static func conditionalFile<Value>(
        at file: URL, from url: URL, existing: Value?, session: URLSession = api,
        allowing extra: String? = nil, limit: Int, log: Logger, unread: YTMError,
        parse: (Data) -> Value?
    ) async throws -> Value {
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = true
        if existing != nil {
            // Refreshes of a cached file stay off constrained links
            request.allowsConstrainedNetworkAccess = false
        }
        let etag = existing == nil ? nil : ETagStore.load(for: file)
        let answer: ConditionalData
        do {
            answer = try await conditionalData(for: request, etag: etag, session: session, allowing: extra, limit: limit)
        } catch let error as YTMError where error.status == 413 {
            throw unread
        }
        switch answer {
        case .notModified(let http):
            guard let existing else { throw unread }
            file.touch()
            if let updated = ETagStore.etag(of: http), updated != etag {
                ETagStore.save(updated, for: file)
            }
            return existing
        case .modified(let data, let http):
            guard let parsed = parse(data) else { throw unread }
            if file.save(data, log: log) {
                ETagStore.save(ETagStore.etag(of: http), for: file)
            }
            return parsed
        }
    }
}
