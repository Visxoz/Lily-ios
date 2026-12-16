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

@Test func typingEditingAndSwitchingScriptsMatchAnIndependentScan() async throws {
    let search = RowSearch()
    let cards = ["東京 Love", "Zemfira", "ＡＢＢＡ", "Rain", "Ado", "Apple", "🎤"].map {
        Card(kind: .album, id: $0, title: $0, subtitle: "New")
    }
    let songs = ["Abba", "Ado", "Shadow", "愛", "love", "Zemfira", "👩‍🎤"].map { Track(id: $0, title: $0) }
    let queries = try [
        "a", "ab", "abb", "ＡＢＢＡ", "abba new", "A", "ad", "ado", "アド", "あ", "愛", "no match",
        "no matches", "no", "love", "東京 love", "🎤", "Земфира", "zem", "zem", "a",
    ].map { try #require(RowQuery($0)) }
    for list in [songs, Array(songs.reversed()), Array(songs.dropFirst(2)), []] {
        let sections: [Section] = [
            .tracks(.init(title: "", tracks: list, mode: .section)),
            .cards(.init(title: "", cards: cards, layout: .grid)),
        ]
        let keys = [list.map { RowQuery.key("\($0.title)\n\n") }, cards.map { RowQuery.key("\($0.title)\nNew") }]
        for query in queries {
            let found = try #require(await search.matches(query, in: sections))
            for i in sections.indices {
                #expect(found.rows(i, in: sections) == keys[i].indices.filter { query.matches(keys[i][$0]) })
            }
        }
    }
}

@Test func cancelledSearchDoesNotReplaceThePreviousIndex() async throws {
    let search = RowSearch()
    let sections: [Section] = [.tracks(.init(title: "", tracks: [Track(id: "id", title: "Title")], mode: .section))]
    let query = try #require(RowQuery("title"))
    _ = await search.matches(query, in: sections)
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await search.matches(query, in: [])
    }
    #expect(await cancelled.value == nil)
    #expect(await search.matches(query, in: sections)?.rows(0, in: sections) == [0])
}
