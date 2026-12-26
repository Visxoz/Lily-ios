import Foundation
import Testing
@testable import YTMCore

@Suite struct RemixVersionTests {
    @Test func findsTheVersionInThePage() {
        let page = Array(#"<script>ytcfg.set({"INNERTUBE_API_KEY":"x","INNERTUBE_CLIENT_VERSION":"1.20261201.01.00","GL":"GB"});"#.utf8)
        #expect(RemixVersion.find(in: page) == "1.20261201.01.00")
        #expect(RemixVersion.find(in: page.prefix(80)) == nil, "the value isn't all in yet")
        #expect(RemixVersion.find(in: Data(page)) == "1.20261201.01.00")
        #expect(RemixVersion.find(in: Array("no config here".utf8)) == nil)
        let endless = Array(#""INNERTUBE_CLIENT_VERSION":""#.utf8) + Array(repeating: UInt8(ascii: "1"), count: 64) + [UInt8(ascii: "\"")]
        #expect(RemixVersion.find(in: endless) == nil, "too long to be one")
    }

    @Test func takesOnlyPlausibleVersions() {
        #expect(RemixVersion.isValid("1.20261201.01.00"))
        #expect(!RemixVersion.isValid("2.20261201.01.00"), "another client's")
        #expect(!RemixVersion.isValid("1.20261201.01"))
        #expect(!RemixVersion.isValid("1.20261201.01.00.0"))
        #expect(!RemixVersion.isValid("1.20261201.01.00."), "an empty part")
        #expect(!RemixVersion.isValid(".1.20261201.01.00"))
        #expect(!RemixVersion.isValid("1.2026120a.01.00"))
        #expect(!RemixVersion.isValid("1.2026120\u{0661}.01.00"), "a digit that isn't ASCII")
        #expect(!RemixVersion.isValid("1..01.00"))
        #expect(!RemixVersion.isValid("1.20261201.01.00\r\n"))
        #expect(!RemixVersion.isValid(""))
        #expect(!RemixVersion.isValid("1.123456789012345.1.1"))
    }

    @Test func onlyMovesForward() {
        #expect(RemixVersion.adopted("1.20200101.01.00", over: nil) == nil, "older than built in")
        #expect(RemixVersion.adopted("1.29991231.10.00", over: nil) == "1.29991231.10.00")
        #expect(RemixVersion.adopted("1.29991231.9.00", over: "1.29991231.10.00") == "1.29991231.10.00", "compared as numbers")
        #expect(RemixVersion.adopted("junk", over: "1.29991231.10.00") == "1.29991231.10.00")
        #expect(RemixVersion.adopted("1.29991231.10.00", over: "1.29991231.10.00") == "1.29991231.10.00")
        #expect(RemixVersion.isNewer("1.20261201.10.00", than: "1.20261201.9.00"))
        #expect(!RemixVersion.isNewer("1.20261201.01.00", than: "1.20261201.01.00"))
    }

    @Test func checksADayAfterTheLastWhateverTheClock() {
        #expect(!RemixVersion.isRecent(nil))
        #expect(RemixVersion.isRecent(.now.addingTimeInterval(-3600)))
        #expect(!RemixVersion.isRecent(.now.addingTimeInterval(-25 * 3600)))
        #expect(!RemixVersion.isRecent(.now.addingTimeInterval(3600)), "a clock set back")
    }

    @Test func savesTheDaysCheckEvenWhenItFindsNothing() {
        let dir = URL.temporaryDirectory.appending(path: "ytm-remix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        RemixVersion.seedIfNeeded(store: store)
        RemixVersion.learn(nil, store: store)
        let saved = store.load(RemixVersion.Saved.self, from: .clientVersion)
        #expect(saved?.value == RemixVersion.current ?? ClientProfile.webRemix.builtVersion)
        #expect(RemixVersion.isRecent(saved?.checked))
    }
}
