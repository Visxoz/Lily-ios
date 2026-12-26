import Foundation
import Testing
@testable import YTMCore

@Suite struct ReleaseRadarTests {
    /// Noon 15 June 2026 UTC, the same month in every time zone
    private let start = Date(timeIntervalSince1970: 1_781_524_800)

    private func release(_ id: String, _ year: Int?) -> Card {
        Card(kind: .album, id: id, title: id, subtitle: ["Single", "Artist", year.map { "\($0)" }].compactMap(\.self).joined(separator: " • "))
    }

    private func days(_ n: Double) -> Date {
        start.addingTimeInterval(n * ReleaseRadar.day)
    }

    private func ids(_ radar: ReleaseRadar) -> [String] {
        radar.releases.map(\.card.id)
    }

    @Test func aFirstReadKeepsThoseReleasedLatelyAndLaterOnesWhatIsNew() {
        var radar = ReleaseRadar()
        let first = [release("a", 2026), release("old", 2026), release("undated", 2026), release("b", 2025), release("soon", nil)]
        #expect(radar.unseen(first, of: "UC1", at: start).map(\.id) == ["a", "old", "undated"], "only this year's are worth dating")
        radar.note(first, released: ["a": days(-3), "old": days(-90)], of: "UC1", at: start)
        #expect(ids(radar) == ["a"], "one released months ago or never dated isn't new")
        let later = [release("c", 2026), release("d", nil), release("single", 2026), release("2019", 2019)] + first
        radar.note(later, released: ["c": days(0.5), "single": days(-200)], of: "UC1", at: days(1))
        #expect(Set(ids(radar).prefix(2)) == ["d", "single"] && ids(radar).suffix(2) == ["c", "a"], "new to the page, dated when seen should YouTube's date be old or missing")
        #expect(radar.releases.first?.released == days(1) && radar.releases[2].released == days(0.5))
        radar.note([release("c", 2026)], released: [:], of: "UC2", at: days(1))
        #expect(ids(radar).count == 4, "a release by two artists shows once")
        #expect(radar.known["UC1"]?.prefix(2) == ["c", "d"] && radar.known["UC1"]?.contains("b") == true, "seen ones stay noted")
    }

    @Test func aFirstReadEarlyInTheYearDatesLastYearsToo() {
        var radar = ReleaseRadar()
        let january = Date(timeIntervalSince1970: 1_768_046_400)
        #expect(radar.unseen([release("lastYear", 2025), release("older", 2024)], of: "UC1", at: january).map(\.id) == ["lastYear"])
        radar.note([release("lastYear", 2025)], released: ["lastYear": january.addingTimeInterval(-20 * ReleaseRadar.day)], of: "UC1", at: january)
        #expect(ids(radar) == ["lastYear"])
    }

    @Test func aFailedOrEmptyReadCountsAsTheDaysAndSeedsNothing() {
        var radar = ReleaseRadar()
        radar.note(nil, released: [:], of: "UC1", at: start)
        radar.note([], released: [:], of: "UC2", at: start)
        #expect(radar.known.isEmpty && radar.due(["UC1", "UC2"], at: days(0.5)).isEmpty)
        #expect(radar.due(["UC1"], at: days(1)) == ["UC1"])
        radar.note([release("a", 2026)], released: [:], of: "UC2", at: days(1))
        #expect(radar.releases.isEmpty, "still the first read")
    }

    @Test func readsThirtyArtistsADayAtMostGoingRoundThemAll() {
        var radar = ReleaseRadar()
        for n in 0..<29 { radar.note(nil, released: [:], of: "UC\(n)", at: days(0.5)) }
        #expect(radar.due(["UC0", "UCa", "UCb"], at: days(1)) == ["UCa"], "one read left in the last day")
        #expect(radar.due(["UC0", "UCa"], at: days(1.6)) == ["UCa", "UC0"], "never read first")
        radar.note(nil, released: [:], of: "UCz", at: days(1.6))
        #expect(radar.due(["UCz", "UC0", "UC2"], at: days(2.7)) == ["UC0", "UC2", "UCz"], "then read longest ago")
        radar.note(nil, released: [:], of: "UCa", at: days(0.5))
        #expect(radar.readsLeft(at: days(1)) == 0, "so Library's artists aren't fetched again")
    }

