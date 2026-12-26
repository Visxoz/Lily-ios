import Foundation
import Testing
@testable import YTMCore

@Suite struct JSTokenizerTests {
    private func tokens(_ source: String) throws -> [(JSToken.Kind, String)] {
        let bytes = Array(source.utf8)
        var tokenizer = JSTokenizer(bytes)
        var out: [(JSToken.Kind, String)] = []
        while true {
            let token = try tokenizer.next()
            if token.kind == .end { return out }
            out.append((token.kind, String(decoding: bytes[token.start..<token.end], as: UTF8.self)))
        }
    }

    @Test func tellsRegularExpressionsFromDivision() throws {
        let kinds = try tokens(#"a = b / c / d; e = /x\/y[/]/g.test(f); h = (i) / 2; j = [1] / 3; return /k/"#)
            .filter { $0.0 == .regex || $0.1 == "/" }
        #expect(kinds.map(\.1) == ["/", "/", #"/x\/y[/]/g"#, "/", "/", "/k/"])
        #expect(kinds.map(\.0) == [.punctuator, .punctuator, .regex, .punctuator, .punctuator, .regex])
    }

    @Test func nestsTemplateLiterals() throws {
        let kinds = try tokens("`a${ `b${c}` + {d: 1}.d }e`").map(\.0)
        #expect(kinds == [
            .templateHead, .templateHead, .identifier, .templateTail, .punctuator,
            .punctuator, .identifier, .punctuator, .number, .punctuator, .punctuator, .identifier, .templateTail,
        ])
    }

    @Test func skipsStringsAndComments() throws {
        let words = try tokens(#"a /* } \n */ "b\"}" // c }"# + "\n'd\\'' e").map(\.1)
        #expect(words == ["a", #""b\"}""#, #"'d\''"#, "e"])
    }

    @Test func marksLineBreaks() throws {
        var tokenizer = JSTokenizer(Array("a /* \n */ b c".utf8))
        let breaks = try (0..<3).map { _ in try tokenizer.next().newlineBefore }
        #expect(breaks == [false, true, false])
    }

    @Test func tellsATemplatesBracesFromABlocks() throws {
        let found = try tokens("`a${ {b: `${c}`} }d${e}` / 2")
        #expect(found.map(\.0) == [
            .templateHead, .punctuator, .identifier, .punctuator, .templateHead, .identifier, .templateTail, .punctuator,
            .templateMiddle, .identifier, .templateTail, .punctuator, .number,
        ])
    }

    @Test func rejectsUnterminatedCode() {
        for source in ["'open", "`open ${a}", "/* open", "a = /open"] {
            #expect(throws: YTMError.self) { try tokens(source) }
        }
    }
}
