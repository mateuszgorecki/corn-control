#if os(Linux)
import Foundation

/// Just enough of the shell's syntax to read a launcher script, never to run it: the script's simple commands, each
/// with the places it sits in (`Frame`), so the reading can accept a few shapes and call every other one unknown.
/// What isn't parsed (here-documents, backquotes, process substitution, `select`, arithmetic that might be commands,
/// …) makes the whole script unsupported.
enum ShellText {
    /// A piece of a word.
    enum Part: Hashable {
        case text(String)
        case variable(String)
        /// A command substitution's text, `$(…)`.
        case command(String)
        /// Any other expansion (`${x:-y}`, `$1`, `$#`, `$((…))`): its value is never worked out.
        case other
        /// `$@` or `$*`.
        case arguments
    }

    typealias Word = [Part]

    /// A place a command sits in.
    enum Frame: Hashable {
        /// One of an `&&`/`||` list of more than one.
        case list
        case pipeline
        case background
        /// An `if`, `elif`, `while` or `until` condition.
        case condition
        /// An `if`'s `then` branch: `plain` when the `if` has no `elif` or `else`; `checked` are the variables its
        /// condition tests with `-x`.
        case then(plain: Bool, checked: Set<String>)
        /// An `elif` or `else` branch.
        case otherBranch
        case loop
        case caseArm
        /// `{ }` or `( )`.
        case group
        case function
        case substitution
    }

    /// A script's commands, its functions, and why it can't be read with certainty.
    struct Script {
        var commands: [Command] = []
        var functions: Set<String> = []
        var unsupported: String?

        init(_ text: String) {
            let (tokens, why) = ShellText.tokens(text)
            if let why {
                unsupported = why
                return
            }
            var parser = Parser(tokens: tokens)
            parser.list([], until: [])
            if parser.p < tokens.count { parser.refuse() }
            commands = parser.commands
            functions = parser.functions
            unsupported = parser.unsupported
        }
    }

    /// One simple command, and where it sits.
    struct Command: Hashable {
        var words: [Word]
        var frames: [Frame] = []

        /// Shell builtins and words that start no program (`exec` here only when it just redirects).
        static let builtins: Set<String> = [
            ":", "true", "false", "echo", "printf", "test", "[", "[[", "((", "for", "case", "set", "unset", "local",
            "declare", "typeset", "readonly", "export", "shift", "return", "exit", "break", "continue", "read", "cd",
            "pwd", "getopts", "exec",
        ]

        /// Programs of the shared program folders that only read or print and start nothing.
        static let quietPrograms: Set<String> = [
            "dirname", "basename", "readlink", "realpath", "cat", "tr", "grep", "stat", "findmnt", "head", "tail", "cut",
            "wc", "id", "uname", "mkdir", "touch", "sleep",
        ]

        /// The words after leading assignments and `command`/`builtin`: the command's name and arguments.
        var named: ArraySlice<Word> {
            var rest = words.drop { Self.assigned($0) != nil }
            while let first = rest.first, first == [.text("command")] || first == [.text("builtin")] { rest = rest.dropFirst() }
            return rest
        }

        /// `NAME=value` words that make up the whole command.
        var assignments: [(String, Word)] {
            let all = words.compactMap(Self.assigned)
            return all.count == words.count ? all.filter { !$0.appends }.map { ($0.name, $0.value) } : []
        }

        /// Names set some other way: by builtins (`local`, `read`, `printf -v`, `for`, …), by `+=`, and by
        /// assignments in front of a command.
        var otherwiseSet: [String] {
            guard let first = named.first else { return words.compactMap(Self.assigned).filter(\.appends).map(\.name) }
            let prefix = words.prefix { Self.assigned($0) != nil }.compactMap { Self.assigned($0)?.name }
            guard first.count == 1, case let .text(t) = first[0] else { return prefix }
            switch t {
            case "local", "declare", "typeset", "export", "readonly", "read", "for", "unset", "mapfile", "readarray", "printf",
                 "getopts":
                return prefix + named.dropFirst().compactMap { word in
                    guard case let .text(w)? = word.first else { return nil }
                    let name = w.split(separator: "=", maxSplits: 1).first.map(String.init) ?? w
                    return name.hasSuffix("+") ? String(name.dropLast()) : name
                }
            default: return prefix
            }
        }

