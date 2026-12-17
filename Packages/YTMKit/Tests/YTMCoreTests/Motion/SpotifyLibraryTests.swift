import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct SpotifyLibraryTests {
    private let search = String(repeating: "0123456789abcdef", count: 4)
    private let other = String(repeating: "fedcba9876543210", count: 4)
    private let stalled = YTMError(.parse, "stalled")

    private var config: SpotifyCanvas.Config {
        SpotifyCanvas.Config(version: 3, secret: "k", search: search, library: nil, playlist: other, liked: search)
    }

    // MARK: - Script

    @Test func readsImportsHashesWhereTheScriptHasThem() throws {
        let script = #"""
            {secret:'k',version:3};let a=new x.l("searchSuggestions","query","\#(search)",null),
            b=new x.l("libraryV3","query","\#(other)",null),c=new x.l("fetchPlaylistContents","query","\#(other)",null);
            """#
        let config = try #require(SpotifyCanvas.config(inScript: Data(script.utf8)))
        #expect(config.search == search && config.library == other && config.playlist == other)
        #expect(config.liked == nil, "one the script lacks doesn't cost Canvas the rest")
    }

    @Test func decodesAConfigKeptBeforeImport() throws {
        let kept = #"{"version":3,"secret":"k","search":"\#(search)"}"#
        let config = try JSONDecoder().decode(SpotifyCanvas.Config.self, from: Data(kept.utf8))
        #expect(config == SpotifyCanvas.Config(version: 3, secret: "k", search: search))
    }

    // MARK: - Library

    @Test func readsThePlaylistsAndLikedSongsPassingOverFolders() throws {
        let answer = #"""
            {"data":{"me":{"libraryV3":{"__typename":"LibraryPage","totalCount":5,"items":[
            {"item":{"__typename":"LibraryPseudoPlaylistResponseWrapper","_uri":"spotify:collection:tracks",
              "data":{"__typename":"PseudoPlaylist","uri":"spotify:collection:tracks","name":"Liked Songs","count":321}}},
            {"item":{"__typename":"LibraryFolderResponseWrapper","_uri":"spotify:user:me:folder:1",
              "data":{"__typename":"Folder","uri":"spotify:user:me:folder:1","name":"Old"}}},
            {"item":{"__typename":"PlaylistResponseWrapper","_uri":"spotify:playlist:a",
              "data":{"__typename":"Playlist","uri":"spotify:playlist:a","name":"Road trip"}}},
            {"item":{"__typename":"LibraryPseudoPlaylistResponseWrapper","_uri":"spotify:collection:your-episodes",
              "data":{"__typename":"PseudoPlaylist","uri":"spotify:collection:your-episodes","name":"Your Episodes","count":2}}},
            {"item":{"__typename":"PlaylistResponseWrapper","_uri":"spotify:playlist:b","data":{"__typename":"NotFound"}}}
            ]}}}}
            """#
        let page = try #require(SpotifyCanvas.library(in: json(answer)))
        #expect(page.items == [
            SpotifyPlaylist(uri: "spotify:collection:tracks", name: "Liked Songs", count: 321),
            SpotifyPlaylist(uri: "spotify:playlist:a", name: "Road trip", count: nil),
        ])
        #expect(page.read == 5 && page.total == 5)
        #expect(try SpotifyCanvas.library(in: json(#"{"data":{"me":null}}"#)) == nil, "signed out isn't an empty library")
    }

    // MARK: - Songs

    @Test func readsAPlaylistsSongsPassingOverWhatIsNoSong() throws {
        let answer = #"""
            {"data":{"playlistV2":{"__typename":"Playlist","content":{"totalCount":7,"items":[
            {"itemV2":{"__typename":"TrackResponseWrapper","data":{"__typename":"Track","uri":"spotify:track:1",
              "name":"Get Lucky (feat. Pharrell Williams)","albumOfTrack":{"name":"Random Access Memories"},
              "artists":{"items":[{"profile":{"name":"Daft Punk"}},{"profile":{"name":"Pharrell Williams"}}]},
              "trackDuration":{"totalMilliseconds":369626}}}},
            {"itemV2":{"__typename":"TrackResponseWrapper","data":{"__typename":"Track","uri":"spotify:track:2","name":"Loose",
              "albumOfTrack":null,"artists":{"items":[{"profile":{"name":"Band"}}]},"trackDuration":{"totalMilliseconds":205000}}}},
            {"itemV2":{"__typename":"LocalTrackResponseWrapper","data":{"__typename":"LocalTrack","uri":"spotify:local:Me::Demo:200",
              "name":"Demo","artistName":"Me"}}},
            {"itemV2":{"__typename":"TrackResponseWrapper","data":{"__typename":"NotFound"}}},
            {"itemV2":{"__typename":"EpisodeOrChapterResponseWrapper","data":{"__typename":"Episode","name":"Show"}}},
            {"itemV2":{"__typename":"TrackResponseWrapper","data":{"__typename":"Track","name":"Nobody's","artists":{"items":[]}}}},
            {"itemV2":null}
            ]}}}}
            """#
        let query = SpotifyCanvas.TrackQuery(uri: "spotify:playlist:a", config: config)
        #expect(query.operation == "fetchPlaylistContents" && query.hash == other && query.variables["uri"] as? String == "spotify:playlist:a")
        let page = try #require(query.tracks(in: json(answer)))
        #expect(page.items == [
            ImportRow(
                title: "Get Lucky (feat. Pharrell Williams)", artist: "Daft Punk, Pharrell Williams", album: "Random Access Memories",
                duration: 369.626
            ),
            ImportRow(title: "Loose", artist: "Band", duration: 205),
        ])
        #expect(page.read == 7 && page.total == 7, "every entry counts toward the next page")
    }

    @Test func readsLikedSongsByTheirOwnLength() throws {
        let answer = #"""
            {"data":{"me":{"library":{"tracks":{"__typename":"UserLibraryTrackPage","totalCount":1,"items":[
            {"track":{"_uri":"spotify:track:1","data":{"__typename":"Track","name":"Song",
              "artists":{"items":[{"profile":{"name":"Band"}}]},"albumOfTrack":{"name":"Record"},
              "duration":{"totalMilliseconds":225000}}}}]}}}}}
            """#
        let liked = SpotifyCanvas.TrackQuery(uri: SpotifyCanvas.likedSongs, config: config)
        #expect(liked.operation == "fetchLibraryTracks" && liked.hash == search && liked.variables.isEmpty)
        let page = try #require(liked.tracks(in: json(answer)))
        #expect(page.items == [ImportRow(title: "Song", artist: "Band", album: "Record", duration: 225)])
        let playlist = SpotifyCanvas.TrackQuery(uri: "spotify:playlist:a", config: config)
        #expect(try playlist.tracks(in: json(answer)) == nil, "a playlist's answer is read only as one")
        let uncounted = #"{"data":{"me":{"library":{"tracks":{"items":[]}}}}}"#
        #expect(try liked.tracks(in: json(uncounted)) == nil, "without a count it could end early unseen")
    }

    // MARK: - Paging

    @Test func pagesUntilTheCountOrTheCap() async throws {
        let asked = Mutex<[Int]>([])
        let found = try await SpotifyCanvas.pages(cap: 250, failing: stalled) { offset in
            asked.withLock { $0.append(offset) }
            return SpotifyCanvas.Page(items: Array(offset..<offset + 100), read: 100, total: 1000)
        }
        let cappedOffsets = asked.withLock(\.self)
        #expect(cappedOffsets.first == 0 && cappedOffsets.sorted() == [0, 100, 200], "stops once past the cap")
        #expect(found.items == Array(0..<250) && found.cut, "kept to the cap")

        asked.withLock { $0.removeAll() }
        let whole = try await SpotifyCanvas.pages(cap: 3, failing: stalled) { offset in
            asked.withLock { $0.append(offset) }
            return SpotifyCanvas.Page(items: [offset], read: 100, total: 250)
        }
        let wholeOffsets = asked.withLock(\.self)
        #expect(wholeOffsets.first == 0 && wholeOffsets.sorted() == [0, 100, 200] && whole.items == [0, 100, 200] && !whole.cut, "the cap counts items kept, not entries")
    }

    @Test func cutsOnlyWhereSongsAreLeft() async throws {
        let exact = try await SpotifyCanvas.pages(cap: 2, failing: stalled) { _ in SpotifyCanvas.Page(items: [1, 2], read: 2, total: 2) }
        #expect(exact.items == [1, 2] && !exact.cut, "exactly the cap")
        let more = try await SpotifyCanvas.pages(cap: 2, failing: stalled) { _ in SpotifyCanvas.Page(items: [1, 2], read: 2, total: 5) }
        #expect(more.items == [1, 2] && more.cut, "the cap with more to come")
        let past = try await SpotifyCanvas.pages(cap: 2, failing: stalled) { _ in SpotifyCanvas.Page(items: [1, 2, 3], read: 3, total: 3) }
        #expect(past.items == [1, 2] && past.cut, "past the cap")
    }

    @Test func pagesFromWhereTheLastEndedAndFailsOnAnEmptyOneShortOfTheCount() async throws {
        let asked = Mutex<[Int]>([])
        do {
            _ = try await SpotifyCanvas.pages(cap: .max, failing: stalled) { offset in
                asked.withLock { $0.append(offset) }
                return offset == 0 ? SpotifyCanvas.Page(items: [1, 2], read: 30, total: 1000) : SpotifyCanvas.Page(items: [], read: 0, total: 1000)
            }
            Issue.record("an empty page short of the count ended the list")
        } catch let error as YTMError {
            #expect(error == stalled)
        }
        let offsets = asked.withLock(\.self)
        #expect(offsets == [0, 30], "a short page isn't taken for a full one, and an empty one stops the paging")
        let empty = try await SpotifyCanvas.pages(cap: .max, failing: stalled) { _ in SpotifyCanvas.Page(items: [Int](), read: 0, total: 0) }
        #expect(empty.items.isEmpty && !empty.cut, "an empty playlist is no failure")
    }

    @Test(.timeLimit(.minutes(1))) func parallelisesPagesWithBoundedConcurrencyAndExactOffsetOrder() async throws {
        final class ConcurrencyTracker: Sendable {
            let state = Mutex((active: 0, peak: 0))
            func enter() {
                state.withLock { s in
                    s.active += 1
                    if s.active > s.peak { s.peak = s.active }
                }
            }
            func leave() { state.withLock { $0.active -= 1 } }
            var peak: Int { state.withLock(\.peak) }
        }
        let tracker = ConcurrencyTracker()
        let found = try await SpotifyCanvas.pages(pageSize: 100, cap: .max, width: 4, failing: stalled) { offset in
            tracker.enter()
            defer { tracker.leave() }
            // Earlier offsets finish slower so out-of-order completion still must yield exact offset order
            if offset > 0 {
                let delayMs = max(5, (700 - offset) / 10)
                try await Task.sleep(for: .milliseconds(delayMs))
            }
            let remaining = min(100, 650 - offset)
            return SpotifyCanvas.Page(items: Array(offset..<offset + remaining), read: remaining, total: 650)
        }
        #expect(found.items == Array(0..<650) && !found.cut, "exact offset order preserved across parallel waves")
        #expect(tracker.peak >= 2 && tracker.peak <= 4, "bounded concurrency width 4")

        // Mid-wave short page falls back cleanly to sequential without skipping entries
        let shortWave = try await SpotifyCanvas.pages(pageSize: 100, cap: .max, width: 4, failing: stalled) { offset in
            switch offset {
            case 0: SpotifyCanvas.Page(items: Array(0..<100), read: 100, total: 260)
            case 100: SpotifyCanvas.Page(items: Array(100..<160), read: 60, total: 260)
            case 160: SpotifyCanvas.Page(items: Array(160..<260), read: 100, total: 260)
            default: SpotifyCanvas.Page(items: Array(offset..<min(offset + 100, 260)), read: max(0, min(100, 260 - offset)), total: 260)
            }
        }
        #expect(shortWave.items == Array(0..<260) && !shortWave.cut)
    }

    @Test(.timeLimit(.minutes(1))) func speculativeErrorsAreIgnoredOversizedPagesStepSequentiallyAndReserveIsCapped() async throws {
        // An error on an unneeded speculative offset is ignored once an earlier offset finishes the list
        let shrank = try await SpotifyCanvas.pages(pageSize: 100, cap: .max, width: 4, failing: stalled) { offset in
            switch offset {
            case 0: SpotifyCanvas.Page(items: Array(0..<100), read: 100, total: 350)
            case 100: SpotifyCanvas.Page(items: Array(100..<150), read: 50, total: 150)
            default: throw YTMError(status: 500)
            }
        }
        #expect(shrank.items == Array(0..<150) && !shrank.cut)

        // A page that reads past pageSize switches to sequential from its end and ignores speculative errors
        let oversized = try await SpotifyCanvas.pages(pageSize: 100, cap: .max, width: 4, failing: stalled) { offset in
            switch offset {
            case 0: SpotifyCanvas.Page(items: Array(0..<100), read: 100, total: 300)
            case 100: SpotifyCanvas.Page(items: Array(100..<220), read: 120, total: 300)
            case 220: SpotifyCanvas.Page(items: Array(220..<300), read: 80, total: 300)
            default: throw YTMError(status: 500)
            }
        }
        #expect(oversized.items == Array(0..<300) && !oversized.cut)

        // An absurdly large totalCount caps initial reservation without failing or over-allocating
        let huge = try await SpotifyCanvas.pages(pageSize: 100, cap: .max, width: 2, failing: stalled) { offset in
            if offset == 0 {
                return SpotifyCanvas.Page(items: [1, 2], read: 2, total: 100_000_000)
            }
            return SpotifyCanvas.Page(items: [3], read: 1, total: 3)
        }
        #expect(huge.items == [1, 2, 3] && !huge.cut)
    }
}

// MARK: - Links

private let id = "37i9dQZF1DXcBWIGoYBM5M"

extension SpotifyLibraryTests {
    @Test(arguments: [
        "https://open.spotify.com/playlist/\(id)",
        "https://open.spotify.com/playlist/\(id)?si=a1b2c3d4e5f6",
        "https://open.spotify.com/intl-de/playlist/\(id)?si=x",
        "spotify:playlist:\(id)",
        "  \n https://open.spotify.com/playlist/\(id)\t ",
    ])
    func readsAPlaylistLink(_ link: String) {
        #expect(SpotifyPlaylist.uri(link: link) == "spotify:playlist:\(id)")
    }

    @Test(arguments: [
        "https://open.spotify.com/album/\(id)",
        "https://open.spotify.com/track/\(id)",
        "https://open.spotify.com/playlist/\(id.dropLast())",
        "https://open.spotify.com/playlist/\(id)A",
        "spotify:playlist:\(id.dropLast())",
        "https://example.com/playlist/\(id)",
        "https://open.spotify.com.example.com/playlist/\(id)",
        "http://open.spotify.com/playlist/\(id)",
        "https://spotify.link/AbCdEfGhIjK",
        "spotify:album:\(id)",
        "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5-",
        "",
    ])
    func passesOverAnythingButAPlaylistLink(_ link: String) {
        #expect(SpotifyPlaylist.uri(link: link) == nil)
    }

    @Test func namesALinkedPlaylistAsAsked() throws {
        let linked = try #require(SpotifyPlaylist(link: "spotify:playlist:\(id)", name: "Shared"))
        #expect(linked == SpotifyPlaylist(uri: "spotify:playlist:\(id)", name: "Shared", count: nil))
    }
}
