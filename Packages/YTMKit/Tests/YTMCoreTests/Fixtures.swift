import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import YTMCore

func json(_ text: String) throws -> JSON {
    try JSON(data: Data(text.utf8))
}

func settings(_ json: String) throws -> Settings {
    try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
}

func roundTripped(_ original: Settings) throws -> Settings {
    try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(original))
}

/// VisitorData's saved file, in the same shape
struct SavedVisitor: Codable, Sendable {
    let value: String
    let fetched: Date
}

/// Hands out v1, v2 and so on, counting the fetches
actor VisitorIssuer {
    private(set) var fetches = 0

    func issue() -> String {
        fetches += 1
        return "v\(fetches)"
    }
}

/// How much work ran, and how much of it at once
final class ConcurrencyTracker: Sendable {
    private let state = Mutex((active: 0, peak: 0, total: 0))

    func reset() {
        state.withLock { $0 = (0, 0, 0) }
    }

    func enter() {
        state.withLock { s in
            s.active += 1
            s.total += 1
            if s.active > s.peak { s.peak = s.active }
        }
    }

    func leave() {
        state.withLock { $0.active -= 1 }
    }

    func snapshot() -> (active: Int, peak: Int, total: Int) {
        state.withLock(\.self)
    }
}

/// Four bytes a pixel, the last ignored
func bitmap(_ width: Int, _ height: Int, _ pixels: Data) throws -> CGImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try #require(CGDataProvider(data: pixels as CFData))
    return try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
        decode: nil, shouldInterpolate: false, intent: .defaultIntent
    ))
}

/// Noon in GMT unless an hour is given
func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
    gmtCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
}

/// Polls until the condition holds, and fails the test if it hasn't within five seconds
func waitFor(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    try #require(await condition())
}

func column(_ runs: String) -> String {
    #"{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[\#(runs)]}}}"#
}

func row(_ n: Int) -> String {
    #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"v\#(n)"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song \#(n)"}]}}}]}}"#
}

func browse(_ id: String, _ pageType: String) -> String {
    #"{"browseEndpoint":{"browseId":"\#(id)","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"\#(pageType)"}}}}"#
}

/// A page whose sections are `contents`
func browsePage(_ contents: String) -> String {
    #"{"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[\#(contents)]}}}}]}}}"#
}

func watchConfig(_ type: String) -> String {
    #""watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\#(type)"}}"#
}

func signedInAuth() async throws -> GoogleAuth {
    let auth = GoogleAuth(persists: false)
    let cookie = try #require(HTTPCookie(properties: [.name: "SAPISID", .value: "abc", .domain: ".youtube.com", .path: "/"]))
    try await auth.signIn(cookies: [cookie])
    return auth
}

/// A protocol sees a body as a stream
func requestBody(of request: URLRequest) -> Data {
    guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
    stream.open()
    defer { stream.close() }
    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let read = stream.read(&buffer, maxLength: buffer.count)
        guard read > 0 else { return body }
        body.append(buffer, count: read)
    }
}

func image(_ width: Int = 8, _ height: Int = 8, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b) = colour(x, y)
            bytes.replaceSubrange((y * width + x) * 4..<(y * width + x) * 4 + 3, with: [r, g, b])
        }
    }
    return try bitmap(width, height, Data(bytes))
}

/// Hands out each slice only when asked, so `bytesRead` shows how far a scan went
final class CountingChunks: Sendable {
    private let data: Data
    private let chunkSize: Int
    private let consumed = Mutex(0)

    init(_ text: String, chunkSize: Int) {
        data = Data(text.utf8)
        self.chunkSize = chunkSize
    }

    var bytesRead: Int {
        consumed.withLock { $0 }
    }

    var stream: AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in
            consumed.withLock { offset in
                guard offset < data.count else { return nil }
                let slice = data.dropFirst(offset).prefix(chunkSize)
                offset += slice.count
                return slice
            }
        })
    }
}
