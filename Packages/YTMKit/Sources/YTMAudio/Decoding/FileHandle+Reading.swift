import Foundation

extension FileHandle {
    /// Read without moving the shared file position. Short reads and interruptions can occur mid-packet.
    func readBytes(at offset: Int64, count: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        guard offset >= 0, count >= 0, count <= buffer.count, offset <= Int64.max - Int64(count) else { return false }
        if count == 0 { return true }
        guard let base = buffer.baseAddress else { return false }
        let fd = fileDescriptor
        var done = 0
        while done < count {
            let n = pread(fd, base + done, count - done, off_t(offset + Int64(done)))
            if n > 0 {
                done += n
            } else if n == 0 || errno != EINTR {
                return false
            }
        }
        return true
    }

    func readBytes(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count >= 0, offset <= Int64.max - Int64(count) else { return nil }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { readBytes(at: offset, count: count, into: $0) }
        return ok ? data : nil
    }
}
