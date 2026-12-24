import Foundation

/// Keeps only the top-level statements the URL scrambler needs, as yt-dlp's solver (github.com/yt-dlp/ejs) does, so
/// JavaScriptCore loads a few hundred KB, not several MB. Inner scopes aren't tracked, so a shadowing local keeps
/// extra code: harmless, where a missed dependency breaks. A tenth of that ever runs, which `lean` cuts it down to.
///
/// Its scripts, run as the body of `function (_result) {…}`, set `_result.n` and `_result.sig` to functions that
/// unscramble them. A name is a key as it is, and a property of the player's namespace parameter, `g.X`, as `.X`.
struct PlayerTrimmer {
    private static let layout = YTMError(.parse, String(localized: "YouTube's player script has an unexpected layout."))

    private let source: [UInt8]
    private let namespace: String
    /// `var _yt_player={};(function(g){` and `})(_yt_player);`
    private let opening: Range<Int>, closing: Range<Int>
    /// Those the scrambler may need, in the player's order.
    private let statements: [StatementReader.Statement]

    init(_ source: [UInt8]) throws {
        self.source = source
        var reader = try StatementReader(source)

        let programStart = reader.token.start
        try reader.skipStatement()
        for opening in ["(", "function", "("] {
            guard reader.text(reader.token) == opening else { throw Self.layout }
            try reader.advance()
        }
        guard reader.token.kind == .identifier else { throw Self.layout }
        let namespace = reader.text(reader.token)
        try reader.advance()
        guard reader.isPunct(reader.token, ")") else { throw Self.layout }
        try reader.advance()
        guard reader.isPunct(reader.token, "{") else { throw Self.layout }
        opening = programStart..<reader.token.end
        try reader.advance()

        var all: [StatementReader.Statement] = []
        /// The names of one list, by the index of each.
        var lists: [Int: Range<Int>] = [:]
        while !reader.isPunct(reader.token, "}") {
            guard reader.token.kind != .end else { throw Self.layout }
            // Every statement consumes a token at least, so this moves on.
            let first = all.count
            try reader.topLevelStatement(namespace: namespace, into: &all)
            if all.count > first + 1 {
                for index in first..<all.count { lists[index] = first..<all.count }
            }
        }
        let bodyEnd = reader.token.start
        try reader.advance()
        guard reader.isPunct(reader.token, ")") else { throw Self.layout }
        try reader.advance()
        guard reader.isPunct(reader.token, "(") else { throw Self.layout }
        try reader.skipBalanced()
        if reader.isPunct(reader.token, ";") { try reader.advance() }
        guard reader.token.kind == .end, let wrapperEnd = reader.last?.end else { throw Self.layout }
        closing = bodyEnd..<wrapperEnd
        self.namespace = namespace

        // The first statement is `var window=this;`, which the stubs replace, though the name it declares still counts.
        var definers: [String: [Int]] = [namespace: []]
        for statement in all where statement.declares {
            if let key = statement.defines { definers[key] = [] }
        }
        for (index, statement) in all.enumerated().dropFirst() {
            // A name the player doesn't declare is a browser global.
            guard let key = statement.defines, key.hasPrefix(".") || definers[key] != nil else { continue }
            definers[key, default: []].append(index)
        }
        var pending = all.indices.dropFirst().filter { all[$0].scrambler != nil }
        guard !pending.isEmpty else {
            throw YTMError(.parse, String(localized: "The URL scrambler wasn't found in YouTube's player script."))
        }

        var keep = [Bool](repeating: false, count: all.count)
        while let index = pending.popLast() {
            guard !keep[index] else { continue }
            keep[index] = true
            // A list's other names may have side effects, or be destructured and so unknown here.
            if let list = lists[index] { pending += [index - 1, index + 1].filter(list.contains) }
            try Self.forEachReference(in: all[index].uses, of: source, namespace: namespace) { key in
                // Each key's definers are only followed once.
                pending += definers.removeValue(forKey: key) ?? []
            }
        }
        statements = zip(all, keep).compactMap { $1 ? $0 : nil }
    }

    // MARK: Scripts

    /// Every statement the scrambler may need.
    var whole: String {
        String(decoding: script(of: statements), as: UTF8.self)
    }

