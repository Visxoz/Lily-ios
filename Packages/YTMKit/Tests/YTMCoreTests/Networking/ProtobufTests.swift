import Foundation
import Testing
@testable import YTMCore

@Suite struct ProtobufTests {
    @Test func writesFieldsAsProtobufDoes() {
        #expect([UInt8](Protobuf.field(1, 150)) == [0x08, 0x96, 0x01])
        #expect([UInt8](Protobuf.field(2, Data("testing".utf8))) == [0x12, 0x07] + Array("testing".utf8))
        #expect([UInt8](Protobuf.field(19, Data())) == [0x9A, 0x01, 0x00], "a key past one byte")
        #expect([UInt8](Protobuf.field(1, Data(count: 200)).prefix(3)) == [0x0A, 0xC8, 0x01], "a length past one byte")
        #expect([UInt8](Protobuf.field(1, -1)) == [0x08] + [UInt8](repeating: 0xFF, count: 9) + [0x01], "two's complement in ten bytes")
    }

    @Test func readsBackWhatItWrites() throws {
        let inner = Protobuf.field(1, 7) + Protobuf.field(2, Data("deep".utf8))
        let message = Protobuf.field(3, -2) + Protobuf.field(4, inner) + Protobuf.field(3, 9) + Protobuf.field(5, .max)
        let read = try Protobuf.required(message)
        #expect(read.map(\.number) == [3, 4, 3, 5])
        #expect(Protobuf.varint(3, in: read).map { Int64(bitPattern: $0) } == -2, "the first of a repeated field")
        #expect(Protobuf.varint(5, in: read) == UInt64(Int64.max))
        #expect(Protobuf.varint(4, in: read) == nil, "not a varint")
        #expect(Protobuf.bytes(3, in: read) == nil, "not length-delimited")
        #expect(Protobuf.varint(6, in: read) == nil && Protobuf.bytes(6, in: read) == nil)
        // A nested message's indices start part way into the outer one
        let nested = try #require(Protobuf.bytes(4, in: read))
        #expect(nested.startIndex > 0)
        let deeper = try #require(Protobuf.fields(of: nested))
        #expect(Protobuf.varint(1, in: deeper) == 7)
        #expect(Protobuf.bytes(2, in: deeper).map { Array($0) } == Array("deep".utf8))
        #expect(Protobuf.range(of: 1, in: nested) == nested.startIndex + 1..<nested.startIndex + 2, "the varint's bytes")
        #expect(Protobuf.range(of: 2, in: nested) == nested.startIndex + 4..<nested.endIndex, "the value, not its length")
        #expect(Protobuf.range(of: 9, in: nested) == nil)
    }

    @Test func skipsFixedWidthFields() throws {
        let message = Data([0x19] + [UInt8](repeating: 1, count: 8) + [0x25, 1, 2, 3, 4]) + Protobuf.field(1, 5)
        let read = try Protobuf.required(message)
        #expect(read.map(\.number) == [1])
        #expect(Protobuf.varint(1, in: read) == 5)
    }

    @Test func refusesBrokenMessages() {
        let whole = Protobuf.field(1, Data([1, 2, 3]))
        #expect(Protobuf.fields(of: ArraySlice(whole.dropLast())) == nil, "cut short")
        #expect(Protobuf.fields(of: [0x0A, 0x7F]) == nil, "longer than the message")
        #expect(Protobuf.fields(of: [0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]) == nil, "a length past Int")
        #expect(Protobuf.fields(of: [0x08]) == nil, "a key with no value")
        #expect(Protobuf.fields(of: [0x0B]) == nil, "a group, which nothing here sends")
        #expect(Protobuf.fields(of: [0x0D, 1, 2]) == nil, "a fixed-width value cut short")
        #expect(Protobuf.fields(of: []).map(\.isEmpty) == true)
    }

    @Test func readsVarintsOfAtMostTenBytes() {
        let longest: ArraySlice<UInt8> = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
        var index = longest.startIndex
        #expect(Protobuf.varint(longest, &index) == .max)
        #expect(index == longest.endIndex)
        let tooLong: ArraySlice<UInt8> = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
        var at = tooLong.startIndex
        #expect(Protobuf.varint(tooLong, &at) == nil)
    }
}
