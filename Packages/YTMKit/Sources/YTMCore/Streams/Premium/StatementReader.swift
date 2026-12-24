import Foundation

/// Just enough of the grammar to tell where each statement ends and what a top-level one declares or assigns.
struct StatementReader {
    struct Statement {
        let range: Range<Int>
        /// Leaves out the name a list declares, which isn't a use of it.
        let uses: Range<Int>
        /// Begins a `var`, `let` or `const` list, of which this is one name, and is left out of `range`.
        var keyword: Word?
        /// The key of the name or `g.X` property it gives a value to, as `PlayerTrimmer` has them.
        var defines: String?
        /// Whether `defines` is a name it declares.
        var declares = false
        /// The source naming the URL scrambler, when this defines it.
        var scrambler: Range<Int>?
        /// Ends in `;`, or is a declaration ending in `}`, so another statement can follow directly.
        var isTerminated = false
    }

    private var tokenizer: JSTokenizer
    let source: [UInt8]
    /// The next token, not yet consumed.
    private(set) var token: JSToken
    /// The token consumed last.
    private(set) var last: JSToken?

    init(_ source: [UInt8]) throws {
        self.source = source
        tokenizer = JSTokenizer(source)
        token = try tokenizer.next()
    }

    mutating func advance() throws {
        last = token
        token = try tokenizer.next()
    }

    // MARK: Top level

    /// What it defines, as yt-dlp's solver counts it: declarations, and expression statements that are a single
    /// assignment. Other statements define nothing. A list of declarations is appended name by name.
    mutating func topLevelStatement(namespace: String, into statements: inout [Statement]) throws {
        if let keyword = Word.declarations.first(where: { isWord(token, $0) }) {
            return try declarations(keyword, into: &statements)
        }
        let start = token.start
        // A declaration's closing brace ends it; an expression's may not.
        var isDeclaration = true
        var declared: JSToken?
        var defines: String?
        var scrambler: Range<Int>?
        if isWord(token, .function) {
            let (name, marked) = try function()
            declared = name
            if marked { scrambler = name?.range }
        } else if isWord(token, .async) {
            try advance()
            if isWord(token, .function), !token.newlineBefore {
                declared = try function().name
            } else {
                isDeclaration = false
                try expressionStatement(continuing: true)
            }
        } else if isWord(token, .class) {
            declared = try classDeclaration()
        } else if token.kind == .identifier, !Word.statements.contains(where: { isWord(token, $0) }) {
            isDeclaration = false
            (defines, scrambler) = try assignment(namespace: namespace)
        } else {
            try skipStatement()
        }
        // A stray closer consumes nothing, which would invert the range and stall the trimmer.
        guard let last, last.end > start else { throw JSTokenizer.malformed }
        statements.append(Statement(
            range: start..<last.end, uses: start..<last.end, defines: defines ?? declared.map(text), declares: declared != nil,
            scrambler: scrambler, isTerminated: isPunct(last, ";") || isDeclaration && isPunct(last, "}")
        ))
    }

    /// `var a = 1, b = function () {…};`, noting a scrambler among them.
    private mutating func declarations(_ keyword: Word, into statements: inout [Statement]) throws {
        repeat {
            try advance()
            let target = token
            let isName = target.kind == .identifier
            if isName {
                try advance()
            } else {
                // A destructuring pattern names nothing yt-dlp's solver tracks.
                guard isPunct(token, "{") || isPunct(token, "[") else { throw JSTokenizer.malformed }
                try skipBalanced()
            }
            var marked = false
            if isPunct(token, "=") {
                try advance()
                marked = try initialFunctionIsScrambler()
            }
            let end = (last ?? target).end
            statements.append(Statement(
                range: target.start..<end, uses: (isName ? target.end : target.start)..<end, keyword: keyword,
                defines: isName ? text(target) : nil, declares: isName,
                scrambler: marked && isName ? target.range : nil
            ))
        } while isPunct(token, ",")
        try endStatement()
    }

