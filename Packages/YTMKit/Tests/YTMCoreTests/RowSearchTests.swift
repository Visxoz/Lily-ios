import Testing
@testable import YTMCore

@Test func rowQueryIgnoresCaseAccentsWidthChineseFormAndScript() throws {
    func finds(_ query: String, in text: String) throws -> Bool {
        try #require(RowQuery(query)).matches(RowQuery.key(text))
    }
    #expect(try finds("beyonce", in: "BEYONCÉ"))
    #expect(try finds("abc", in: "ＡＢＣ"), "full width")
    #expect(try finds("周杰倫", in: "周杰伦"), "Traditional finds Simplified")
    #expect(try finds("zemfira", in: "Земфира"), "a row read in Latin")
    #expect(try finds("Земфира", in: "Zemfira"), "a search read in Latin")
    #expect(try finds("ado", in: "アド"))
    #expect(try finds("アド", in: "Usseewa\nAdo"), "a search read in Latin, at the start of a word")
    #expect(try finds("Земф", in: "Zemfira"))
    #expect(try finds("愛", in: "Ai Higuchi"))
    #expect(try !finds("あ", in: "Rain"), "one kana read as \"a\" finds nothing mid-word")
    #expect(try !finds("愛", in: "Rain"))
    #expect(try !finds("愛", in: "Daisy"))
    #expect(try !finds("アド", in: "Shadow"))
    #expect(try finds("night drive", in: "Drive\nPond\nNight Songs"), "each word, anywhere in the row")
    #expect(try !finds("night drive", in: "Drive\nPond\nDay Songs"))
    #expect(RowQuery("  ") == nil)
}

@Test func rowQueryMatchesWholeCharactersAndOnlyStartsLatinReadingsAtWords() throws {
    func finds(_ query: String, in text: String) throws -> Bool {
        try #require(RowQuery(query)).matches(RowQuery.key(text))
    }
    // Mid-word so the Latin reading alone can't match
    #expect(try finds("음", in: "x\u{110B}\u{1173}\u{11B7}"))
    #expect(try finds("\u{110B}\u{1173}\u{11B7}", in: "x음"))
    #expect(try !finds("👩", in: "👩‍🎤"))
    #expect(try !finds("🎤", in: "👩‍🎤"))
    #expect(try finds("🎤", in: "👩‍🎤 🎤"))
    #expect(try !finds("アド", in: "7ado 春ado"))
    #expect(try finds("アド", in: "7ado 🎧ado"))
    #expect(try finds("東京 love", in: "First Love\n東京"))
    #expect(try !finds("東京 love", in: "東京"))
}

@Test func rowSearchMatchesSongsByAlbumAndKeepsRowsThroughABatch() async throws {
    let first = Track(id: "a", title: "Intro", artists: [ArtistRef(id: nil, name: "Pond")], album: AlbumRef(id: "x", name: "Glass"))
    let other = Track(id: "b", title: "Outro", artists: [ArtistRef(id: nil, name: "Lake")])
    let later = Track(id: "c", title: "Glass", artists: [ArtistRef(id: nil, name: "Lake")])
    let before: [Section] = [.tracks(TrackSection(title: "", tracks: [first, other], mode: .section))]
    let after: [Section] = [.tracks(TrackSection(title: "", tracks: [first, other, later], mode: .section))]
    let query = try #require(RowQuery("glass"))
    let search = RowSearch()

    let found = try #require(await search.matches(query, in: before))
    #expect(found.rows(0, in: before) == [0], "by album")
    #expect(found.rows(0, in: after) == [0], "a further batch keeps the rows found")
    #expect(found.rows(0, in: [.tracks(TrackSection(title: "", tracks: [other], mode: .section))]).isEmpty, "a row taken out goes")
    #expect(!found.foundNone(in: after), "nothing claimed of rows not yet searched")

    let again = try #require(await search.matches(query, in: after))
    #expect(again.rows(0, in: after) == [0, 2])
    let none = try #require(RowQuery("zzz"))
    let missed = try #require(await search.matches(none, in: after))
    #expect(missed.foundNone(in: after))
}
