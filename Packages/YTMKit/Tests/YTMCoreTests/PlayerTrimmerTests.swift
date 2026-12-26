import Foundation
import Testing
@testable import YTMCore

@Suite struct PlayerTrimmerTests {
    @Test func keepsOnlyWhatTheScramblerNeeds() throws {
        let script = try trimmed(testPlayer)
        #expect(script.contains("var helper"))
        #expect(script.contains("Url.prototype.unscramble"))
        #expect(script.contains("g.make"))
        #expect(!script.contains("var unused"), "unrelated code is dropped")
        #expect(!script.contains("g.other"), "unrelated namespace members are dropped")
        #expect(!script.contains("init()"), "top-level calls are dropped")
    }

    @Test func rejectsPlayersWithoutAScrambler() {
        let player = "var _yt_player={};(function(g){var window=this;g.a=function(){};})(_yt_player);"
        #expect(throws: YTMError.self) { try trimmed(player) }
        #expect(throws: YTMError.self) { try trimmed("not a player") }
    }

    /// A closer the tokeniser's guesses leave at the top level fails the
    /// trim rather than trapping on a statement that consumes nothing.
    @Test func rejectsAStrayCloserAtTheTopLevel() {
        for closer in [")", "]"] {
            let player = "var _yt_player={};(function(g){var window=this; \(closer) var a=1;})(_yt_player);"
            #expect(throws: YTMError.self) { try trimmed(player) }
        }
    }

    /// The player declares its names in one `var` list, naming a scrambler
    /// there must not keep everything else the list names.
    @Test func declaringANameIsNotUsingIt() throws {
        let player = """
            var _yt_player={};(function(g){var window=this;var ko,big,small;
            big=function(){return "big"};
            small=function(x){return x};
            ko=function(a){a.mark("alr","yes");return small(a)};
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("small=function"))
        #expect(!script.contains("big=function"))
    }

    /// YouTube's longest list has thousands of names, so following one mustn't queue the rest again each time
    @Test(.timeLimit(.minutes(1))) func followsALongListOnce() throws {
        let names = (0..<50_000).map { "a\($0)=\($0)" }.joined(separator: ",")
        let script = try trimmed(#"var p={};(function(g){var window=this;var "# + names + #",make=function(a){a.mark("alr","yes");return a7};})(p);"#)
        #expect(script.contains("var a0=0;") && script.contains("var a49999=49999;"))
    }

    /// `\u{FFFD}` is longer than the byte it stands for
    @Test func readsANameOfBrokenText() throws {
        let player = Array(testPlayer.replacing("var helper", with: "var ~,helper").utf8).map { $0 == UInt8(ascii: "~") ? 0xFF : $0 }
        #expect(try PlayerTrimmer(player).whole.contains("var \u{FFFD};\nvar helper"))
    }

    /// A list is kept in full, as its other names may do something the scrambler needs, without what those use later.
    @Test func keepsAListInFull() throws {
        let player = """
            var _yt_player={};(function(g){var window=this;
            const {odd}=big,small=function(x){return odd||x},other=1;
            var make=function(a){a.mark("alr","yes");return small(a)},big;big.unused=1;
            var apart=2;
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("""
            const {odd}=big;
            const small=function(x){return odd||x};
            const other=1;
            var make=function(a){a.mark("alr","yes");return small(a)};
            var big;
            big.unused=1;
            _result.n
            """))
        #expect(script.contains("(make)("))
    }

    @Test func onlyAStatementOfTheBodyItselfMarksTheScrambler() throws {
        func player(_ body: String) -> String {
            "var _yt_player={};(function(g){var window=this;g.make=function(a){\(body)};})(_yt_player);"
        }
        for body in [#"a.mark("alr","yes")"#, #"if(a){b()}a.mark("alr","yes");c()"#, #"b();a.mark('alr','yes');"#] {
            #expect(try trimmed(player(body)).contains("(g.make)("))
        }
        for body in [#"if(a){a.mark("alr","yes")}"#, #"b=a.mark("alr","yes")"#, #"a.mark("alr","yes").c()"#, #"this.mark("alr","yes")"#] {
            #expect(throws: YTMError.self) { try trimmed(player(body)) }
        }
    }

    /// Statements JavaScript ends at a line break are split there, and get
    /// their semicolon back when kept.
    @Test func splitsStatementsAtLineBreaks() throws {
        let player = """
            var _yt_player={};(function(g){var window=this
            var used=function(x){return x}
            function skipped(){}
            g.make=function(a){a.mark("alr","yes");return used(a)}
            used.extra=1
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("var used=function(x){return x};\n"))
        #expect(script.contains("used.extra=1;\n"))
        #expect(!script.contains("skipped"))
    }
}
