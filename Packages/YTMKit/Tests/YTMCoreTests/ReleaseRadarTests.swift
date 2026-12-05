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

    @Test func aFirstReadShowsThisYearsAndLaterOnesWhatIsNew() {
        var radar = ReleaseRadar()
        radar.note([release("a", 2026), release("b", 2025)], of: "UC1", at: start)
        #expect(ids(radar) == ["a"], "last year's is taken as seen")
        radar.note([release("c", 2026), release("d", nil), release("old", 2019), release("a", 2026), release("b", 2025)], of: "UC1", at: days(1))
        #expect(ids(radar) == ["c", "d", "a"], "newest first, one without a year may be upcoming, an old one back on the page isn't new")
        #expect(radar.releases.first?.seen == days(1))
        radar.note([release("c", 2026)], of: "UC2", at: days(1))
        #expect(ids(radar) == ["c", "d", "a"], "a release by two artists shows once")
        #expect(radar.known["UC1"]?.prefix(2) == ["c", "d"] && radar.known["UC1"]?.contains("b") == true, "seen ones stay noted")
    }

    @Test func aFirstReadInJanuaryKeepsLastYearsToo() {
        var radar = ReleaseRadar()
        radar.note([release("lastYear", 2025), release("older", 2024)], of: "UC1", at: Date(timeIntervalSince1970: 1_768_046_400))
        #expect(ids(radar) == ["lastYear"])
    }

    @Test func aFailedOrEmptyReadCountsAsTheDaysAndSeedsNothing() {
        var radar = ReleaseRadar()
        radar.note(nil, of: "UC1", at: start)
        radar.note([], of: "UC2", at: start)
        #expect(radar.known.isEmpty && radar.due(["UC1", "UC2"], at: days(0.5)).isEmpty)
        #expect(radar.due(["UC1"], at: days(1)) == ["UC1"])
        radar.note([release("a", 2025)], of: "UC2", at: days(1))
        #expect(radar.releases.isEmpty, "still the first read")
    }

    @Test func readsThirtyArtistsADayAtMost() {
        var radar = ReleaseRadar()
        for n in 0..<29 { radar.note(nil, of: "UC\(n)", at: days(0.5)) }
        #expect(radar.due(["UC0", "UCa", "UCb"], at: days(1)) == ["UCa"], "one read left in the last day")
        #expect(radar.due(["UC0", "UCa"], at: days(1.6)) == ["UC0", "UCa"])
        radar.note(nil, of: "UCa", at: days(0.5))
        #expect(radar.readsLeft(at: days(1)) == 0, "so Library's artists aren't fetched again")
    }

    @Test func aClockSetBackNeitherStallsReadsNorKeepsReleases() {
        var radar = ReleaseRadar()
        radar.note([release("a", 2026)], of: "UC1", at: days(2))
        #expect(radar.due(["UC1", "UC2"], at: start) == ["UC1", "UC2"])
        radar.trim(at: start)
        #expect(radar.releases.isEmpty)
    }

    @Test func keepsReleasesSixtyDaysAndAHundredArtists() {
        var radar = ReleaseRadar()
        radar.note([release("a", 2026)], of: "UC1", at: start)
        radar.trim(at: days(60))
        #expect(ids(radar) == ["a"])
        radar.trim(at: days(61))
        #expect(radar.releases.isEmpty)
        for n in 1...ReleaseRadar.artistsKept { radar.note([], of: "UC\(n)", at: days(62)) }
        radar.note([], of: "UCnew", at: days(63))
        radar.trim(at: days(63))
        #expect(radar.checked.count == ReleaseRadar.artistsKept && radar.checked["UCnew"] != nil)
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
