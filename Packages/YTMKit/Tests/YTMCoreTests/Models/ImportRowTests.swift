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
        #expect(rows("Title,Artist,Duration (ms)\nA,B,inf\nC,D,1e30\nE,F,nan\n").map(\.duration) == [nil, nil, nil])
        #expect(rows("Title,Artist,Length\nA,B,999999999999999999:00\n").map(\.duration) == [nil])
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

    @Test func exportsReadBackAsTheSameSongs() {
        let tracks = [
            Track(
                id: "dQw4w9WgXcQ", title: "Never, \"Gonna\"\nGive", artists: [ArtistRef(id: nil, name: "Rick"), ArtistRef(id: nil, name: "Astley")],
                album: AlbumRef(id: "MPREb_x", name: "Whenever"), duration: 3725
            ),
            Track(
                id: "-CmadmM5cOk", title: "=HYPERLINK(\"x\")", artists: [ArtistRef(id: nil, name: "-minus")],
                album: AlbumRef(id: "MPREb_y", name: "@at"), duration: 60
            ),
            Track(id: "lmnopqrstuv", title: "'=quoted", artists: [ArtistRef(id: nil, name: "'Til Tuesday")]),
            // A joiner makes one Character with the quote before it
            Track(id: "zyxwvutsrqp", title: "\"a\"\u{200C}b, c", artists: [ArtistRef(id: nil, name: "Band")]),
            Track(id: "abcdefghijk", title: "No length", artists: [ArtistRef(id: nil, name: "Band")]),
        ]
        let data = PlaylistExport.csv.data(of: tracks)
        #expect(String(decoding: data, as: UTF8.self).contains(#""-CmadmM5cOk","'=HYPERLINK(""x"")","'-minus","'@at","1:00""#), "names defused, IDs as they are")
        #expect(PlaylistExport.defused("\r\nx") == "'\r\nx" && PlaylistExport.defused("Plain") == "Plain")
        let csv = ImportRow.rows(in: data).rows
        #expect(csv == tracks.map {
            ImportRow(title: $0.title, artist: $0.artistNames, album: $0.album?.name ?? "", duration: $0.duration.map(Double.init), videoId: $0.id)
        })
        let m3u = ImportRow.lines(in: PlaylistExport.m3u8.data(of: tracks), m3u: true).rows
        #expect(m3u.map(\.videoId) == tracks.map(\.id), "IDs match exactly")
        #expect(m3u.first?.duration == 3725)
        #expect(m3u.last == ImportRow(title: "No length", artist: "Band", videoId: "abcdefghijk"))
    }

    @Test func m3uEntriesByNamePathOrLink() {
        let file = """
            #EXTM3U
            #EXTINF:225 tvg-id="x",Band - Song
            C:\\Music\\Whatever.mp3
            Music/Other Band - Other Song.flac
            https://youtu.be/dQw4w9WgXcQ
            https://example.com/watch?v=dQw4w9WgXcQ
            #EXTINF:-1,Untitled
            song.mp3
            #EXTINF:225,
            Music/Blank Band - Blank Song.mp3
            #EXTINF:225
            Music/Bare Band - Bare Song.mp3
            """
        #expect(ImportRow.lines(in: Data(file.utf8), m3u: true).rows == [
            ImportRow(title: "Song", artist: "Band", duration: 225),
            ImportRow(title: "Other Song", artist: "Other Band"),
            ImportRow(title: "", artist: "", videoId: "dQw4w9WgXcQ"),
            ImportRow(title: "Blank Song", artist: "Blank Band", duration: 225),
            ImportRow(title: "Bare Song", artist: "Bare Band", duration: 225),
        ])
    }

    @Test func plainTextIsOneArtistAndTitleALine() {
        let text = ImportRow.lines(in: Data("\u{FEFF}Band - Song - Live\r\n\nJust a title\n# Hash - Tag\n".utf8), m3u: false).rows
        #expect(text == [ImportRow(title: "Song - Live", artist: "Band"), ImportRow(title: "Tag", artist: "# Hash")])
        let western = Data("Caf".utf8) + [0xE9] + Data(" - Se".utf8) + [0xF1] + Data("or".utf8)
        #expect(ImportRow.lines(in: western, m3u: false).rows == [ImportRow(title: "Señor", artist: "Café")])
    }

    @Test func aSongFileIsSearchedOnlyWithItsLength() {
        #expect(ImportRow.file(title: "Song", artist: "Band", album: "Record", duration: 225) == ImportRow(title: "Song", artist: "Band", album: "Record", duration: 225))
        for duration in [0, -1, 86_400, .infinity, .nan] {
            #expect(ImportRow.file(title: "Song", artist: "Band", album: "", duration: duration) == nil, "\(duration)")
        }
        #expect(ImportRow.file(title: "Song", artist: "", album: "", duration: 225) == nil, "no artist")
        #expect(ImportRow.file(title: "", artist: "Band", album: "", duration: 225) == nil, "no title")
    }

    @Test func semicolonExportsAreRead() {
        #expect(rows("Title;Artist;Duration\r\n\"Song, Live\";Band;3:45\r\n") == [ImportRow(title: "Song, Live", artist: "Band", duration: 225)])
    }
}
