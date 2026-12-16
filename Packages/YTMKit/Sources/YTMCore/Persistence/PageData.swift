import Compression
import Foundation

/// Only whole catalogue pages use this format, older files and small pages stay plain JSON
enum PageData {
    private static let marker = Data("LZ4:".utf8)
    private static let header = marker.count + MemoryLayout<UInt32>.size
    private static let sizes = (8 * 1024)...(16 * 1024 * 1024)

    static func pack(_ json: Data) -> Data {
        guard sizes.contains(json.count) else { return json }
        // Only keep a compressed copy if it saves at least one file system block
        var packed = Data(count: json.count - 4096)
        let written = packed.withUnsafeMutableBytes { output in
            json.withUnsafeBytes { input -> Int in
                guard let src = input.bindMemory(to: UInt8.self).baseAddress,
                      let dst = output.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dst + header, output.count - header, src, input.count, nil, COMPRESSION_LZ4)
            }
        }
        guard written > 0 else { return json }
        packed.count = header + written
        packed.replaceSubrange(0..<marker.count, with: marker)
        packed.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(json.count).littleEndian, toByteOffset: marker.count, as: UInt32.self) }
        return packed
    }

    static func unpack(_ data: Data) -> Data? {
        guard data.starts(with: marker) else { return data }
        guard data.count > header else { return nil }
        return data.withUnsafeBytes { input in
            let count = Int(UInt32(littleEndian: input.loadUnaligned(fromByteOffset: marker.count, as: UInt32.self)))
            guard sizes.contains(count), data.count < count,
                  let src = input.bindMemory(to: UInt8.self).baseAddress else { return nil }
            // One spare byte distinguishes an exact decode from a truncated buffer
            var json = Data(count: count + 1)
            let decoded = json.withUnsafeMutableBytes { output -> Int in
                guard let dst = output.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, output.count, src + header, input.count - header, nil, COMPRESSION_LZ4)
            }
            guard decoded == count else { return nil }
            json.count = count
            return json
        }
    }
}
