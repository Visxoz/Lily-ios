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
            for start in starts { timed.append((start: start, line: shown, words: words)) }
        }
        guard !timed.isEmpty else { return nil }
        // Stable (SE-0372), so lines sharing a start keep the file's order.
        timed.sort { $0.start < $1.start }
        let shift = { (at: Double) in max(0, at - offset) }
        var lyrics = Lyrics(lines: timed.map { $0.line }, starts: timed.map { shift($0.start) }, source: source)
        guard timed.contains(where: { !$0.words.isEmpty }) else { return lyrics }
        lyrics.words = offset == 0
            ? timed.map(\.words)
            : timed.map { $0.words.map { Lyrics.Word(text: $0.text, start: shift($0.start), end: shift($0.end)) } }
        // A last word with no closing stamp is sung until its line ends.
        for i in lyrics.words.indices {
            if let last = lyrics.words[i].indices.last, lyrics.words[i][last].end <= lyrics.words[i][last].start {
                lyrics.words[i][last].end = max(lyrics.lineEnd(i), lyrics.words[i][last].start)
            }
        }
        return lyrics
    }

    /// `mm:ss`, `mm:ss.xx`, `mm:ss.xxx` or `mm:ss:xx`, divided as integers so `13.13` matches the literal bit for bit
    private static func seconds(_ stamp: Substring) -> Double? {
        let utf8 = stamp.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex

        func digits() -> (value: Int, count: Int)? {
            var value = 0
            var count = 0
            while i < end {
                let byte = utf8[i]
                if byte >= 48 && byte <= 57 {
                    guard count < 3 else { return nil }
                    value = value * 10 + Int(byte - 48)
                    count += 1
                    utf8.formIndex(after: &i)
                } else {
                    break
                }
            }
            return count > 0 ? (value, count) : nil
        }

        func separator() -> Bool {
            guard i < end else { return false }
            let byte = utf8[i]
            guard byte == UInt8(ascii: ":") || byte == UInt8(ascii: ".") else { return false }
            utf8.formIndex(after: &i)
            return true
        }

        guard let minutes = digits(), separator(), let whole = digits() else { return nil }
        let total = minutes.value * 60 + whole.value
        if i == end { return Double(total) }
        guard separator(), let frac = digits(), i == end else { return nil }
        let scale = switch frac.count {
        case 1: 10
        case 2: 100
        default: 1000
        }
        return Double(total * scale + frac.value) / Double(scale)
    }

    /// The line less its word stamps, and its words, each sung from its stamp to the next, backwards stamps time none
    private static func unstamped(_ body: Substring, lineStart: Double) -> (text: String, words: [Lyrics.Word]) {
        guard body.utf8.contains(UInt8(ascii: "<")) else {
            return (String(trimmed(body)), [])
        }
        var text = ""
        text.reserveCapacity(body.utf8.count)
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
        text += rest
        while let last = text.last, last.isWhitespace { text.removeLast() }
        if text.first?.isWhitespace == true {
            let trimmed = text.drop(while: \.isWhitespace)
            let dropped = text.utf8.count - trimmed.utf8.count
            text = String(trimmed)
            for i in stamps.indices { stamps[i].at = max(0, stamps[i].at - dropped) }
        }
        // Text before the first stamp is sung from the line's start.
        if let first = stamps.first, first.at > 0 { stamps.insert((0, lineStart), at: 0) }
        // One stamp can only time a zero-length word, so skip the copy for plain lines.
        guard stamps.count > 1, zip(stamps, stamps.dropFirst()).allSatisfy({ $0.time <= $1.time }) else { return (text, []) }
        let utf8 = text.utf8
        let byteCount = utf8.count
        var cursor = utf8.startIndex
        var offset = 0
        var words: [Lyrics.Word] = []
        words.reserveCapacity(stamps.count)
        for (i, stamp) in stamps.enumerated() {
            let next = i + 1 < stamps.count ? stamps[i + 1] : (at: byteCount, time: stamp.time)
            let start = min(stamp.at, byteCount)
            let end = min(next.at, byteCount)
            // An end stamp, or one straight after another, times no text of its own.
            if start < end {
                if start > offset {
                    utf8.formIndex(&cursor, offsetBy: start - offset)
                    offset = start
                }
                let startIndex = cursor
                utf8.formIndex(&cursor, offsetBy: end - offset)
                offset = end
                words.append(Lyrics.Word(text: String(text[startIndex..<cursor]), start: stamp.time, end: next.time))
            }
        }
        // A lone stamp at the start times no word, so the line isn't taken for word-synced.
        return (text, words.allSatisfy { $0.end <= $0.start } ? [] : words)
    }

    private static func trimmed(_ text: Substring) -> Substring {
        var slice = text.drop(while: \.isWhitespace)
        while let last = slice.last, last.isWhitespace { slice = slice.dropLast() }
        return slice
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
