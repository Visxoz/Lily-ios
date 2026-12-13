import Foundation
import Testing
@testable import YTMCore

/// A long playlist's later batches, as `YTMusic.loadStep` takes each one on from the step before.
@Suite struct PlaylistBatchTests {
    private func rows(_ entries: [(song: String, entry: String?)]) throws -> [JSON] {
        let rows = entries.map {
            #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"\#($0.song)""#
                + ($0.entry.map { #","playlistSetVideoId":"\#($0)""# } ?? "") + "},"
                + #""flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song \#($0.song)"}]}}}]}}"#
        }
        return try JSON(data: Data(("[" + rows.joined(separator: ",") + "]").utf8)).array
    }

    private func page(after entries: [(song: String, entry: String?)], fetched: Int? = nil, id: String? = nil) throws -> Page {
        var seen = Set<String>()
        let first = Renderers.playlistRows(try rows(entries), seen: &seen)
        return Page(
            header: PageHeader(label: "Playlist", title: "Mix", playlistId: id),
            sections: [.tracks(TrackSection(title: "", tracks: first.tracks, mode: .section))],
            more: .tracks(token: "t1", seen: seen, fetched: fetched ?? first.fetched)
        )
    }

    private func step(_ page: Page, _ entries: [(song: String, entry: String?)], next: String?) throws -> Page {
        guard case .tracks(let token, var seen, let fetched, let followed)? = page.more else {
            Issue.record("the page had no step left")
            return page
        }
        let before = seen.count
        let batch = Renderers.playlistRows(try rows(entries), seen: &seen)
        return Renderers.addingBatch(
            (batch.tracks, batch.fetched, next), to: page, followed: followed.union([token]), seen: seen,
            newEntries: seen.count > before, fetched: fetched
        )
    }

    @Test func dropsRepeatedEntriesButNotSongsListedTwiceCountingThem() throws {
        var seen = Set<String>()
        let first = Renderers.playlistRows(try rows([("a", "S1"), ("b", "S2"), ("c", "S3")]), seen: &seen)
        // Starting over at b, then a listed again under a new entry, and rows with no entry ID.
        let next = Renderers.playlistRows(try rows([("b", "S2"), ("c", "S3"), ("a", "S4"), ("d", nil), ("d", nil)]), seen: &seen)
        #expect(first.tracks.map(\.id) + next.tracks.map(\.id) == ["a", "b", "c", "a", "d", "d"])
        #expect(next.fetched == 5, "the repeats count towards the playlist's cap")
        #expect(next.tracks.allSatisfy { $0.setVideoId == nil }, "entry IDs only for the account's own")
        let again = Renderers.playlistRows(try rows([("a", "S1")]), entries: true, seen: &seen)
        #expect(again.tracks.isEmpty && again.fetched == 1)
    }

    @Test func endsAtABatchOfOnlyRepeatsARepeatedTokenOrOneOfNothing() throws {
        let first = try page(after: [("a", "S1"), ("b", "S2"), ("c", "S3")])
        let repeats = try step(first, [("b", "S2"), ("c", "S3")], next: "t2")
        #expect(repeats.headerTracks.map(\.id) == ["a", "b", "c"])
        #expect(repeats.more == nil, "the tokens went round, so the list ends")
        #expect(repeats.header?.count == 3)
        let looped = try step(first, [("d", "S4")], next: "t1")
        #expect(looped.headerTracks.map(\.id) == ["a", "b", "c", "d"] && looped.more == nil, "the same token again ends it")
        let fresh = try step(first, [("a", "S1"), ("d", "S4")], next: "t2")
        #expect(fresh.headerTracks.map(\.id) == ["a", "b", "c", "d"], "the entries seen are handed on")
        #expect(fresh.more == .tracks(token: "t2", seen: ["S1", "S2", "S3", "S4"], fetched: 5, followed: ["t1"]))
        #expect(fresh.header?.count == nil && fresh.header?.meta == "", "uncounted while YouTube gave no length and more may come")
        let unlisted = try step(fresh, [("e", nil)], next: "t3")
        #expect(
            unlisted.more == .tracks(token: "t3", seen: ["S1", "S2", "S3", "S4"], fetched: 6, followed: ["t1", "t2"]),
            "rows with no entry ID still lead on"
        )
        let greyed = try step(fresh, [], next: "t3")
        #expect(
            greyed.more == .tracks(token: "t3", seen: ["S1", "S2", "S3", "S4"], fetched: 6, followed: ["t1", "t2"]),
            "an empty batch with a new token still leads on"
        )
        let whole = try step(fresh, [], next: nil)
        #expect(whole.more == nil, "an empty batch with no token ends the playlist")
        #expect(whole.header?.count == 4)
        #expect(!Renderers.wentRound(fetched: 2, kept: 0, newEntries: true), "new rows that didn't parse aren't a loop")
    }

    @Test func endsWhenTokensLoopOverRowsWithNoEntryID() throws {
        let first = try page(after: [("a", nil)])
        let second = try step(first, [("b", nil)], next: "t2")
        #expect(second.more == .tracks(token: "t2", fetched: 2, followed: ["t1"]))
        let back = try step(second, [("c", nil)], next: "t1")
        #expect(back.headerTracks.map(\.id) == ["a", "b", "c"] && back.more == nil, "t1 to t2 and back to t1 ends it")
    }

    @Test func capsOnlyAnEndlessMixCountingRepeats() throws {
        let mix = try page(after: [("a", "S1")], fetched: YTMusic.playlistLimit - 2, id: "RDAMVMmix")
        let capped = try step(mix, [("a", "S1"), ("b", "S2")], next: "t2")
        #expect(capped.headerTracks.map(\.id) == ["a", "b"])
        #expect(capped.more == nil)
        let under = try step(mix, [("b", "S2")], next: "t2")
        #expect(under.more == .tracks(token: "t2", seen: ["S1", "S2"], fetched: YTMusic.playlistLimit - 1, followed: ["t1"]))
        let playlist = try page(after: [("a", "S1")], fetched: YTMusic.playlistLimit - 2, id: "PLlong")
        let past = try step(playlist, [("a", "S1"), ("b", "S2")], next: "t2")
        #expect(
            past.more == .tracks(token: "t2", seen: ["S1", "S2"], fetched: YTMusic.playlistLimit, followed: ["t1"]),
            "a real playlist streams past 500"
        )
        #expect(YTMusic.cap(for: "") == YTMusic.cap(for: "PLlong"), "Library songs, with no ID, aren't capped as a mix")
    }
}
