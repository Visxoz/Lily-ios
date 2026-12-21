import Foundation

/// How another site's song and lyrics are known to be the ones YouTube is playing.
enum LyricsMatch {
    /// The title as a lyrics site files it: without credits or upload labels, but keeping a version such as
    /// "(Live)", lest another recording's lyrics be taken.
    static func title(_ title: String) -> String {
        var name = cut(title).kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = name.last, last.isWhitespace || ",-–—".contains(last) { name.removeLast() }
        return name.isEmpty ? title : name
    }

    /// What `title` drops with a bare credit beyond the names, as "Stripped" in "Song ft. X - Stripped", labels aside
    static func creditTail(_ title: String) -> String {
        let tail = cut(title).tail
        return isPackaging(tail[...]) ? "" : key(tail)
    }

    static func artist(_ track: Track) -> String? {
        guard let first = track.artists.first else { return nil }
        let name = withoutTopic(first.name)
        return name.isEmpty ? nil : name
    }

    /// The same name, the same version, a shared artist and within 3 s. Remasters count as the same, as their
    /// words and timing are.
    static func sameSong(_ track: Track, title: String, artist: String, duration: Double?) -> Bool {
        guard let length = track.duration, let duration, abs(Double(length) - duration) <= 3 else { return false }
        return sameName(track, title: title, artist: artist)
    }

    /// The same title to its last bracket and dash, so "Song (Club Mix)" and "Song (Radio Edit)" stay apart though
    /// their version words agree, and a remaster too; a version after a bare credit counts as well
    static func sameTitle(_ title: String, _ other: String) -> Bool {
        let (ours, theirs) = (nameAndSuffix(title), nameAndSuffix(other))
        return ours.name == theirs.name && key(ours.rest) == key(theirs.rest) && creditTail(title) == creditTail(other)
    }

    /// `sameSong` for a song without a length
    static func sameName(_ track: Track, title: String, artist: String) -> Bool {
        guard parts(track.title) == parts(title) else { return false }
        let theirs = Set(credits(artist))
        return track.artists.contains { credits($0.name).contains(where: theirs.contains) }
    }

    /// Every credited artist among the song's, when nothing else matches
    static func allArtists(_ track: Track, artist: String) -> Bool {
        let ours = Set(track.artists.flatMap { credits($0.name) }), theirs = credits(artist)
        return !theirs.isEmpty && theirs.allSatisfy(ours.contains)
    }

    /// The same album name, editions aside
    static func sameAlbum(_ album: String, _ other: String) -> Bool {
        workKey(album) == workKey(other)
    }

    /// Leave off the version so a live take still counts
    static func workKey(_ title: String) -> String {
        nameAndSuffix(title).name
    }

    /// A music video's title without the artist it leads with
    static func songTitle(_ track: Track) -> String {
        guard track.isVideo, let dash = track.title.range(of: " - ") else { return track.title }
        let lead = Set(credits(String(track.title[..<dash.lowerBound])))
        guard !lead.isEmpty, track.artists.contains(where: { credits($0.name).contains(where: lead.contains) }) else { return track.title }
        return String(track.title[dash.upperBound...])
    }

    /// The title without its version, credits or labels, to search other takes by
    static func bareTitle(_ title: String) -> String {
        let bare = split(Self.title(title)).outside.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return bare.isEmpty ? title : bare
    }

    /// Every version word anywhere in the title, as `title` drops what follows a bare credit
    static func versions(_ title: String) -> Set<Substring> {
        Set(words(title).filter(versionWords.contains))
    }

    /// Editions a playlist keeps apart though their lyrics match
    static func sameEdition(_ title: String, _ other: String) -> Bool {
        parts(title, versions: editionWords).versions == parts(other, versions: editionWords).versions
    }

    /// Both sides' words, well past the wordiest song, as comparing takes memory by their square and anyone can post lyrics
    static let maxTokens = 6_000

