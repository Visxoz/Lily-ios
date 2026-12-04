import Foundation

/// The BotGuard challenge a YouTube page carries inline, with the page's ytcfg, as GenerateIT checks the attestation
/// against its EVENT_ID
struct BotGuardChallenge: Sendable, Equatable {
    /// The page's first `ytcfg.set` object as JSON text, parsed in the web view
    let config: String
    let interpreter: URL
    let program: String
    let globalName: String

    /// The lightest page with a challenge, any video's serving tokens for every other
    static func page(videoId: String) -> URL? {
        URL(string: "https://www.youtube.com/embed/\(videoId)")
    }

    init?(page html: String) {
        guard let config = Self.object(after: "ytcfg.set(", in: html),
              let start = html.range(of: "ytAtN({'R': '"),
              let end = html[start.upperBound...].firstIndex(of: "'"),
              let attestation = Self.unescaped(html[start.upperBound..<end]).flatMap({ try? JSON(data: Data($0.utf8)) })
        else { return nil }
        let challenge = attestation["bgChallenge"]
        guard let address = challenge["interpreterUrl", "privateDoNotAccessOrElseTrustedResourceUrlWrappedValue"].string,
              let interpreter = URL(string: "https:" + address), Self.isInterpreter(interpreter),
              let program = challenge["program"].string, let globalName = challenge["globalName"].string,
              !program.isEmpty, Self.isIdentifier(globalName)
        else { return nil }
        self.config = String(config)
        self.interpreter = interpreter
        self.program = program
        self.globalName = globalName
    }

    /// Only Google's own BotGuard scripts run in the web view
    static func isInterpreter(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host() == "www.google.com", url.query() == nil,
              let name = url.path().wholeMatch(of: /\/js\/th\/([A-Za-z0-9_-]{20,256})\.js/)
        else { return false }
        return !name.1.isEmpty
    }

    private static func isIdentifier(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z_$][A-Za-z0-9_$]{0,63}/) != nil
    }

    /// The object literal after `marker`, up to the first `});` as YouTube's own scripts end it
    private static func object(after marker: String, in html: String) -> Substring? {
        guard let start = html.range(of: marker), html[start.upperBound...].first == "{",
              let end = html[start.upperBound...].range(of: "});")
        else { return nil }
        return html[start.upperBound..<html.index(after: end.lowerBound)]
    }

    /// A single-quoted JavaScript string's JSON, which YouTube writes with `\x` escapes; `\u` ones stay for the JSON
    /// parser, which pairs surrogates
    static func unescaped(_ literal: Substring) -> String? {
        var result = String.UnicodeScalarView()
        var scalars = literal.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\\" else {
                result.append(scalar)
                continue
            }
            guard let escape = scalars.next() else { return nil }
            switch escape {
            case "x":
                guard let high = scalars.next(), let low = scalars.next(),
                      let value = UInt8(String([Character(high), Character(low)]), radix: 16)
                else { return nil }
                result.append(Unicode.Scalar(value))
            case "u":
                result.append(contentsOf: "\\u".unicodeScalars)
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            default: result.append(escape)
            }
        }
        return String(result)
    }
}