        /// The words after `exec` (and its `-a NAME`, `-c`, `-l` switches), when the command is an `exec`.
        var execWords: [Word]? {
            var rest = named
            guard rest.first == [.text("exec")] else { return nil }
            rest = rest.dropFirst()
            while let next = rest.first, case let .text(t)? = next.first, next.count == 1, t.hasPrefix("-") {
                rest = rest.dropFirst()
                if t.contains("a") { rest = rest.dropFirst() }
            }
            return Array(rest)
        }

        /// The program and arguments of an `exec` that starts a program, without its redirections; `nil` for any
        /// other command, and for an `exec` that only redirects (`exec >/dev/null 2>&1`).
        var programWords: [Word]? {
            guard let words = execWords else { return nil }
            let kept = Self.withoutRedirections(words)
            return kept.isEmpty ? nil : kept
        }

        /// `words` without redirections (`2>/dev/null`, `> log`, `>&2`).
        static func withoutRedirections(_ words: [Word]) -> [Word] {
            var out: [Word] = []
            var skipNext = false
            for word in words {
                if skipNext { skipNext = false; continue }
                guard case let .text(t)? = word.first else { out.append(word); continue }
                let op = t.drop(while: \.isNumber)
                guard let symbol = ["&>>", "&>", ">>", ">&", "<&", ">|", "<>", ">", "<"].first(where: { op.hasPrefix($0) }) else {
                    out.append(word)
                    continue
                }
                skipNext = op.count == symbol.count && word.count == 1
            }
            return out
        }

