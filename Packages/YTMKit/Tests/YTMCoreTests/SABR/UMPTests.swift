import Foundation
import Testing
@testable import YTMCore

@Suite struct UMPTests {
    private typealias W = UMPWriter

    private func read(_ bytes: [UInt8]) -> Int? {
        var index = bytes.startIndex
        return UMPReader.varint(bytes, &index)
    }

    @Test func readsEachVarintLengthLittleEndian() {
        #expect(read([0x05]) == 5)
        #expect(read([0x81, 0x02]) == 1 | 2 << 6)
        #expect(read([0xC1, 0x02, 0x03]) == 1 | 2 << 5 | 3 << 13)
        #expect(read([0xE1, 0x02, 0x03, 0x04]) == 1 | 2 << 4 | 3 << 12 | 4 << 20)
        #expect(read([0xF0, 0x01, 0x02, 0x03, 0x04]) == 0x0403_0201)
        #expect(read([0xFF, 0x01, 0x02, 0x03, 0x04]) == 0x0403_0201, "the five-byte form's first byte carries no value")
    }

    @Test func readsOnlyItsOwnBytesAndWaitsForTheRest() {
        let bytes: [UInt8] = [0x99, 0xC1, 0x02, 0x03, 0x77]
        var index = 1
        #expect(UMPReader.varint(bytes, &index) == 1 | 2 << 5 | 3 << 13)
        #expect(index == 4)
        for short: [UInt8] in [[], [0x81], [0xC1, 0x02], [0xE1, 0x02, 0x03], [0xF0, 0x01, 0x02, 0x03]] {
            var at = 0
            #expect(UMPReader.varint(short, &at) == nil)
            #expect(at == 0, "left where it was until the rest arrives")
        }
    }

    @Test func encoderMatchesTheReaderAtEveryBoundary() {
        for value in [0, 0x7F, 0x80, (1 << 14) - 1, 1 << 14, (1 << 21) - 1, 1 << 21, (1 << 28) - 1, 1 << 28, Int(UInt32.max)] {
            #expect(read(W.varint(value)) == value)
        }
    }

    @Test func splitsPartsAcrossChunksAtEveryByte() throws {
        let parts: [(type: Int, payload: [UInt8])] = [(20, [7, 7, 7]), (21, (0..<200).map { UInt8($0) }), (22, []), (300, [1, 2])]
        let stream = parts.flatMap { W.part($0.type, $0.payload) }
        for cut in 0...stream.count {
            var reader = UMPReader()
            var got: [(type: Int, payload: [UInt8])] = []
            for chunk in [stream[..<cut], stream[cut...]] {
                reader.append(Data(chunk))
                while let next = try reader.next() { got.append((next.type, [UInt8](next.payload))) }
            }
            #expect(got.map(\.type) == parts.map(\.type), "cut at \(cut)")
            #expect(got.map(\.payload) == parts.map(\.payload), "cut at \(cut)")
            #expect(reader.isAtPartBoundary)
        }
    }

    @Test func readsByteByByte() throws {
        let stream = W.part(21, (0..<150).map { UInt8($0) }) + W.part(57, [9])
        var reader = UMPReader()
        var types: [Int] = []
        for (offset, byte) in stream.enumerated() {
            reader.append(Data([byte]))
            while let next = try reader.next() { types.append(next.type) }
            #expect(reader.isAtPartBoundary == (offset == 152 || offset == stream.count - 1), "at byte \(offset)")
        }
        #expect(types == [21, 57])
    }

    @Test func acceptsNetworkSlicesAndKeepsEarlierPayloadsIntact() throws {
        // Reading most of the first slice makes the next append compact it while its payload is still held
        let sizes = [3_300, 9_000, 100, 120_000]
        let bodies = sizes.map { [UInt8](repeating: UInt8(truncatingIfNeeded: $0), count: $0) }
        let framed = bodies.flatMap { W.part(SABRPart.media, $0) }
        let data = Data([UInt8](repeating: 0, count: 43) + framed)
        var reader = UMPReader()
        var payloads: [Data] = []
        for position in stride(from: 43, to: data.endIndex, by: 4096) {
            reader.append(data[position..<min(position + 4096, data.endIndex)])
            while let next = try reader.next() { payloads.append(next.payload) }
        }
        #expect(reader.isAtPartBoundary)
        #expect(payloads == bodies.map { Data($0) })
    }

    @Test func refusesAPartPastTheLimit() throws {
        var waiting = UMPReader()
        waiting.append(Data(W.varint(21) + W.varint(UMPReader.maxPart)))
        #expect(try waiting.next() == nil, "the largest part allowed waits for its bytes")
        var broken = UMPReader()
        broken.append(Data(W.varint(21) + W.varint(UMPReader.maxPart + 1)))
        #expect(throws: SABRFailure.malformed) { try broken.next() }
    }
}
