import Foundation
import Testing
@testable import YTMCore

extension Protobuf {
    /// A message's fields, indexed from zero, failing the test should it not parse
    static func required(_ message: some DataProtocol) throws -> Fields {
        try #require(fields(of: ArraySlice(message)))
    }

    /// Field `number`'s first message, empty when missing or broken
    static func message(_ number: UInt64, in fields: Fields) -> Fields {
        bytes(number, in: fields).flatMap { self.fields(of: $0) } ?? []
    }

    /// Every varint of field `number`, as a repeated field sends them
    static func varints(_ number: UInt64, in fields: Fields) -> [UInt64] {
        fields.compactMap { field in
            guard field.number == number, case .varint(let value) = field.value else { return nil }
            return value
        }
    }
}