    /// Its `n` ignores its input and gives the keys that unscrambling these uses, separated by spaces. Each key's
    /// statements wait as text until it is first read or set, which isn't the player's order, so its answers aren't used.
    func probe(n: String, signature: String) -> String {
        var texts: [String: [UInt8]] = [:]
        for statement in statements {
            guard let key = statement.defines else { continue }
            // Evaluated, `class A {}` would declare `A` for that evaluation alone.
            if statement.declares, statement.keyword == nil { texts[key, default: []] += "\(key)=".utf8 }
            texts[key, default: []] += source[statement.range]
            texts[key, default: []] += ";\n".utf8
        }
        var out = Array((Self.setup + Self.later).utf8)
        out += "globalThis.\(namespace) = _namespace;\n".utf8
        let bare = texts.removeValue(forKey: namespace) ?? []
        for (key, text) in texts {
            out += "_later(\"\(key)\", ".utf8
            out += Self.literal(text)
            out += ");\n".utf8
        }
        out += "(0, eval)(".utf8
        out += Self.literal(bare)
        out += """
            );
            \(results)
            const _solve = { ..._result };
            _result.n = () => {
                for (const turned of [(x) => x, (x) => [...x].reverse().join("")]) {
                    _solve.n(turned("\(n)"));
                    _solve.sig(turned("\(signature)"));
                }
                return _used.join(" ");
            };
            """.utf8
        return String(decoding: out, as: UTF8.self)
    }

    /// Only the statements of the keys `probe` gave. Should an input ever reach for another, `whole`, which it holds as
    /// text, answers from then on. Nil if a list destructures, as what that declares isn't known.
    func lean(using probed: String) throws -> String? {
        guard statements.allSatisfy({ $0.defines != nil }) else { return nil }
        let used = Set(probed.split(separator: " ").map(String.init)).union([namespace])
        let kept = statements.filter { $0.defines.map(used.contains) ?? false }
        let known = Set(statements.compactMap(\.defines))
        // A property can be reached by a computed key, a name only by itself.
        var missing = known.filter { $0.hasPrefix(".") && !used.contains($0) }
        for statement in kept {
            try Self.forEachReference(in: statement.range, of: source, namespace: namespace) { key in
                if known.contains(key), !used.contains(key) { missing.insert(key) }
            }
        }
        // Sorted so that one player always gives one script.
        let names = missing.sorted()
        let globals = names.filter { !$0.hasPrefix(".") }, members = names.filter { $0.hasPrefix(".") }.map { $0.dropFirst() }
        var out = Array(Self.trap.utf8)
        out += "_trap(globalThis, \"\(globals.joined(separator: " "))\");\n".utf8
        out += script(of: kept, first: "_trap(\(namespace), \"\(members.joined(separator: " "))\");\n")
        out += "\n_guard(".utf8
        out += Self.literal(script(of: statements))
        out += ");\n".utf8
        return String(decoding: out, as: UTF8.self)
    }

    /// `statements` in the player's own wrapper, after `first`.
    private func script(of statements: [StatementReader.Statement], first: String = "") -> [UInt8] {
        var out = Array(Self.setup.utf8)
        out.reserveCapacity(256 << 10)
        out += source[opening]
        out += "\n\(first)".utf8
        for statement in statements {
            if let keyword = statement.keyword {
                out += keyword.bytes
                out.append(UInt8(ascii: " "))
            }
            out += source[statement.range]
            // A statement ended by a line break needs a semicolon now that another may follow.
            if !statement.isTerminated { out.append(UInt8(ascii: ";")) }
            out.append(UInt8(ascii: "\n"))
        }
        out += results.utf8
        out += source[closing]
        return out
    }

    /// Sets `_result.n` and `_result.sig`.
    private var results: String {
        let solvers = statements.compactMap(\.scrambler).map { Self.solver(String(decoding: source[$0], as: UTF8.self)) }
        return "_result.n = \(Self.multiTry(solvers, field: "n"));\n_result.sig = \(Self.multiTry(solvers, field: "sig"));\n"
    }

