import Foundation
import Testing
@testable import YTMCore

@Suite struct BotGuardChallengeTests {
    private let name = "abcdefghij_KLMNOPQ-12"
    private let config = #"{"EVENT_ID":"evt","INNERTUBE_CONTEXT":{"client":{"hl":"en"}}}"#

    /// An embed page as YouTube writes it, the challenge JSON in a single-quoted literal of `\x`, `\u` and `\n` escapes
    private func page(address: String? = nil, program: String = "prog\\x3d\\x3d", globalName: String = "trayride") -> String {
        let address = address ?? "\\/\\/www.google.com\\/js\\/th\\/\(name).js"
        let challenge = "\\x7b\\x22bgChallenge\\x22:\\n{\\x22interpreterUrl\\x22:{\\x22privateDoNotAccessOrElseTrustedResourceUrlWrappedValue\\x22:\\x22\(address)\\x22},"
            + "\\x22\\u0070rogram\\x22:\\x22\(program)\\x22,\\x22globalName\\x22:\\x22\(globalName)\\x22}}"
        return "<script>window.ytcfg.set(\(config));</script><script>ytAtN({'R': '\(challenge)'});</script>"
    }

    @Test func readsTheChallengeAndConfig() throws {
        let challenge = try #require(BotGuardChallenge(page: page()))
        #expect(challenge.config == config)
        #expect(challenge.interpreter.absoluteString == "https://www.google.com/js/th/\(name).js")
        #expect(challenge.program == "prog==")
        #expect(challenge.globalName == "trayride")
    }

    @Test func refusesPagesWithoutAUsableChallenge() {
        #expect(BotGuardChallenge(page: page().replacing("ytcfg.set", with: "ytcfg.get")) == nil, "no config")
        #expect(BotGuardChallenge(page: page().replacing("ytAtN", with: "ytAtX")) == nil, "no challenge")
        #expect(BotGuardChallenge(page: page(address: "\\/\\/evil.example\\/js\\/th\\/\(name).js")) == nil)
        #expect(BotGuardChallenge(page: page(program: "")) == nil)
        #expect(BotGuardChallenge(page: page(globalName: "1vm")) == nil, "not an identifier")
        #expect(BotGuardChallenge(page: page(globalName: "a;alert(1)")) == nil)
    }

    @Test func unescapesJavaScriptButLeavesUnicodeEscapesForJSON() {
        #expect(BotGuardChallenge.unescaped(#"\x41\x7a\n\t\r\/\\\"x"#) == "Az\n\t\r/\\\"x")
        let pair = "\\" + "ud83c" + "\\" + "udfb5"
        #expect(BotGuardChallenge.unescaped(Substring(pair)) == pair, "the JSON parser pairs surrogates")
        #expect(BotGuardChallenge.unescaped(#"\x4"#) == nil)
        #expect(BotGuardChallenge.unescaped(#"\xZZ"#) == nil)
        #expect(BotGuardChallenge.unescaped(#"ends\"#) == nil)
    }

    @Test func runsOnlyGooglesOwnScripts() throws {
        func allowed(_ address: String) throws -> Bool { BotGuardChallenge.isInterpreter(try #require(URL(string: address))) }
        let twenty = String(repeating: "a", count: 20)
        let most = String(repeating: "B", count: 256)
        #expect(try allowed("https://www.google.com/js/th/\(twenty).js"))
        #expect(try allowed("https://www.google.com/js/th/\(most).js"))
        #expect(try !allowed("https://www.google.com/js/th/\(twenty.dropLast()).js"), "too short")
        #expect(try !allowed("https://www.google.com/js/th/\(most)c.js"), "too long")
        #expect(try !allowed("http://www.google.com/js/th/\(twenty).js"))
        #expect(try !allowed("https://google.com/js/th/\(twenty).js"))
        #expect(try !allowed("https://www.google.com.evil.example/js/th/\(twenty).js"))
        #expect(try !allowed("https://evil.example/js/th/\(twenty).js"))
        #expect(try !allowed("https://www.google.com@evil.example/js/th/\(twenty).js"), "the real host after the user part")
        #expect(try !allowed("https://www.google.com/js/th/\(twenty).js?x=1"))
        #expect(try !allowed("https://www.google.com/js/bg/\(twenty).js"))
        #expect(try !allowed("https://www.google.com/js/th/\(twenty).json"))
        #expect(try !allowed("https://www.google.com/js/th/a/\(twenty).js"))
        #expect(try !allowed("https://www.google.com/js/th/\(twenty)%2E.js"))
    }
}
