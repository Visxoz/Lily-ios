import Foundation

/// The UMP parts an audio-only SABR answer carries that matter, by type
enum SABRPart {
    static let mediaHeader = 20
    static let media = 21
    static let mediaEnd = 22
    static let nextRequestPolicy = 35
    static let redirect = 43
    static let error = 44
    static let reloadPlayer = 46
    static let contextUpdate = 57
    static let protectionStatus = 58
    static let contextPolicy = 59
}

/// Where a segment's bytes lie in the file and its time in the song
struct MediaHeader: Equatable {
    let id: Int
    let itag: Int
    let isInitialisation: Bool
    /// Nil for the initialisation segment
    let sequence: Int64?
    let start: Int64
    let length: Int64
    let startMs: Int64
    let durationMs: Int64

    init?(_ payload: Data) {
        guard let fields = Protobuf.fields(of: ArraySlice(payload)), let id = Protobuf.varint(1, in: fields),
              let itag = Protobuf.varint(3, in: fields), let length = Protobuf.varint(14, in: fields)
        else { return nil }
        self.id = Int(clamping: id)
        self.itag = Int(clamping: itag)
        isInitialisation = Protobuf.varint(8, in: fields) == 1
        sequence = Protobuf.varint(9, in: fields).map { Int64(bitPattern: $0) }
        start = Int64(bitPattern: Protobuf.varint(6, in: fields) ?? 0)
        self.length = Int64(bitPattern: length)
        startMs = Int64(bitPattern: Protobuf.varint(11, in: fields) ?? 0)
        durationMs = Int64(bitPattern: Protobuf.varint(12, in: fields) ?? 0)
        // Bounded so sums of googlevideo's numbers never overflow, and a segment must say where it starts
        let bound: ClosedRange<Int64> = 0...(1 << 40)
        guard [start, self.length, startMs, durationMs, sequence ?? 0].allSatisfy(bound.contains), self.length > 0,
              isInitialisation || (sequence != nil && Protobuf.varint(6, in: fields) != nil)
        else { return nil }
    }
}

/// One request's state, all of which SABR wants every time
struct SABRRequest {
    struct Run: Equatable {
        var first: Int64
        var last: Int64
        var startMs: Int64
        var endMs: Int64
    }

    /// YouTube Music's web client, as asked for the player answer
    static let clientName: Int64 = 67
    /// Audio alone, no video or captions
    static let audioOnly: Int64 = 1

    var playerMs: Int64
    /// Whether the file's start is held, so its initialisation segment isn't sent again
    var initialised: Bool
    /// Segments held from this request's run, so they aren't sent again
    var run: Run?
    var token: Data?
    var cookie: Data?
    /// Contexts sent, by type, and those held but not sent
    var contexts: [(type: Int64, value: Data)] = []
    var unsent: [Int64] = []

    func body(itag: Int, details: SABRDetails) -> Data {
        var format = Protobuf.field(1, Int64(itag)) + Protobuf.field(2, Int64(bitPattern: details.lastModified))
        if let xtags = details.xtags { format += Protobuf.field(3, Data(xtags.utf8)) }
        let state = Protobuf.field(28, playerMs) + Protobuf.field(40, Self.audioOnly)
        let client = Protobuf.field(1, Data(InnerTube.language.utf8)) + Protobuf.field(16, Self.clientName)
            + Protobuf.field(17, Data(ClientProfile.webRemix.version.utf8))
        var context = Protobuf.field(1, client)
        if let token { context += Protobuf.field(2, token) }
        if let cookie { context += Protobuf.field(3, cookie) }
        for (type, value) in contexts { context += Protobuf.field(5, Protobuf.field(1, type) + Protobuf.field(2, value)) }
        for type in unsent { context += Protobuf.field(6, type) }
        var body = Protobuf.field(1, state)
        if initialised { body += Protobuf.field(2, format) }
        if let run {
            let duration = run.endMs - run.startMs
            let time = Protobuf.field(1, run.startMs) + Protobuf.field(2, duration) + Protobuf.field(3, 1000)
            body += Protobuf.field(3, Protobuf.field(1, format) + Protobuf.field(2, run.startMs) + Protobuf.field(3, duration)
                + Protobuf.field(4, run.first) + Protobuf.field(5, run.last) + Protobuf.field(6, time))
        }
        return body + Protobuf.field(5, details.config) + Protobuf.field(16, format) + Protobuf.field(19, context)
    }
}

/// The contexts googlevideo asks to have sent back, as it does while holding back for an ad
struct SABRContexts {
    private var held: [Int64: Data] = [:]
    private var active: Set<Int64> = []

    var sent: [(type: Int64, value: Data)] { held.filter { active.contains($0.key) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
    var unsent: [Int64] { held.keys.filter { !active.contains($0) }.sorted() }

    mutating func update(_ payload: Data) {
        guard let fields = Protobuf.fields(of: ArraySlice(payload)), let type = Protobuf.varint(1, in: fields),
              let value = Protobuf.bytes(3, in: fields)
        else { return }
        let key = Int64(bitPattern: type)
        // Policy 2 keeps a value already held
        if Protobuf.varint(5, in: fields) != 2 || held[key] == nil { held[key] = Data(value) }
        if Protobuf.varint(4, in: fields) == 1 { active.insert(key) }
    }

    mutating func apply(policy payload: Data) {
        for field in Protobuf.fields(of: ArraySlice(payload)) ?? [] {
            let values = switch field.value {
            case .varint(let value): [value]
            case .bytes(let packed): Self.unpacked(packed)
            }
            for type in values.map({ Int64(bitPattern: $0) }) {
                switch field.number {
                case 1: active.insert(type)
                case 2: active.remove(type)
                case 3:
                    held[type] = nil
                    active.remove(type)
                default: break
                }
            }
        }
    }

    /// Repeated numbers may come packed into one field
    private static func unpacked(_ bytes: ArraySlice<UInt8>) -> [UInt64] {
        var index = bytes.startIndex
        var values: [UInt64] = []
        while index < bytes.endIndex, let value = Protobuf.varint(bytes, &index) { values.append(value) }
        return values
    }
}