    /// Pre-tokenised reference lyrics, reused across multiple donor checks
    struct Prepared {
        let tokens: [Token]
        let isSynced: Bool
    }

    static func prepare(_ reference: Lyrics) -> Prepared {
        Prepared(tokens: tokens(reference), isSynced: reference.isSynced)
    }

    /// Whether the candidate has mostly the reference's words in their order and, when both are timed, starts
    /// its lines with the reference's, as a live take has the words but not the timing
    static func agrees(_ reference: Lyrics, _ candidate: Lyrics) -> Bool {
        agrees(prepare(reference), candidate)
    }

    static func agrees(_ reference: Prepared, _ candidate: Lyrics) -> Bool {
        let ours = reference.tokens
        guard !ours.isEmpty else { return false }
        let theirs = tokens(candidate)
        guard ours.count + theirs.count <= maxTokens else { return false }
        let needed = 0.6 * Double(ours.count)
        // Intern words to ints while counting overlaps so Myers diff compares ints instead of graphemes
        var interned: [Substring: (id: Int, count: Int)] = [:]
        interned.reserveCapacity(theirs.count)
        var theirIDs: [Int] = []
        theirIDs.reserveCapacity(theirs.count)
        var nextID = 0
        for token in theirs {
            if let index = interned.index(forKey: token.text) {
                interned.values[index].count += 1
                theirIDs.append(interned.values[index].id)
            } else {
                let id = nextID
                nextID += 1
                interned[token.text] = (id, 1)
                theirIDs.append(id)
            }
        }
        var ourIDs: [Int] = []
        ourIDs.reserveCapacity(ours.count)
        var shared = 0
        for token in ours {
            if let index = interned.index(forKey: token.text) {
                ourIDs.append(interned.values[index].id)
                if interned.values[index].count > 0 {
                    interned.values[index].count -= 1
                    shared += 1
                }
            } else {
                // Absent from theirs, so negative IDs can never match any entry in theirIDs
                ourIDs.append(-1)
            }
        }
        guard Double(shared) >= needed else { return false }
        let difference = theirIDs.difference(from: ourIDs)
        guard Double(ours.count - difference.removals.count) >= needed else { return false }
        guard reference.isSynced, candidate.isSynced else { return true }
        var removed = [Bool](repeating: false, count: ours.count), inserted = [Bool](repeating: false, count: theirs.count)
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed[offset] = true
            case .insert(let offset, _, _): inserted[offset] = true
            }
        }
        // How much later the candidate starts each line that both start with the same word.
        var gaps: [Double] = []
        var i = 0, j = 0
        while i < ours.count, j < theirs.count {
            if removed[i] {
                i += 1
            } else if inserted[j] {
                j += 1
            } else {
                if let ourStart = ours[i].start, let theirStart = theirs[j].start { gaps.append(theirStart - ourStart) }
                i += 1; j += 1
            }
        }
        guard !gaps.isEmpty else { return true }
        gaps.sort()
        let middle = gaps.count / 2
        let median = gaps.count.isMultiple(of: 2) ? (gaps[middle - 1] + gaps[middle]) / 2 : gaps[middle]
        return abs(median) <= 1.5
    }

    // MARK: - Titles

    private static let bareCredits: Set<String> = ["feat", "feat.", "ft", "ft.", "featuring"]
    private static let packaging: Set<Substring> = [
        "", "video", "audio", "lyric", "lyrics", "lyricvideo", "lyricsvideo", "visualiser", "visualizer", "mv", "hd", "hq",
        "4k", "fullsong",
    ]
    private static let versionWords: Set<Substring> = [
        "live", "remix", "mix", "acoustic", "sped", "slowed", "nightcore", "instrumental", "karaoke", "demo", "edit",
        "extended", "drumless", "reprise", "unplugged", "version", "cover", "orchestral", "rework",
    ]
    private static let editionWords: Set<Substring> = [
        "8d", "clean", "acapella", "acappella", "capella", "cappella", "recorded", "dub",
    ]

    /// Calls `body` with each stretch outside brackets and each bracketed group, brackets included, in order.
    private static func scan(_ text: Substring, _ body: (Substring, _ bracketed: Bool) -> Void) {
        var rest = text
        while let open = rest.firstIndex(where: { $0 == "(" || $0 == "[" }),
              let close = rest[open...].dropFirst().firstIndex(where: { $0 == ")" || $0 == "]" }) {
            body(rest[..<open], false)
            body(rest[open...close], true)
            rest = rest[rest.index(after: close)...]
        }
        body(rest, false)
    }

    /// The title without credits or labels, and what a bare credit cut after a spaced separator or a bracket.
    private static func cut(_ title: String) -> (kept: String, tail: String) {
        var kept = "", tail = "", credited = false
        scan(title[...]) { part, bracketed in
            if bracketed {
                if !(isCredit(part) || isPackaging(part)) { kept += part }
            } else if credited {
                tail += part
            } else {
                // A bare credit runs to the next bracket. The title's first word is a name, as in "Ft. Lauderdale".
                let words = part.split(whereSeparator: \.isWhitespace)
                let credit = words.dropFirst(kept.allSatisfy(\.isWhitespace) ? 1 : 0)
                    .firstIndex { bareCredits.contains($0.lowercased()) }
                kept += credit.map { part[..<words[$0].startIndex] } ?? part
                guard let credit else { return }
                credited = true
                // A lone dash, bar or slash ends the names, unlike the hyphen in "Jay-Z".
                if let dash = words[credit...].first(where: { $0.allSatisfy { "-–—|/".contains($0) } }) { tail += part[dash.startIndex...] }
            }
        }
        return (kept, tail)
    }

    /// "(feat. X)", "[ft. X]" or "(with X)".
    private static func isCredit(_ group: Substring) -> Bool {
        let first = group.dropFirst().drop(while: \.isWhitespace).prefix(while: \.isLetter).lowercased()
        return first == "with" || bareCredits.contains(first)
    }

    /// "(Official Music Video)", "[Lyrics]" and the like.
    private static func isPackaging(_ group: Substring) -> Bool {
        var label = key(group)[...]
        for prefix in ["official", "music"] where label.hasPrefix(prefix) { label = label.dropFirst(prefix.count) }
        return packaging.contains(label)
    }

    /// The name outside brackets and before any " - " suffix, and the version words in the rest.
    private static func parts(_ title: String, versions kinds: Set<Substring> = versionWords) -> (name: String, versions: Set<Substring>) {
        let (name, rest) = nameAndSuffix(title)
        return (name, Set(words(rest).filter(kinds.contains)))
    }

    private static func nameAndSuffix(_ title: String) -> (name: String, rest: String) {
        let kept = Self.title(title)
        let (outside, rest) = split(kept)
        var name = key(outside)
        // A title of symbols keeps them, lest "✨" and "🪐" both have no name and pass as one.
        if name.isEmpty { name = folded(outside).filter { !$0.isWhitespace } }
        if name.isEmpty { name = key(kept) }
        return (name, rest)
    }

    /// The part outside brackets and before any spaced dash, and the rest
    private static func split(_ kept: String) -> (outside: String, rest: String) {
        var outside = "", rest = ""
        scan(kept[...]) { part, bracketed in
            if bracketed { outside += " "; rest += part } else { outside += part }
        }
        if let dash = outside.range(of: " - ") {
            rest += outside[dash.upperBound...]
            outside.removeSubrange(dash.lowerBound...)
        }
        return (outside, rest)
    }

    // MARK: - Artists

    private static func withoutTopic(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespaces)
        return name.hasSuffix(" - Topic") ? String(name.dropLast(8)) : name
    }

    /// Each name a credit joins, as "A feat. B & C" is A, B and C, and "BTS (防弹少年团)、Halsey" is all three.
    private static func credits(_ credit: String) -> [String] {
        var credit = folded(withoutTopic(credit))
        if credit.contains(" ") {
            for separator in [" and ", " x ", " with ", " feat. ", " feat ", " ft. ", " ft ", " featuring "] {
                credit = credit.replacingOccurrences(of: separator, with: ",")
            }
        }
        return credit.split { ",&;/、()".contains($0) }.map { String($0.filter { $0.isLetter || $0.isNumber }) }.filter { !$0.isEmpty }
    }

    // MARK: - Words

    /// One word, or one character of the scripts written without spaces, and the line's start on a line's first.
    struct Token {
        var text: Substring
        var start: Double?
    }

    private static func tokens(_ lyrics: Lyrics) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(lyrics.lines.count * 6)
        for (line, text) in lyrics.lines.enumerated() {
            let first = tokens.count
            // Background vocals in sung order, as YouTube's lines hold them
            let behind = lyrics.hasBackground ? lyrics.background[line] : ""
            let opens = firstStart(lyrics.backgroundWords, line) < firstStart(lyrics.words, line)
            for word in words(behind.isEmpty ? text : opens ? behind + " " + text : text + " " + behind) {
                // Every CJK and Hangul scalar starts at U+1100 (UTF-8 0xE1), so lower bytes never stand alone
                if word.utf8.allSatisfy({ $0 < 0xE1 }) {
                    tokens.append(Token(text: word))
                    continue
                }
                var rest = word
                while let alone = rest.firstIndex(where: standsAlone) {
                    let next = rest.index(after: alone)
                    if alone > rest.startIndex { tokens.append(Token(text: rest[..<alone])) }
                    tokens.append(Token(text: rest[alone..<next]))
                    rest = rest[next...]
                }
                if !rest.isEmpty { tokens.append(Token(text: rest)) }
            }
            if lyrics.isSynced, first < tokens.count { tokens[first].start = lyrics.starts[line] }
        }
        return tokens
    }

    /// Infinite for a line without words
    private static func firstStart(_ words: [[Lyrics.Word]], _ line: Int) -> Double {
        words.indices.contains(line) ? words[line].first?.start ?? .infinity : .infinity
    }

    /// Han, kana and hangul.
    private static func standsAlone(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x1100..<0x1200).contains(scalar) || (0x2E80..<0xA000).contains(scalar) || (0xAC00..<0xD7B0).contains(scalar)
            || (0xF900..<0xFB00).contains(scalar) || scalar >= 0x20000
    }

    private static let hantToHans = StringTransform("Hant-Hans")

    /// Lower case, without accents, with full-width forms made plain and Chinese in Simplified characters, as
    /// "ROSÉ" is "rose" and 周杰倫 is 周杰伦.
    static func folded(_ text: some StringProtocol) -> String {
        var hasUpper = false
        var isASCII = true
        for byte in text.utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if byte >= 65 && byte <= 90 { hasUpper = true }
        }
        if isASCII {
            guard hasUpper else { return String(text) }
            return String(unsafeUninitializedCapacity: text.utf8.count) { buffer in
                var i = 0
                for byte in text.utf8 {
                    buffer[i] = (byte >= 65 && byte <= 90) ? (byte | 0x20) : byte
                    i += 1
                }
                return i
            }
        }
        return simplified(text.folded)
    }

    /// Traditional Chinese characters in their Simplified forms, which the Chinese sites file names under.
    static func simplified(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x3400..<0xA000).contains($0.value) || $0.value >= 0x20000 }) else { return text }
        return text.applyingTransform(hantToHans, reverse: false) ?? text
    }

    private static func words(_ text: some StringProtocol) -> [Substring] {
        folded(text).split { !$0.isLetter && !$0.isNumber }
    }

    private static func key(_ text: some StringProtocol) -> String {
        folded(text).filter { $0.isLetter || $0.isNumber }
    }
}
