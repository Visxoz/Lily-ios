import Foundation
import Testing
@testable import YTMCore

@Suite struct ImportRowTests {
    private func rows(_ text: String) -> [ImportRow] { ImportRow.rows(in: Data(text.utf8)).rows }

    @Test func exportify() {
        let file = """
            "Track URI","Track Name","Artist URI(s)","Artist Name(s)","Album Name","Album Artist Name(s)","Track Duration (ms)"
            "spotify:track:1","Get Lucky (feat. Pharrell Williams)","spotify:artist:1","Daft Punk, Pharrell Williams","Random Access Memories","Daft Punk","369626"
            "spotify:track:2","Who Dat Boy","spotify:artist:2","Tyler\\, The Creator, A$AP Rocky","Flower Boy","Tyler\\, The Creator","205000"
            """
        #expect(rows(file) == [
            ImportRow(
                title: "Get Lucky (feat. Pharrell Williams)", artist: "Daft Punk, Pharrell Williams", album: "Random Access Memories",
                duration: 369.626
            ),
            ImportRow(title: "Who Dat Boy", artist: "Tyler, The Creator, A$AP Rocky", album: "Flower Boy", duration: 205),
        ])
    }

    @Test func tuneMyMusicHasNoLength() {
        let file = "Track name,Artist name,Album,Playlist name,Type,ISRC\r\nSong,Band,Record,Mine,Playlist,X\r\n"
        #expect(rows(file) == [ImportRow(title: "Song", artist: "Band", album: "Record")])
    }

    @Test func takeoutRowsNeedNoMatching() {
        let file = "Video ID,Playlist Video Creation Timestamp\n dQw4w9WgXcQ ,2024-01-01T00:00:00+00:00\nnot an id,2024-01-01\n"
        #expect(rows(file).map(\.videoId) == ["dQw4w9WgXcQ"])
        #expect(rows(file).first?.track.title == "dQw4w9WgXcQ", "an ID alone is shown as itself")
    }

    @Test func olderTakeoutHeaderFollowsThePlaylistsDetails() {
        let file = """
            Playlist Id,Channel Id,Time Created,Time Updated,Title,Description,Visibility
            PLx,UCx,2020,2021,Mine,,Private

            Video Id,Time Added
            dQw4w9WgXcQ,2020
            """
        #expect(rows(file).map(\.videoId) == ["dQw4w9WgXcQ"])
    }

    @Test func plainFileWithAClock() {
        let file = "\u{FEFF}TITLE,Artist,Duration\nSong,Band,3:45\nNo artist,,1:00\nOther,Band,225\n"
        #expect(rows(file) == [ImportRow(title: "Song", artist: "Band", duration: 225), ImportRow(title: "Other", artist: "Band")])
    }

    @Test func nonsenseLengthsAreNone() {
        #expect(rows("Title,Artist,Duration (ms)\nA,B,inf\nC,D,1e30\nE,F,nan\n").allSatisfy { $0.duration == nil })
        #expect(rows("Title,Artist,Length\nA,B,999999999999999999:00\n").first?.duration == nil)
    }

    @Test func withoutAKnownHeaderNothingIsRead() {
        #expect(rows("Song,Band\nOther,Band\n").isEmpty)
    }

    @Test func rowsStopAtYouTubesLimit() {
        let whole = ImportRow.rows(in: Data(("Title,Artist\n" + String(repeating: "Song,Band\n", count: ImportRow.maxRows)).utf8))
        #expect(whole.rows.count == ImportRow.maxRows && !whole.cut)
        let cut = ImportRow.rows(in: Data(("Title,Artist\n" + String(repeating: "Song,Band\n", count: ImportRow.maxRows * 3)).utf8))
        #expect(cut.rows.count == ImportRow.maxRows && cut.cut)
    }

    @Test func overlongFieldsAreNoName() {
        let long = String(repeating: "a", count: ImportRow.maxField + 1)
        #expect(rows("Title,Artist,Album\n\(long),Band,\nSong,\(long),\nSong,Band,\(long)\nSong,Band,\n") == [ImportRow(title: "Song", artist: "Band")])
    }

    @Test func aSongFileIsSearchedOnlyWithItsLength() {
        #expect(ImportRow.file(title: "Song", artist: "Band", album: "Record", duration: 225) == ImportRow(title: "Song", artist: "Band", album: "Record", duration: 225))
        for duration in [0, -1, 86_400, .infinity, .nan] {
            #expect(ImportRow.file(title: "Song", artist: "Band", album: "", duration: duration) == nil, "\(duration)")
        }
        #expect(ImportRow.file(title: "Song", artist: "", album: "", duration: 225) == nil, "no artist")
        #expect(ImportRow.file(title: "", artist: "Band", album: "", duration: 225) == nil, "no title")
    }
}
