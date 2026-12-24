import Testing
@testable import YTMCore

/// What `findSongs` searched and reported per row
private actor Searches {
    var asked: [String] = []
    var told: [ImportRow: [SongMatch]] = [:]
    var failures = 0

    func ask(_ query: String) { asked.append(query) }

    func tell(_ rows: [ImportRow], _ match: SongMatch) {
        if match == .failed { failures += 1 }
        for row in rows { told[row, default: []].append(match) }
    }
}

@Suite struct PlaylistImportTests {
    private func song(_ id: String, _ title: String, _ artists: String..., album: String? = nil, video: Bool = false) -> Track {
        Track(
            id: id, title: title, artists: artists.map { ArtistRef(id: nil, name: $0) }, album: album.map { AlbumRef(id: "MPREb", name: $0) },
            duration: 369, isVideo: video
        )
    }

    private var found: [Track] {
        [
            song("video000001", "Get Lucky", "Daft Punk", video: true),
            song("remix000001", "Get Lucky (Remix)", "Daft Punk"),
            song("other000001", "Get Lucky", "Someone Else"),
            song("song0000001", "Get Lucky (feat. Pharrell Williams)", "Daft Punk", "Pharrell Williams", album: "Random Access Memories"),
        ]
    }

    @Test func takesTheSameSongByTheSameArtists() {
        #expect(ImportRow(title: "Get Lucky", artist: "Pharrell Williams, Daft Punk").song(among: found)?.id == "song0000001")
        #expect(ImportRow(title: "Get Lucky", artist: "Daft Punk", duration: 369.6).song(among: found)?.id == "song0000001")
        let album = ImportRow(title: "Get Lucky", artist: "Daft Punk, Nile Rodgers", album: "Random Access Memories (Deluxe)")
        #expect(album.song(among: found)?.id == "song0000001", "the album's edition aside, though not every artist is credited")
    }

    @Test func neverGuesses() {
        #expect(ImportRow(title: "Get Lucky", artist: "Daft Punk", duration: 380).song(among: found) == nil, "another length")
        #expect(ImportRow(title: "Get Lucky - Live", artist: "Daft Punk").song(among: found) == nil, "another version")
        #expect(ImportRow(title: "Get Lucky", artist: "Nobody").song(among: found) == nil, "another artist")
    }

    @Test func withoutALengthMoreMustAgree() {
        let row = ImportRow(title: "Dog Days", artist: "Florence and the Machine", album: "Lungs")
        let florence = [song("florence001", "Dog Days", "Florence", album: "Other")]
        #expect(row.song(among: florence) == nil, "neither the album nor every artist")
        #expect(ImportRow(title: "Dog Days", artist: "Florence and the Machine").song(among: florence) == nil, "not every artist")
        #expect(row.song(among: [song("lungs000001", "Dog Days", "Florence", album: "Lungs")])?.id == "lungs000001", "the album")
        let single = [song("single00001", "Dog Days", "Florence and the Machine", album: "Dog Days Are Over")]
        #expect(row.song(among: single)?.id == "single00001", "every artist, where Spotify names another album")
    }

    @Test func editionsAndRecordingsAreTold() {
        let original = [song("original001", "Song", "Band")]
        #expect(ImportRow(title: "Song (8D Audio)", artist: "Band", duration: 369).song(among: original) == nil)
        #expect(ImportRow(title: "Song [Clean]", artist: "Band", duration: 369).song(among: original) == nil)
        #expect(ImportRow(title: "Song (A Cappella)", artist: "Band", duration: 369).song(among: original) == nil)
        #expect(ImportRow(title: "Song (Re-Recorded)", artist: "Band", duration: 369).song(among: original) == nil)
        #expect(ImportRow(title: "Song - Dub", artist: "Band", duration: 369).song(among: original) == nil)
        #expect(ImportRow(title: "Song (8D Audio)", artist: "Band", duration: 369).song(among: [song("eightd00001", "Song [8D]", "Band")]) != nil)
    }

    @Test func searchesATitleAndArtistOnceMatchingEachRowsOwnAlbum() async {
        let searches = Searches()
        let lungs = ImportRow(title: "Dog Days", artist: "Florence and the Machine", album: "Lungs")
        let other = ImportRow(title: "Dog Days", artist: "Florence and the Machine", album: "Other")
        let tracks = [song("lungs000001", "Dog Days", "Florence", album: "Lungs")]
        await YTMusic.findSongs(for: [lungs, other, lungs], found: { await searches.tell($0, $1) }) { query in
            await searches.ask(query)
            return tracks
        }
        #expect(await searches.asked == ["Dog Days Florence and the Machine"])
        #expect(await searches.told == [lungs: [.song(tracks[0])], other: [SongMatch.none]], "each distinct row told once")
    }

    @Test func searchesUnderWayAreToldBeforeTheRestFailUnasked() async {
        let searches = Searches()
        let rows = (0..<10).map { ImportRow(title: "Song \($0)", artist: "Band") }
        let tracks = [song("slow0000001", "Song 0", "Band")]
        await YTMusic.findSongs(for: rows, found: { await searches.tell($0, $1) }) { query in
            await searches.ask(query)
            guard query == "Song 0 Band" else { return nil }
            // Answers only once the run has stopped
            while await searches.failures < 5 { await Task.yield() }
            return tracks
        }
        #expect(await searches.asked.count == 7, "three at once, so two were under way at the fifth failure in a row")
        let told = await searches.told
        #expect(told[rows[0]] == [.song(tracks[0])], "the slow search still told")
        #expect(rows.dropFirst().allSatisfy { told[$0] == [.failed] })
    }
}
