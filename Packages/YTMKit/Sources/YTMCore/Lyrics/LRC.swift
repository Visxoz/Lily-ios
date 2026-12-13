import Foundation

/// Line-synced LRC, sung word by word where enhanced `<mm:ss.xx>` stamps time a line's words.
enum LRC {
    static func lyrics(_ text: String, source: String) -> Lyrics? {
        var timed: [(start: Double, line: String, words: [Lyrics.Word])] = []
        var offset = 0.0
        let body = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        for line in body.split(whereSeparator: \.isNewline) {
            var rest = line
            var starts: [Double] = []
            // `[00:12.00][01:30.00]chorus` is one line sung at each stamp.
            while rest.first == "[", let close = rest.firstIndex(of: "]"), let start = seconds(rest.dropFirst()[..<close]) {
                starts.append(start)
                rest = rest[rest.index(after: close)...].drop(while: \.isWhitespace)
            }
            guard !starts.isEmpty else {
                // Milliseconds; a positive offset shows the lines sooner.
                if line.hasPrefix("[offset:"),
                   let ms = Int(line.dropFirst(8).prefix(while: { $0 != "]" }).trimmingCharacters(in: .whitespaces)) {
                    offset = Double(ms) / 1000
                }
                continue
            }
            let (plain, stamped) = unstamped(rest, lineStart: starts[0])
            // A bare stamp is a pause, which YouTube Music shows as a note.
            let shown = plain.isEmpty ? "♪" : plain
            // Word stamps are the song's own times, so they can't fit a line sung at several.
            let words = starts.count == 1 ? stamped : []
            timed += starts.map { (start: $0, line: shown, words: words) }
        }
        guard !timed.isEmpty else { return nil }
        // Stable (SE-0372), so lines sharing a start keep the file's order.
        timed.sort { $0.start < $1.start }
        let shift = { (at: Double) in max(0, at - offset) }
        var lyrics = Lyrics(lines: timed.map { $0.line }, starts: timed.map { shift($0.start) }, source: source)
        guard timed.contains(where: { !$0.words.isEmpty }) else { return lyrics }
        lyrics.words = timed.map { $0.words.map { Lyrics.Word(text: $0.text, start: shift($0.start), end: shift($0.end)) } }
        // A last word with no closing stamp is sung until its line ends.
        for i in lyrics.words.indices {
            if let last = lyrics.words[i].indices.last, lyrics.words[i][last].end <= lyrics.words[i][last].start {
                lyrics.words[i][last].end = max(lyrics.lineEnd(i), lyrics.words[i][last].start)
            }
        }
        return lyrics
    }

    /// `mm:ss`, `mm:ss.xx`, `mm:ss.xxx` or `mm:ss:xx`. Read as one decimal so `13.13` equals the literal;
    /// the three-digit cap rules out overflow.
    private static func seconds(_ stamp: Substring) -> Double? {
        let parts = stamp.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "." }
        guard parts.count == 2 || parts.count == 3,
              parts.allSatisfy({ part in (1...3).contains(part.count) && part.allSatisfy { "0123456789".contains($0) } }),
              let minutes = Int(parts[0]), let whole = Int(parts[1])
        else { return nil }
        return Double("\(minutes * 60 + whole).\(parts.count == 3 ? parts[2] : "0")")
    }

    /// The line less its word stamps, and its words, each sung from its stamp to the next; backwards stamps time none.
    private static func unstamped(_ body: Substring, lineStart: Double) -> (text: String, words: [Lyrics.Word]) {
        var text = ""
        var rest = body
        // Each stamp's UTF-8 offset in the text, and its time.
        var stamps: [(at: Int, time: Double)] = []
        while let open = rest.firstIndex(of: "<") {
            let after = rest.index(after: open)
            // A stamp is at most 11 characters, so a stray `<` never scans the rest of the line.
            if let close = rest[after...].prefix(12).firstIndex(of: ">"), let time = seconds(rest[after..<close]) {
                text += rest[..<open]
                stamps.append((text.utf8.count, time))
                rest = rest[rest.index(after: close)...]
                // `Alpha <00:01.40> beta` keeps one space between the words.
                if text.last?.isWhitespace ?? true { rest = rest.drop(while: \.isWhitespace) }
            } else {
                text += rest[..<after]
                rest = rest[after...]
            }
        }
        text = (text + rest).trimmingCharacters(in: .whitespaces)
        // Text before the first stamp is sung from the line's start.
        if let first = stamps.first, first.at > 0 { stamps.insert((0, lineStart), at: 0) }
        // One stamp can only time a zero-length word, so skip the copy for plain lines.
        guard stamps.count > 1, zip(stamps, stamps.dropFirst()).allSatisfy({ $0.time <= $1.time }) else { return (text, []) }
        let bytes = Array(text.utf8)
        var words: [Lyrics.Word] = []
        for (i, stamp) in stamps.enumerated() {
            let next = i + 1 < stamps.count ? stamps[i + 1] : (at: bytes.count, time: stamp.time)
            let end = min(next.at, bytes.count)
            // An end stamp, or one straight after another, times no text of its own.
            if stamp.at < end {
                words.append(Lyrics.Word(text: String(decoding: bytes[stamp.at..<end], as: UTF8.self), start: stamp.time, end: next.time))
            }
        }
        // A lone stamp at the start times no word, so the line isn't taken for word-synced.
        return (text, words.allSatisfy { $0.end <= $0.start } ? [] : words)
    }
}

extension Lyrics {
    /// Saved in English, the panel translates it
    public static let fromFile = "From your file"

    /// The lyrics tags of a file, the first timed one, else the first as it is, nil without any
    public init?(embedded texts: [String]) {
        if let timed = texts.lazy.compactMap({ LRC.lyrics($0, source: Self.fromFile) }).first {
            self = timed
        } else if let plain = texts.first {
            self.init(lines: Self.lines(plain), source: Self.fromFile)
        } else {
            return nil
        }
    }
}