        /// A `NAME=value` or `NAME+=value` word.
        static func assigned(_ word: Word) -> (name: String, appends: Bool, value: Word)? {
            guard case let .text(t)? = word.first, let eq = t.firstIndex(of: "=") else { return nil }
            var name = t[..<eq]
            let appends = name.hasSuffix("+")
            if appends { name = name.dropLast() }
            guard let head = name.first, head == "_" || head.isLetter,
                  name.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) else { return nil }
            let after = String(t[t.index(after: eq)...])
            return (String(name), appends, (after.isEmpty ? [] : [.text(after)]) + word.dropFirst())
        }
    }

    /// A word or an operator (`&&`, `||`, `|`, `&`, `;`, `;;`, `(`, `)`, `((`, a newline).
    enum Token: Hashable {
        case word(Word)
        case op(String)
    }

    /// Reads a token list into commands with their places.
    struct Parser {
        var tokens: [Token]
        var p = 0
        var commands: [Command] = []
        var functions: Set<String> = []
        var unsupported: String?

        var current: Token? { p < tokens.count ? tokens[p] : nil }

        func isOp(_ op: String) -> Bool { current == .op(op) }

        /// The current token when it is a word of plain text: only such a word can be a reserved word.
        var keyword: String? {
            guard case let .word(w)? = current, w.count == 1, case let .text(t) = w[0] else { return nil }
            return t
        }

        mutating func refuse(_ why: String = "it is written in a way the reading doesn't follow") {
            unsupported = unsupported ?? why
            p = tokens.count
        }

        mutating func expect(_ word: String) {
            if keyword == word { p += 1 } else { refuse() }
        }

        mutating func skipNewlines() {
            while isOp("\n") { p += 1 }
        }

        /// Commands up to one of `ends`, a `)` or a `case` arm's end.
        mutating func list(_ frames: [Frame], until ends: Set<String>) {
            while unsupported == nil {
                while isOp("\n") || isOp(";") { p += 1 }
                guard let token = current else { return }
                if case let .op(op) = token, [")", ";;", ";&", ";;&"].contains(op) { return }
                if let k = keyword, ends.contains(k) { return }
                let before = p
                andOr(frames)
                if p == before { refuse() }
            }
        }

        mutating func andOr(_ frames: [Frame]) {
            let start = commands.count
            var count = 0
            repeat {
                if count > 0 {
                    p += 1
                    skipNewlines()
                }
                pipeline(frames)
                count += 1
            } while isOp("&&") || isOp("||")
            var marks: [Frame] = count > 1 ? [.list] : []
            if isOp("&") {
                p += 1
                marks.append(.background)
            }
            mark(from: start, marks)
        }

        mutating func pipeline(_ frames: [Frame]) {
            while keyword == "!" || keyword == "time" { p += 1 }
            let start = commands.count
            var count = 0
            repeat {
                if count > 0 {
                    p += 1
                    skipNewlines()
                }
                command(frames)
                count += 1
            } while isOp("|")
            if count > 1 { mark(from: start, [.pipeline]) }
        }

        mutating func mark(from start: Int, _ marks: [Frame]) {
            guard !marks.isEmpty else { return }
            for k in start ..< commands.count { commands[k].frames += marks }
        }

        mutating func command(_ frames: [Frame]) {
            guard unsupported == nil, let token = current else { return }
            switch token {
            case .op("("):
                p += 1
                list(frames + [.group], until: [])
                if isOp(")") { p += 1 } else { refuse() }
            case .op("(("):
                p += 1
                add([[.text("((")]], frames)
            case .op:
                refuse()
            case let .word(w):
                switch keyword {
                case "if": ifClause(frames)
                case "while", "until":
                    p += 1
                    list(frames + [.loop, .condition], until: ["do"])
                    expect("do")
                    list(frames + [.loop], until: ["done"])
                    expect("done")
                case "for": forClause(frames)
                case "case": caseClause(frames)
                case "{":
                    p += 1
                    list(frames + [.group], until: ["}"])
                    expect("}")
                case "[[": test(frames)
                case "function":
                    p += 1
                    function(frames)
                    return
                case "then", "elif", "else", "fi", "do", "done", "esac", "}", "select", "coproc":
                    refuse()
                default:
                    if w.count == 1, case let .text(t) = w[0], t.count > 2, t.hasSuffix("()") {
                        function(frames)
                    } else {
                        simple(frames)
                    }
                    return
                }
            }
            redirections(frames)
        }

        mutating func simple(_ frames: [Frame]) {
            var words: [Word] = []
            while case let .word(w)? = current {
                words.append(w)
                p += 1
            }
            if isOp("(") || isOp("((") { return refuse() }
            add(words, frames)
        }

        /// Redirections after a compound command (`} >&2`); nothing else may follow one.
        mutating func redirections(_ frames: [Frame]) {
            var words: [Word] = []
            while case let .word(w)? = current {
                words.append(w)
                p += 1
            }
            guard !words.isEmpty else { return }
            guard Command.withoutRedirections(words).isEmpty else { return refuse() }
            if words.contains(where: { $0.contains { if case .command = $0 { true } else { false } } }) {
                add([[.text(":")]] + words, frames)
            }
        }

        mutating func ifClause(_ frames: [Frame]) {
            p += 1
            let start = commands.count
            list(frames + [.condition], until: ["then"])
            var checked: Set<String> = []
            for command in commands[start...] {
                for (word, next) in zip(command.words, command.words.dropFirst()) where word == [.text("-x")] {
                    if next.count == 1, case let .variable(name) = next[0] { checked.insert(name) }
                }
            }
            expect("then")
            let thenStart = commands.count
            list(frames + [.then(plain: true, checked: checked)], until: ["elif", "else", "fi"])
            let thenEnd = commands.count
            var plain = true
            while keyword == "elif" {
                plain = false
                p += 1
                list(frames + [.otherBranch, .condition], until: ["then"])
                expect("then")
                list(frames + [.otherBranch], until: ["elif", "else", "fi"])
            }
            if keyword == "else" {
                plain = false
                p += 1
                list(frames + [.otherBranch], until: ["fi"])
            }
            expect("fi")
            guard !plain, unsupported == nil else { return }
            for k in thenStart ..< thenEnd { commands[k].frames[frames.count] = .then(plain: false, checked: checked) }
        }

        mutating func forClause(_ frames: [Frame]) {
            p += 1
            if isOp("((") {
                p += 1
            } else {
                var words: [Word] = [[.text("for")]]
                while case let .word(w)? = current {
                    words.append(w)
                    p += 1
                }
                add(words, frames + [.loop])
            }
            while isOp(";") || isOp("\n") { p += 1 }
            expect("do")
            list(frames + [.loop], until: ["done"])
            expect("done")
        }

        mutating func caseClause(_ frames: [Frame]) {
            p += 1
            guard case let .word(subject)? = current else { return refuse() }
            p += 1
            add([[.text("case")], subject], frames)
            skipNewlines()
            expect("in")
            while unsupported == nil {
                skipNewlines()
                if keyword == "esac" { p += 1; return }
                if isOp("(") { p += 1 }
                // Patterns, separated by `|`, up to `)`; one that runs a command isn't read.
                repeat {
                    if isOp("|") { p += 1 }
                    guard case let .word(pattern)? = current else { return refuse() }
                    if pattern.contains(where: { if case .command = $0 { true } else { false } }) { return refuse() }
                    p += 1
                } while isOp("|")
                guard isOp(")") else { return refuse() }
                p += 1
                list(frames + [.caseArm], until: ["esac"])
                if isOp(";;") || isOp(";&") || isOp(";;&") { p += 1 }
            }
        }

        /// `[[ … ]]`: its words, operators within it skipped.
        mutating func test(_ frames: [Frame]) {
            p += 1
            var words: [Word] = [[.text("[[")]]
            while let token = current, keyword != "]]" {
                if case let .word(w) = token { words.append(w) }
                p += 1
            }
            expect("]]")
            add(words, frames)
        }

        /// A function's definition, from its name (`name()` or `function name`): its body's commands are in it.
        mutating func function(_ frames: [Frame]) {
            guard let word = keyword else { return refuse() }
            p += 1
            let name = word.hasSuffix("()") ? String(word.dropLast(2)) : word
            if Command.builtins.contains(name) || Command.quietPrograms.contains(name) || ["command", "builtin"].contains(name) {
                return refuse("it defines a function named \(name)")
            }
            functions.insert(name)
            skipNewlines()
            command(frames + [.function])
        }

        /// Adds a command, then the commands of its command substitutions.
        mutating func add(_ words: [Word], _ frames: [Frame]) {
            commands.append(Command(words: words, frames: frames))
            for word in words {
                for case let .command(text) in word {
                    let (tokens, why) = ShellText.tokens(text)
                    if let why { return refuse(why) }
                    var inner = Parser(tokens: tokens)
                    inner.list(frames + [.substitution], until: [])
                    if inner.p < tokens.count { inner.refuse() }
                    if let why = inner.unsupported { return refuse(why) }
                    commands += inner.commands
                    functions.formUnion(inner.functions)
                }
            }
        }
    }

    /// The tokens of a script, or why it can't be read with certainty (a here-document, backquotes, …).
    static func tokens(_ text: String) -> ([Token], String?) {
        var tokens: [Token] = []
        var word: Word = []
        var started = false
        var literal = ""
        var unsupported: String?
        let chars = Array(text)
        var i = 0
        func flushText() {
            if !literal.isEmpty { word.append(.text(literal)); literal = "" }
        }
        func endWord() {
            flushText()
            if started { tokens.append(.word(merged(word))) }
            word = []
            started = false
        }
        func op(_ op: String) {
            endWord()
            tokens.append(.op(op))
            i += op == "\n" ? 1 : op.count
        }
        func refuse(_ why: String) { unsupported = unsupported ?? why }
        /// The index of the `)` that closes the `(` at `open`, past quotes and nested substitutions.
        func closing(_ open: Int) -> Int {
            var j = open + 1
            var depth = 1
            while j < chars.count {
                switch chars[j] {
                case "\\": j += 1
                case "'":
                    j += 1
                    while j < chars.count, chars[j] != "'" { j += 1 }
                case "\"": j = closingQuote(j)
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 { return j }
                default: break
                }
                j += 1
            }
            return chars.count
        }
        /// The index of the `"` that closes the one at `open`.
        func closingQuote(_ open: Int) -> Int {
            var j = open + 1
            while j < chars.count, chars[j] != "\"" {
                if chars[j] == "\\" {
                    j += 2
                } else if chars[j] == "$", j + 1 < chars.count, chars[j + 1] == "(" {
                    j = closing(j + 1) + 1
                } else {
                    j += 1
                }
            }
            return j
        }
        /// Reads `$…` at `i` (the `$`), into `word`.
        func dollar(quoted: Bool) {
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if next == "(" {
                let j = closing(i + 1)
                flushText()
                let inside = String(chars[(i + 2) ..< min(j, chars.count)])
                if inside.hasPrefix("("), inside.hasSuffix(")") {
                    if !isArithmetic(String(inside.dropFirst().dropLast())) { refuse("it holds arithmetic that isn't read") }
                    word.append(.other)
                } else {
                    word.append(.command(inside))
                }
                i = j + 1
                return
            }
            if next == "{" {
                var j = i + 2
                var depth = 1
                while j < chars.count {
                    if chars[j] == "{" { depth += 1 }
                    if chars[j] == "}" { depth -= 1; if depth == 0 { break } }
                    j += 1
                }
                let inside = String(chars[(i + 2) ..< min(j, chars.count)])
                flushText()
                if inside == "@" || inside == "*" {
                    word.append(.arguments)
                } else if !inside.isEmpty, inside.allSatisfy({ $0 == "_" || $0.isLetter || $0.isNumber }) {
                    word.append(.variable(inside))
                } else {
                    if inside.contains("$(") || inside.contains("`") { refuse("it runs commands inside ${…}") }
                    if inside.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:?="#, options: .regularExpression) != nil {
                        refuse("it sets a variable inside ${…}")
                    }
                    word.append(.other)
                }
                i = j + 1
                return
            }
            if next == "'", !quoted {
                // `$'…'`: text with escapes, kept as written.
                var j = i + 2
                while j < chars.count, chars[j] != "'" { j += chars[j] == "\\" ? 2 : 1 }
                literal += String(chars[min(i + 2, chars.count) ..< min(j, chars.count)])
                i = j + 1
                return
            }
            if next == "@" || next == "*" {
                flushText()
                word.append(.arguments)
                i += 2
                return
            }
            var j = i + 1
            if j < chars.count, chars[j].isNumber || "#?$!-".contains(chars[j]) {
                flushText()
                word.append(.other)
                i = j + 1
                return
            }
            while j < chars.count, chars[j] == "_" || chars[j].isLetter || chars[j].isNumber { j += 1 }
            if j == i + 1 {
                literal.append("$")
                i += 1
                return
            }
            flushText()
            word.append(.variable(String(chars[(i + 1) ..< j])))
            i = j
        }
        while i < chars.count, unsupported == nil {
            let c = chars[i]
            let next: Character = i + 1 < chars.count ? chars[i + 1] : " "
            switch c {
            case "\\":
                if next == "\n" { i += 2; continue }
                if i + 1 < chars.count { literal.append(next) }
                started = true
                i += 2
            case "'":
                started = true
                var j = i + 1
                while j < chars.count, chars[j] != "'" { j += 1 }
                literal += String(chars[(i + 1) ..< min(j, chars.count)])
                i = j + 1
            case "\"":
                started = true
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        literal.append(chars[i + 1])
                        i += 2
                    } else if chars[i] == "$" {
                        dollar(quoted: true)
                    } else {
                        if chars[i] == "`" { refuse("it runs commands in backquotes") }
                        literal.append(chars[i])
                        i += 1
                    }
                }
                i += 1
            case "$":
                started = true
                dollar(quoted: false)
            case "`":
                refuse("it runs commands in backquotes")
            case "<" where next == "<":
                // A here-document's text (and a here-string's) would be read as commands.
                refuse("it holds a here-document, whose text isn't read")
            case "<" where next == "(", ">" where next == "(":
                refuse("it runs commands in a process substitution")
            case "#" where !started:
                while i < chars.count, chars[i] != "\n" { i += 1 }
            case " ", "\t":
                endWord()
                i += 1
            case "&" where literal.hasSuffix(">") || literal.hasSuffix("<") || next == ">", "|" where literal.hasSuffix(">"):
                // Part of a redirection: `>&2`, `2>&1`, `&>/dev/null`, `>|`.
                started = true
                literal.append(c)
                i += 1
            case "|": op(next == "|" ? "||" : "|"); if next == "&" { i += 1 }
            case "&": op(next == "&" ? "&&" : "&")
            case ";":
                let after: Character = i + 2 < chars.count ? chars[i + 2] : " "
                op(next == ";" ? (after == "&" ? ";;&" : ";;") : next == "&" ? ";&" : ";")
            case "\n": op("\n")
            case "(" where started && literal.hasSuffix("="):
                // `name=(…)`: an array, kept as text; one that runs commands isn't read.
                let j = closing(i)
                let array = String(chars[i ..< min(j + 1, chars.count)])
                if array.contains("$(") || array.contains("`") { refuse("it runs commands in an array") }
                literal += array
                i = j + 1
            case "(":
                var j = i + 1
                while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                if j < chars.count, chars[j] == ")", started || { if case .word = tokens.last { true } else { false } }() {
                    // `name ()`: a function's header, kept on its name as `name()`.
                    endWord()
                    if case let .word(name)? = tokens.last { tokens[tokens.count - 1] = .word(merged(name + [.text("()")])) }
                    i = j + 1
                } else if !started, next == "(" {
                    // `((…))`: arithmetic, read only when it is one for sure.
                    let end = closing(i + 1)
                    guard end + 1 < chars.count, chars[end + 1] == ")", isArithmetic(String(chars[(i + 2) ..< end])) else {
                        refuse("it holds arithmetic that isn't read")
                        continue
                    }
                    op("((")
                    i = end + 2
                } else {
                    op("(")
                }
            case ")": op(")")
            default:
                started = true
                literal.append(c)
                i += 1
            }
        }
        endWord()
        return (tokens, unsupported)
    }

    /// Whether `text` is an arithmetic expression of numbers, variables, operators and parentheses that sets no
    /// variable: anything else between `((` and `))` the shell may run as commands.
    static func isArithmetic(_ text: String) -> Bool {
        guard !text.contains("++"), !text.contains("--"), !text.contains("$("), !text.contains("`") else { return false }
        let binary = ["**", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+", "-", "*", "/", "%", "<", ">", "&", "^", "|",
                      "?", ":", ","]
        let chars = Array(text)
        var i = 0
        var depth = 0
        var operand = true
        func isOperand(_ c: Character) -> Bool { c.isLetter || c.isNumber || "_$#@{}".contains(c) }
        while i < chars.count {
            let c = chars[i]
            if c == " " || c == "\t" {
                i += 1
            } else if c == "(" {
                guard operand else { return false }
                depth += 1
                i += 1
            } else if c == ")" {
                guard !operand, depth > 0 else { return false }
                depth -= 1
                i += 1
            } else if isOperand(c) {
                guard operand else { return false }
                while i < chars.count, isOperand(chars[i]) { i += 1 }
                operand = false
            } else if operand, "!~+-".contains(c) {
                i += 1
            } else {
                let rest = String(chars[i...])
                guard !operand, let op = binary.first(where: { rest.hasPrefix($0) }) else { return false }
                i += op.count
                operand = true
            }
        }
        return !operand && depth == 0
    }

    /// Joins neighbouring text parts.
    static func merged(_ word: Word) -> Word {
        var out: Word = []
        for part in word {
            if case let .text(t) = part, case let .text(before)? = out.last {
                out[out.count - 1] = .text(before + t)
            } else {
                out.append(part)
            }
        }
        return out
    }

    /// Which folder a command substitution gives.
    enum Folder { case resolved, invoked }

    /// The script's own folder, when `command` (a command substitution's text) only works it out from the script's
    /// path (`dirname "$0"`, `dirname "$(readlink -f "${BASH_SOURCE[0]}")"`, `cd "$(dirname "$0")" && pwd`): with
    /// symlinks resolved when it uses `readlink`, `realpath` or `pwd -P`.
    static func scriptFolder(_ command: String) -> Folder? {
        let allowed: Set<String> = ["dirname", "readlink", "realpath", "-f", "-e", "-m", "--", "cd", "pwd", "-P", "&&",
                                    "CDPATH=", "$0", "${0}", "$BASH_SOURCE", "${BASH_SOURCE}", "${BASH_SOURCE[0]}"]
        let selves: Set<String> = ["$0", "${0}", "$BASH_SOURCE", "${BASH_SOURCE}", "${BASH_SOURCE[0]}"]
        let cleaned = command.replacingOccurrences(of: "$(", with: " ").replacingOccurrences(of: ")", with: " ")
            .replacingOccurrences(of: "\"", with: " ").replacingOccurrences(of: "'", with: " ")
        let tokens = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.contains("dirname"), tokens.contains(where: selves.contains), tokens.allSatisfy(allowed.contains),
              tokens.filter(selves.contains).count == 1 else { return nil }
        return tokens.contains("readlink") || tokens.contains("realpath") || tokens.contains("-P") ? .resolved : .invoked
    }
}
#endif