    /// `a = …`, `a.b[c] = …` or `g.X = …` defines its target's root name, or `.X` for the namespace. A sequence or
    /// any other expression defines nothing.
    private mutating func assignment(namespace: String) throws -> (defines: String?, scrambler: Range<Int>?) {
        let root = token
        let rootName = text(root)
        var key = rootName
        var first = true
        try advance()
        if isPunct(token, ":") {
            try advance()
            try skipStatement()  // a label
            return (nil, nil)
        }
        while isPunct(token, ".") || isPunct(token, "[") {
            if isPunct(token, "[") {
                try skipBalanced()
            } else {
                try advance()
                guard token.kind == .identifier else { throw JSTokenizer.malformed }
                if first, rootName == namespace { key = "." + text(token) }
                try advance()
            }
            first = false
        }
        let target = root.start..<(last ?? root).end
        var marked = false
        if isAssignmentOperator(token), !isWord(root, .this) {
            let plain = isPunct(token, "=")
            try advance()
            marked = try initialFunctionIsScrambler() && plain
            if !isPunct(token, ",") {
                try endStatement()
                return (key, marked ? target : nil)
            }
        }
        try expressionStatement(continuing: true)
        return (nil, nil)
    }

    /// Reads an initialiser or assigned value, and whether it is exactly a non-async function expression whose body
    /// marks it as the scrambler.
    private mutating func initialFunctionIsScrambler() throws -> Bool {
        guard isWord(token, .function) else {
            try expression(stopAtComma: true, continuing: false)
            return false
        }
        let marked = try function().marked && atExpressionEnd(stopAtComma: true, previous: last)
        try expression(stopAtComma: true, continuing: true)
        return marked
    }

    // MARK: Statements

    mutating func skipStatement() throws {
        if isPunct(token, "{") { return try skipBalanced() }
        if isPunct(token, ";") { return try advance() }
        if isWord(token, .function) {
            _ = try function()
        } else if isWord(token, .class) {
            _ = try classDeclaration()
        } else if isWord(token, .if) {
            try advance()
            try skipBalanced()
            try skipStatement()
            if isWord(token, .else) {
                try advance()
                try skipStatement()
            }
        } else if isWord(token, .for) || isWord(token, .while) || isWord(token, .with) {
            try advance()
            if isWord(token, .await) { try advance() }
            try skipBalanced()
            try skipStatement()
        } else if isWord(token, .do) {
            try advance()
            try skipStatement()
            guard isWord(token, .while) else { throw JSTokenizer.malformed }
            try advance()
            try skipBalanced()
            if isPunct(token, ";") { try advance() }
        } else if isWord(token, .try) {
            try advance()
            try skipBalanced()
            if isWord(token, .catch) {
                try advance()
                if isPunct(token, "(") { try skipBalanced() }
                try skipBalanced()
            }
            if isWord(token, .finally) {
                try advance()
                try skipBalanced()
            }
        } else if isWord(token, .switch) {
            try advance()
            try skipBalanced()
            try skipBalanced()
        } else {
            try expressionStatement(continuing: false)
        }
    }

    /// `continuing` when part of the statement has been read already.
    private mutating func expressionStatement(continuing: Bool) throws {
        try expression(stopAtComma: false, continuing: continuing)
        try endStatement()
    }

    private mutating func endStatement() throws {
        if isPunct(token, ";") { try advance() }
    }

    /// `function [*] [name] (…) {…}`: its name, and whether its body calls `X.y("alr", "yes")` as a statement of its
    /// own, which marks the URL scrambler.
    private mutating func function() throws -> (name: JSToken?, marked: Bool) {
        try advance()
        if isPunct(token, "*") { try advance() }
        var name: JSToken?
        if token.kind == .identifier {
            name = token
            try advance()
        }
        guard isPunct(token, "(") else { throw JSTokenizer.malformed }
        try skipBalanced()
        guard isPunct(token, "{") else { throw JSTokenizer.malformed }
        try advance()
        var depth = 1
        var marked = false
        // How much of the marker the body's current statement spells, nil once it differs.
        var spelt: Int? = 0
        while depth > 0 {
            guard token.kind != .end else { throw JSTokenizer.malformed }
            depth += Int(token.nesting)
            let isSemicolon = depth == 1 && isPunct(token, ";")
            if spelt == Self.markerLength, isSemicolon || depth == 0 { marked = true }
            if isSemicolon || depth == 1 && isPunct(token, "}") {
                spelt = 0
            } else if let count = spelt {
                spelt = isMarker(token, at: count) ? count + 1 : nil
            }
            try advance()
        }
        return (name, marked)
    }

    private static let markerLength = 8

    /// Whether `token` is the marker's `index`th, of `X.y("alr","yes")`.
    private func isMarker(_ token: JSToken, at index: Int) -> Bool {
        switch index {
        case 0: token.kind == .identifier && !isWord(token, .this) && !isWord(token, .super)
        case 1: isPunct(token, ".")
        case 2: token.kind == .identifier
        case 3: isPunct(token, "(")
        case 4: isString(token, "alr")
        case 5: isPunct(token, ",")
        case 6: isString(token, "yes")
        case 7: isPunct(token, ")")
        default: false
        }
    }

