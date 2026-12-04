/// UMP framing as googlevideo writes it, for the tests' own answers
enum UMPWriter {
    /// Its varint in the shortest form
    static func varint(_ value: Int) -> [UInt8] {
        switch value {
        case ..<0x80: [UInt8(value)]
        case ..<(1 << 14): [0x80 | UInt8(value & 0x3F), UInt8(value >> 6)]
        case ..<(1 << 21): [0xC0 | UInt8(value & 0x1F), UInt8(value >> 5 & 0xFF), UInt8(value >> 13)]
        case ..<(1 << 28): [0xE0 | UInt8(value & 0x0F), UInt8(value >> 4 & 0xFF), UInt8(value >> 12 & 0xFF), UInt8(value >> 20)]
        default: [0xF0] + (0..<4).map { UInt8(value >> ($0 * 8) & 0xFF) }
        }
    }

    static func part(_ type: Int, _ payload: some Collection<UInt8>) -> [UInt8] {
        varint(type) + varint(payload.count) + payload
    }
}
