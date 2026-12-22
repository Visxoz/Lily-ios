import CryptoKit
import Foundation

protocol JamSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension JamSecret {
    public var description: String { "<redacted>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(reflecting: description) }
}

public struct JamInvite: Hashable, Sendable, JamSecret {
    static let version: UInt8 = 1
    static let codeLength = 66
    let secret: Data
    let hostKey: Data
    var room: Data {
        Data(SHA256.hash(data: Data("lily-jam room v1".utf8) + hostKey).prefix(16))
    }

    public var code: String {
        (Data([Self.version]) + secret + hostKey).base64URLEncodedString()
    }

    public init?(_ code: String) {
        guard code.utf8.count == Self.codeLength, code.isYouTubeIDText,
              let bytes = Data(base64URLEncoded: code), bytes.count == 49, bytes.first == Self.version,
              bytes.base64URLEncodedString() == code
        else { return nil }
        self.init(secret: Data(bytes.dropFirst().prefix(16)), hostKey: Data(bytes.suffix(32)))
    }

    init(secret: Data = JamToken.random(.bits128), hostKey: Data) {
        self.secret = secret
        self.hostKey = hostKey
    }
}

struct JamToken: Sendable, JamSecret, Equatable {
    let bytes: Data

    static func random(_ size: SymmetricKeySize) -> Data {
        SymmetricKey(size: size).withUnsafeBytes { Data($0) }
    }
}