    @Test func aClockSetBackNeitherStallsReadsNorKeepsReleases() {
        var radar = ReleaseRadar()
        radar.note([release("a", 2026)], released: ["a": days(2)], of: "UC1", at: days(2))
        #expect(radar.due(["UC1", "UC2"], at: start) == ["UC2", "UC1"])
        radar.trim(at: start)
        #expect(radar.releases.isEmpty)
    }

    @Test func keepsReleasesSixtyDaysFromReleaseAndAHundredArtists() {
        var radar = ReleaseRadar()
        radar.note([release("a", 2026)], released: ["a": days(-10)], of: "UC1", at: start)
        radar.trim(at: days(50))
        #expect(ids(radar) == ["a"])
        radar.trim(at: days(51))
        #expect(radar.releases.isEmpty)
        for n in 1...ReleaseRadar.artistsKept { radar.note([], released: [:], of: "UC\(n)", at: days(62)) }
        radar.note([], released: [:], of: "UCnew", at: days(63))
        radar.trim(at: days(63))
        #expect(radar.checked.count == ReleaseRadar.artistsKept && radar.checked["UCnew"] != nil)
    }

    @Test func aRadarSavedBeforeTheDatesStartsAfresh() throws {
        let radar = ReleaseRadar(releases: [.init(card: release("a", 2026), released: start)])
        let saved = try JSONEncoder().encode(radar)
        #expect(try JSONDecoder().decode(ReleaseRadar.self, from: saved) == radar)
        let undated = Data(String(decoding: saved, as: UTF8.self).replacing(#""released""#, with: #""seen""#).utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ReleaseRadar.self, from: undated) }
    }

    @Test func readsTheTracksUploadDate() throws {
        let player = try JSON(data: Data(#"{"microformat":{"microformatDataRenderer":{"publishDate":"2026-11-30T01:00:35-08:00"}}}"#.utf8))
        #expect(YTMusic.publishDate(player) == Date(timeIntervalSince1970: 1_796_029_235))
        let day = try JSON(data: Data(#"{"microformat":{"microformatDataRenderer":{"publishDate":"2026-11-30"}}}"#.utf8))
        #expect(YTMusic.publishDate(day) == Date(timeIntervalSince1970: 1_795_996_800))
        #expect(YTMusic.publishDate(try JSON(data: Data(#"{"microformat":{}}"#.utf8))) == nil)
    }

    @Test func oneUploadedAheadOfItsReleaseCountsFromNow() {
        var radar = ReleaseRadar()
        radar.note([release("soon", 2026)], released: ["soon": days(3)], of: "UC1", at: start)
        #expect(radar.releases.first?.released == start)
        #expect(ReleaseRadar.isBeforeWindow(days(-61), at: start) && !ReleaseRadar.isBeforeWindow(days(-59), at: start))
    }

    @Test func followsSubscriptionsThenTheArtistsMostHeard() {
        let library = Page(sections: [
            .cards(CardSection(title: "Albums", cards: [Card(kind: .album, id: "MPREb_1", title: "Album")], layout: .grid)),
            .cards(CardSection(title: "Artists", cards: [Card(kind: .artist, id: "UCsub", title: "Sub")], layout: .grid)),
        ])
        func song(_ id: String, by artist: String, video: Bool = false) -> Track {
            Track(id: id, title: id, artists: [ArtistRef(id: artist, name: artist)], isVideo: video)
        }
        let heard = [
            song("1", by: "UCc"), song("2", by: "UCb"), song("3", by: "UCb"), song("4", by: "UCsub"),
            song("5", by: "UCv", video: true), Track(id: "6", title: "6"),
        ]
        #expect(ReleaseRadar.artists(library: library, heard: heard) == ["UCsub", "UCb", "UCc"])
        #expect(ReleaseRadar.artists(library: nil, heard: heard) == ["UCb", "UCc", "UCsub"], "signed out, ties go to the latest played")
    }
}
