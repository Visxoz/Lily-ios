import Foundation
import Testing
@testable import YTMCore

/// Serialised so spin-loop and memory-ceiling tests never starve or trip sibling solver timings
@Suite(.serialized) struct SolverTests {
    /// Counts calls in one context so tests can tell reuse from a fresh run
    private static let countingScript = #"""
        var calls = 0;
        _result.n = function(x) {
            calls += 1;
            if (x === "throw") throw new Error("boom");
            if (x === "bad") return 42;
            if (x === "hang") { while (true) {} }
            if (x === "slow") { var end = Date.now() + 400; while (Date.now() < end) {} }
            return calls + ":" + x;
        };
        _result.sig = function(x) { return calls + ":" + x; };
        """#

    @Test func solvesWithATrimmedPlayer() async throws {
        for script in [try trimmed(testPlayer), try await lean(testPlayer)] {
            #expect(try await Solver.solve(script, n: "abc", signature: "x/y") == Solver.Solution(n: "cba", signature: "y/x"))
        }
    }

    private func used(_ player: String) async throws -> String {
        let probe = try PlayerTrimmer(Array(player.utf8)).probe(n: "abc", signature: "xyz")
        return try #require(await Solver.solve(probe, n: "", signature: nil).n)
    }

    private func lean(_ player: String) async throws -> String {
        try await #require(PlayerTrimmer(Array(player.utf8)).lean(using: used(player)))
    }

    /// Only some inputs reach `rare`, one of them through a `catch` that would hide its absence
    @Test func leanScriptsAnswerInFullForAnInputThatNeedsMore() async throws {
        let player = testPlayer.replacing("var helper = function(x) { return", with: #"""
            var rare = function(x) { return x + "!"; };
            g.rarer = function(x) { return x + "?"; };
            var helper = function(x) {
                if (x === "rare") return rare(x);
                if (x === "caught") try { return g.rarer(x); } catch (e) { return "hidden"; }
                return
            """#)
        #expect(try await Set(used(player).split(separator: " ")) == [".make", "Url", "helper", "marker"])
        let script = try await lean(player)
        for (input, answer) in [("abc", "cba"), ("caught", "caught?"), ("abc", "cba")] {
            #expect(try await Solver.solve(script, n: input, signature: nil).n == answer)
        }
        Solver.evict()
        #expect(try await Solver.solve(script, n: "rare", signature: "caught") == Solver.Solution(n: "rare!", signature: "caught?"))
    }

    /// Each needs a list's other names, or a property found by a computed key, which a lean script can't know of
    @Test(arguments: [
        ("var count=0,bump=function(){return ++count},one=bump(),two=bump(),add=function(x){return x+two};", "cba2"),
        ("var table={},pad=(table.k='+',0),add=function(x){return x+table.k};", "cba+"),
        ("var from={m:'-'};const {m:sep}=from,add=function(x){return x+sep};", "cba-"),
    ])
    func wholeScriptsKeepWhatAListDoes(_ list: String, _ answer: String) async throws {
        let player = testPlayer
            .replacing("var helper", with: list + "var helper")
            .replacing("return x.split(\"\").reverse().join(\"\")", with: "return add(x.split(\"\").reverse().join(\"\"))")
        #expect(try await Solver.solve(trimmed(player), n: "abc", signature: nil).n == answer)
    }

    @Test func leanScriptsNoticeAPropertyFoundByAComputedKey() async throws {
        let player = testPlayer.replacing("var helper = function(x) {", with: #"""
            g.a1 = function(x) { return x + "!"; };
            var all = function() { return g.a1; };
            var helper = function(x) { if (x === "never") return all();
                var found = g["a" + x.length]; if (x === "r" && found) return found(x);
            """#)
        #expect(try await !used(player).split(separator: " ").contains(".a1"))
        let script = try await lean(player)
        #expect(try await Solver.solve(script, n: "r", signature: nil).n == "r!")
    }

    /// `extra` alone fills in `table`, which only one input shows
    @Test func leanScriptsAnswerInFullAfterAnyError() async throws {
        let player = testPlayer.replacing("var helper = function(x) {", with: #"""
            var table = {}, extra = (table.rare = function(x) { return x + "!"; }, 0);
            var helper = function(x) { if (table && x === "rare") return table.rare(x);
            """#)
        let script = try await lean(player)
        #expect(try await Solver.solve(script, n: "rare", signature: nil).n == "rare!")
        #expect(try await Solver.solve(script, n: "abc", signature: nil).n == "cba")
    }

    @Test func leavesNothingOutOfAListThatDestructures() async throws {
        let player = testPlayer.replacing("var helper", with: "var from = {m: 1}; const {m: hidden} = from, one = 1; var helper")
            .replacing("return x.split", with: "one; return x.split")
        #expect(try await PlayerTrimmer(Array(player.utf8)).lean(using: used(player)) == nil)
    }

    /// Every kind of definition the probe has to load by name, written so that a wrong value shows
    @Test func leanScriptsKeepEveryKindOfDefinition() async throws {
        let player = #"""
            var _yt_player={};(function(g){var window=this;
            const tag="\"\\'",odd=1;let bare,late=function(){return bare};
            class Base{end(x){return x+tag}}
            function flip(x){return x.split("").reverse().join("")}
            g.state={};g.state.used=1;bare="-";
            var Url=function(){this.p={}};Url.prototype.set=function(k,v){this.p[k]=v};
            Url.prototype.get=function(k){return this.p[k]};
            Url.prototype.run=function(){if(this.p.n)this.p.n=new Base().end(flip(this.p.n)+late()+g.state.used+typeof missing)};
            g.make=function(a){a=new Url;a.mark=function(){};a.mark("alr","yes");return a};
            })(_yt_player);
            """#
        #expect(try await Set(used(player).split(separator: " ")) == ["tag", "bare", "late", "Base", "flip", ".state", "Url", ".make"])
        for script in [try trimmed(player), try await lean(player)] {
            #expect(try await Solver.solve(script, n: "abc", signature: nil).n == #"cba-1undefined"\'"#)
        }
    }

    @Test func reusesTheWarmedContextAndReplacesItForANewScript() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60))
        let first = try await runner.solve(Self.countingScript, n: "a", signature: "x")
        let second = try await runner.solve(Self.countingScript, n: "b", signature: "y")
        #expect(first == Solver.Solution(n: "1:a", signature: "1:x"))
        #expect(second == Solver.Solution(n: "2:b", signature: "2:y"), "same script reuses the warmed context")

        let replaced = try await runner.solve(Self.countingScript + "\n// v2", n: "c", signature: nil)
        #expect(replaced == Solver.Solution(n: "1:c", signature: nil), "a new script starts a fresh context")

        // Queued on the runner's serial queue ahead of the next solve
        runner.drop()
        let afterEvict = try await runner.solve(Self.countingScript + "\n// v2", n: "d", signature: nil)
        #expect(afterEvict == Solver.Solution(n: "1:d", signature: nil), "eviction drops the cached context")
    }

    @Test func discardsTheContextAfterAnErrorOrTimeout() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .milliseconds(200))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil))

        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "throw", signature: nil) }
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "1:c", signature: nil),
            "an exception discards the context"
        )

        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "bad", signature: nil) }
        #expect(
            try await runner.solve(Self.countingScript, n: "d", signature: nil) == Solver.Solution(n: "1:d", signature: nil),
            "a bad answer discards the context"
        )

        let started = ContinuousClock.now
        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "hang", signature: nil) }
        #expect(ContinuousClock.now - started < .seconds(2), "re-armed watchdog stops a runaway warm solve")
        #expect(
            try await runner.solve(Self.countingScript, n: "e", signature: nil) == Solver.Solution(n: "1:e", signature: nil),
            "a timed-out context is never reused"
        )
    }

    @Test func evictsTheWarmedContextAfterGoingIdle() async throws {
        let runner = Solver.Runner(idleTimeout: .milliseconds(80))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil))
        // Well past the timeout, so its eviction is queued ahead of the next solve
        try await Task.sleep(for: .milliseconds(250))
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "1:c", signature: nil),
            "idle timeout drops the context"
        )
    }

    @Test func loadsAScriptAheadOfItsFirstSolve() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(Int64.max))
        let loads = #"if (globalThis.loaded) throw "loaded twice"; globalThis.loaded = true; "# + Self.countingScript
        #expect(try await runner.solve(loads, n: nil, signature: nil) == Solver.Solution(n: nil, signature: nil))
        #expect(try await runner.solve(loads, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(loads, n: nil, signature: nil) == Solver.Solution(n: nil, signature: nil))
        #expect(
            try await runner.solve(loads, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil),
            "loading it again keeps the warmed context"
        )
        await #expect(throws: YTMError.self, "it really runs") { try await runner.solve("throw 1", n: nil, signature: nil) }
    }

    @Test func cancelsAQueuedSolveWithoutRunningOrEvicting() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .seconds(5))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))

        let slow = Task { try await runner.solve(Self.countingScript, n: "slow", signature: nil) }
        try await Task.sleep(for: .milliseconds(40))
        let queued = Task { try await runner.solve(Self.countingScript, n: "b", signature: nil) }
        try await Task.sleep(for: .milliseconds(40))
        queued.cancel()

        #expect(try await slow.value == Solver.Solution(n: "2:slow", signature: nil))
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "3:c", signature: nil),
            "cancelled queued solve neither ran nor evicted the warmed context"
        )
    }

    @Test func cancelsAnInFlightSolveAtTheNextWatchdogTick() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .seconds(5))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))

        let started = ContinuousClock.now
        let hanging = Task { try await runner.solve(Self.countingScript, n: "hang", signature: nil) }
        try await Task.sleep(for: .milliseconds(50))
        hanging.cancel()

        await #expect(throws: CancellationError.self) { try await hanging.value }
        #expect(ContinuousClock.now - started < .seconds(2), "aborts at the next watchdog tick instead of waiting out the limit")
        #expect(
            try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "1:b", signature: nil),
            "a terminated context is evicted"
        )
    }

    @Test func stopsAPlayerThatNeverFinishes() async {
        let started = ContinuousClock.now
        await #expect(throws: YTMError.self) { try await Solver.solve("while (true) {}", n: "abc", signature: nil) }
        #expect(ContinuousClock.now - started < Solver.timeLimit * 2, "stopped at the time limit")
        await #expect(throws: YTMError.self, "stopped at the memory limit") {
            try await Solver.solve("var a = []; while (true) a.push(new Array(1e5).fill(1));", n: "abc", signature: nil)
        }
    }
}