    /// A JavaScript string of `text`.
    private static func literal(_ text: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(text.count + text.count / 8 + 2)
        out.append(UInt8(ascii: "\""))
        for byte in text {
            switch byte {
            case UInt8(ascii: "\n"): out += "\\n".utf8
            case UInt8(ascii: "\r"): out += "\\r".utf8
            case UInt8(ascii: "\""), UInt8(ascii: "\\"): out += [UInt8(ascii: "\\"), byte]
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
        return out
    }

    // MARK: References

    /// Names after a dot and object keys aren't uses, and `g.X` depends only on what defines `g.X`.
    private static func forEachReference(
        in range: Range<Int>, of source: [UInt8], namespace: String, _ body: (String) -> Void
    ) throws {
        var tokenizer = JSTokenizer(source, range: range)
        func isDot(_ token: JSToken?) -> Bool {
            guard let token, token.kind == .punctuator else { return false }
            let length = token.end - token.start
            return source[token.end - 1] == UInt8(ascii: ".")
                && (length == 1 || length == 2 && source[token.start] == UInt8(ascii: "?"))
        }
        /// `{a: …}` and `, a: …` name a property rather than use `a`.
        func isPropertyKey(after previous: JSToken?, before next: JSToken) -> Bool {
            guard let previous, next.isPunct(":", in: source) else { return false }
            return previous.isPunct("{", in: source) || previous.isPunct(",", in: source)
        }
        // The two tokens before the current one, and the one after it.
        var older: JSToken?, previous: JSToken?
        var current = try tokenizer.next()
        while current.kind != .end {
            let next = try tokenizer.next()
            if current.kind == .identifier {
                if isDot(previous) {
                    if let older, older.kind == .identifier, older.text(in: source) == namespace {
                        body("." + current.text(in: source))
                    }
                } else if !isPropertyKey(after: previous, before: next) {
                    let word = current.text(in: source)
                    if !(word == namespace && isDot(next)) { body(word) }
                }
            }
            (older, previous, current) = (previous, current, next)
        }
    }

    // MARK: JavaScript

    /// Makes a key a property that evaluates its statements when first read or set, then is an ordinary one. It is
    /// `undefined` before they run, as a `var` is.
    private static let later = #"""
    const _namespace = {}, _used = [];
    const _later = (key, text) => {
        const [owner, name] = key[0] === "." ? [_namespace, key.slice(1)] : [globalThis, key];
        const define = (how) => Object.defineProperty(owner, name, { configurable: true, enumerable: true, ...how });
        const run = () => { _used.push(key); define({ value: undefined, writable: true }); (0, eval)(text); };
        define({ get() { run(); return owner[name]; }, set(value) { run(); owner[name] = value; } });
    };

    """#

    /// Notes any use of a name that was left out, as the player may catch the error. `_guard` then, or on any error, has
    /// the whole script answer, which has all its names in a scope of its own.
    private static let trap = #"""
    let _missed = false;
    const _trap = (owner, names) => {
        const miss = () => { _missed = true; throw new Error("left out"); };
        for (const name of names.split(" ").filter(Boolean)) Object.defineProperty(owner, name, { get: miss, set: miss });
    };
    const _guard = (whole) => {
        const lean = { ..._result };
        const answer = (field) => (input) => {
            if (!_missed) {
                try {
                    const value = lean[field](input);
                    if (!_missed) return value;
                } catch { _missed = true; }
                new Function("_result", whole)(_result);
            }
            return _result[field](input);
        };
        _result.n = answer("n");
        _result.sig = answer("sig");
    };

    """#

    /// Browser globals the player expects, as yt-dlp's solver stubs them.
    private static let setup = #"""
    if (typeof globalThis.XMLHttpRequest === "undefined") { globalThis.XMLHttpRequest = { prototype: {} }; }
    if (typeof URL === "undefined") { globalThis.location = { hash: "", host: "www.youtube.com", hostname: "www.youtube.com", href: "https://www.youtube.com/watch?v=yt-dlp-wins", origin: "https://www.youtube.com", password: "", pathname: "/watch", port: "", protocol: "https:", search: "?v=yt-dlp-wins", username: "" }; } else { globalThis.location = new URL("https://www.youtube.com/watch?v=yt-dlp-wins"); }
    if (typeof globalThis.document === "undefined") { globalThis.document = Object.create(null); }
    if (typeof globalThis.navigator === "undefined") { globalThis.navigator = Object.create(null); }
    if (typeof globalThis.self === "undefined") { globalThis.self = globalThis; }
    if (typeof globalThis.window === "undefined") { globalThis.window = globalThis; }

    """#

    /// Drives the scrambler as yt-dlp's solver does: build a URL object with the challenge, run its unscrambling
    /// method, and read the result back.
    private static func solver(_ name: String) -> String {
        #"(({sig, n}) => { const url = ("# + name
            + #")("https://youtube.com/watch?v=yt-dlp-wins", "s", sig ? encodeURIComponent(sig) : undefined); url.set("n", n); const proto = Object.getPrototypeOf(url); const keys = Object.keys(proto).concat(Object.getOwnPropertyNames(proto)); for (const key of keys) { if (!["constructor", "set", "get", "clone"].includes(key)) { url[key](); break; } } const s = url.get("s"); return { sig: s ? decodeURIComponent(s) : null, n: url.get("n") ?? null }; })"#
    }

    /// Tries every candidate and insists they agree.
    private static func multiTry(_ solvers: [String], field: String) -> String {
        let candidates = solvers.map { "(\(field)) => \($0)({\(field)}).\(field)" }.joined(separator: ", ")
        return #"(_input) => { const _results = new Set(); const errors = []; for (const _try of ["# + candidates
            + #"]) { try { _results.add(_try(_input)); } catch (e) { errors.push(e); } } if (!_results.size) throw `no solutions: ${errors.join(", ")}`; if (_results.size !== 1) throw "conflicting solutions"; return _results.values().next().value; }"#
    }
}