    /// `class [name] [extends …] {…}`.
    private mutating func classDeclaration() throws -> JSToken? {
        try advance()
        var name: JSToken?
        if token.kind == .identifier, !isWord(token, .extends) {
            name = token
            try advance()
        }
        var depth = 0
        while !(depth == 0 && isPunct(token, "{")) {
            guard token.kind != .end else { throw JSTokenizer.malformed }
            if isOpening(token) { depth += 1 }
            if isClosing(token) { depth -= 1 }
            try advance()
        }
        try skipBalanced()
        return name
    }

    /// Up to a `;`, a `,` with `stopAtComma`, the enclosing bracket closing, or a line break where JavaScript inserts
    /// a semicolon. `continuing` when its start has been read.
    private mutating func expression(stopAtComma: Bool, continuing: Bool) throws {
        var depth = 0
        var previous = continuing ? last : nil
        while token.kind != .end {
            if depth == 0, atExpressionEnd(stopAtComma: stopAtComma, previous: previous) { return }
            if isOpening(token) { depth += 1 }
            if isClosing(token) { depth -= 1 }
            previous = token
            try advance()
        }
        guard depth == 0 else { throw JSTokenizer.malformed }
    }

    private func atExpressionEnd(stopAtComma: Bool, previous: JSToken?) -> Bool {
        if token.kind == .end || isPunct(token, ";") || isClosing(token) || stopAtComma && isPunct(token, ",") {
            return true
        }
        guard token.newlineBefore, let previous else { return false }
        return endsExpression(previous) && startsStatement(token)
    }

    mutating func skipBalanced() throws {
        guard isOpening(token) else { throw JSTokenizer.malformed }
        var depth = 0
        repeat {
            guard token.kind != .end else { throw JSTokenizer.malformed }
            if isOpening(token) { depth += 1 }
            if isClosing(token) { depth -= 1 }
            try advance()
        } while depth > 0
    }

    // MARK: Tokens

    func text(_ token: JSToken) -> String {
        token.text(in: source)
    }

    func isPunct(_ token: JSToken, _ c: Unicode.Scalar) -> Bool {
        token.isPunct(c, in: source)
    }

    func isWord(_ token: JSToken, _ word: Word) -> Bool {
        token.isWord(word, in: source)
    }

    func isOpening(_ token: JSToken) -> Bool {
        token.nesting > 0
    }

    func isClosing(_ token: JSToken) -> Bool {
        token.nesting < 0
    }

    /// `"value"` or `'value'`, written without escapes.
    private func isString(_ token: JSToken, _ value: String) -> Bool {
        token.kind == .string && source[(token.start + 1)..<(token.end - 1)].elementsEqual(value.utf8)
    }

    /// `=` and the compound assignments, not comparisons or `=>`.
    private func isAssignmentOperator(_ token: JSToken) -> Bool {
        guard token.kind == .punctuator, source[token.end - 1] == UInt8(ascii: "=") else { return false }
        let first = source[token.start], length = token.end - token.start
        return length == 1 || first != UInt8(ascii: "=") && first != UInt8(ascii: "!")
            && !(length == 2 && (first == UInt8(ascii: "<") || first == UInt8(ascii: ">")))
    }

    private func endsExpression(_ token: JSToken) -> Bool {
        switch token.kind {
        case .number, .string, .regex, .template, .templateTail: return true
        case .identifier: return !Word.operators.contains { isWord(token, $0) }
        case .punctuator: return isPunct(token, ")") || isPunct(token, "]") || isPunct(token, "}") || isIncrement(token)
        default: return false
        }
    }

    /// A token that can't carry on the expression before it across a line break, so JavaScript ends the statement
    /// there.
    private func startsStatement(_ token: JSToken) -> Bool {
        switch token.kind {
        case .number, .string: return true
        case .identifier: return !isWord(token, .in) && !isWord(token, .instanceof)
        case .punctuator: return isIncrement(token)
        default: return false
        }
    }

    private func isIncrement(_ token: JSToken) -> Bool {
        token.kind == .punctuator && token.end - token.start == 2 && source[token.start + 1] == source[token.start]
            && (source[token.start] == UInt8(ascii: "+") || source[token.start] == UInt8(ascii: "-"))
    }
}
