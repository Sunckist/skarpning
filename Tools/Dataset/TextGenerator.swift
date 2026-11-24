import Foundation

/// Generates random but plausible screen text: source code in several
/// styles, prose, chat messages and log output. The text only has to look
/// like real text to the network, so the vocabulary is small and the
/// grammar loose, but the character statistics (letters, digits,
/// punctuation, indentation, line lengths) should be realistic.
enum TokenRole {
    case plain, keyword, type, function, string, number, comment, punctuation
}

struct Token {
    var text: String
    var role: TokenRole
}

typealias TokenLine = [Token]

struct TextGenerator {
    var random: SeededRandom

    // MARK: - Vocabulary

    static let words = """
        account active add address after all amount api app apply array async auth balance base batch before body \
        bool buffer build cache call cancel case change channel check child client close code config connect \
        context count create current customer data date debug default delete delta device diff done download \
        draft due email empty end entry error event exists expected export factor fetch field file filter find \
        first flag flow format frame from group handle hash header height history host id image import index \
        info input instance invoice item job json key kind label last layout length level limit line link list \
        load local lock log login main manager map mark match max member message meta method min mode model \
        name next node note number offset open order output owner page paid params parent parse path payload \
        payment pending period plan point policy port position price primary profile project query queue range \
        rate read reader record ref region release remote remove render report request required reset resolve \
        response result retry return role root row rule run scale schema scope score search secret section \
        select send service session settings shape size skip sort source span start state status step store \
        stream string style summary sync system table tag target task team tenant test text thread time \
        timeout token total trace track type unit update upload url user valid value version view width window \
        worker write zone
        """.split(separator: " ").map(String.init)

    static let proseWords = """
        the of and to in is that for it as was with be by on not he this are or his from at which but have an \
        they you were her she there been one all we their has would when if so no will more can out up about \
        into them than only other new some could time these two may first then do any like my now over such \
        our man me even most made after also did many before must through back years where much your way well \
        down should because each just those people how too little state good very make world still own see \
        work long get here between both life being under never day same another know while last might us \
        great old year off come since against go came right used take three meeting release customer team \
        deploy issue review change support build update service question answer week today tomorrow problem
        """.split(separator: " ").map(String.init)

    static let swedishWords = """
        och att det som för på är med inte en till av om så men har kan ska också från när alla vill här där \
        måste bara efter över åtgärd ändring förändring ärende översikt säkerhet användare möte fråga svar \
        kund leverans tjänst miljö version fel lösning vecka idag imorgon ansvar beslut förslag också läsa \
        skriva sätt även redan tänker behöver gärna nästa första område räkning betalning förfallodag \
        år äldre öppen återställ ändå önskemål överföring äger åter ökning öka återkoppling ärendet \
        överens åtkomst ännu öppna ändra
        """.split(separator: " ").map(String.init)

    static let names = [
        "Anna", "Erik", "Maria", "Johan", "Sara", "Lars", "Emma", "Karl", "Ida", "Oskar", "Lina", "Nils",
        "Alex", "Sam", "Priya", "Chen", "Maja", "Omar", "Elin", "Jonas", "Fatima", "Mikael", "Hanna", "Viktor",
        "Åsa", "Åke", "Björn", "Göran", "Märta", "Örjan", "Jörgen", "Mårten",
    ]

    // MARK: - Basic pieces

    mutating func word() -> String { random.pick(Self.words) }

    mutating func camel(_ parts: Int? = nil) -> String {
        let count = parts ?? Int.random(in: 1...3, using: &random)
        let words = (0..<count).map { _ in word() }
        return words[0] + words.dropFirst().map(\.capitalized).joined()
    }

    mutating func pascal() -> String {
        (0..<Int.random(in: 1...3, using: &random)).map { _ in word().capitalized }.joined()
    }

    mutating func snake() -> String {
        (0..<Int.random(in: 1...3, using: &random)).map { _ in word() }.joined(separator: "_")
    }

    mutating func number() -> String {
        switch Int.random(in: 0..<6, using: &random) {
        case 0: String(Int.random(in: 0...9, using: &random))
        case 1: String(Int.random(in: 10...999, using: &random))
        case 2: String(Int.random(in: 1000...99999, using: &random))
        case 3: String(format: "%.2f", Double.random(in: 0...1000, using: &random))
        case 4: "0x" + String(Int.random(in: 0...0xFFFF, using: &random), radix: 16, uppercase: random.chance(0.5))
        default: String(Int.random(in: 1...64, using: &random))
        }
    }

    /// An amount in euros, written the ways invoices, price lists and chats
    /// do: "1 250,00 €", "€12.99", "EUR 49".
    mutating func amount() -> String {
        let value = Double.random(in: 0...2000, using: &random) * (random.chance(0.2) ? 100 : 1)
        let whole = Int(value)
        let cents = String(format: "%02d", Int((value - Double(whole)) * 100))
        func grouped(_ separator: String) -> String {
            var digits = String(whole)
            var groups: [String] = []
            while digits.count > 3 {
                groups.insert(String(digits.suffix(3)), at: 0)
                digits.removeLast(3)
            }
            return ([digits] + groups).joined(separator: separator)
        }
        switch Int.random(in: 0..<7, using: &random) {
        case 0: return grouped(" ") + "," + cents + " €"
        case 1: return grouped("\u{202F}") + "," + cents + "\u{00A0}€"
        case 2: return "€" + grouped(",") + "." + cents
        case 3: return "€ " + String(whole)
        case 4: return String(whole) + " €"
        case 5: return String(whole) + "€"
        default: return random.pick(["EUR ", "€"]) + grouped(random.pick([",", ".", " "]))
        }
    }

    /// Words with letters from other European languages, as in names and
    /// places.
    static let foreignWords = ["Müller", "José", "Søren", "François", "Zoë", "Ægir", "Łukasz", "Çelik",
                               "naïve", "café", "résumé", "Straße", "Gödel", "Peña", "Øresund", "Dvořák"]

    /// Typography, units, symbols and other currencies, which are common in
    /// documents and chats but rare in code.
    mutating func symbolPhrase() -> String {
        let n = Int.random(in: 1...99, using: &random)
        let m = Int.random(in: 1...99, using: &random)
        return random.pick([
            "\(n)–\(n + m)", "—", "…", "“\(word())”", "‘\(word())’", "«\(word())»", "„\(word())“", "•",
            "\(n) °C", "\(n)°", "±\(n)", "\(n) × \(m)", "\(n) ÷ \(m)", "≈ \(n) %", "≤ \(n)", "≥ \(n)", "≠",
            "\(n) µs", "\(n) m²", "\(n) m³", "\(n) ‰", "½", "¼", "¾",
            "→", "←", "↑", "↓", "⇒", "↔",
            "£\(n)", "$\(n).\(m)", "¥\(n * 100)", "\(n) kr", "\(n):-",
            "§ \(n)", "©", "®", "™", "№ \(n)", "✓", "✗", "★", "†",
            random.pick(Self.foreignWords),
        ])
    }

    /// A sentence in English or, without `swedish`, sometimes in Swedish, as
    /// in comments and messages of Swedish teams.
    mutating func sentence(words count: Int, swedish: Bool? = nil) -> String {
        let vocabulary = (swedish ?? random.chance(0.2)) ? Self.swedishWords : Self.proseWords
        var words: [String] = []
        for index in 0..<count {
            var word: String
            if random.chance(0.03) {
                word = symbolPhrase()
            } else if random.chance(0.03) {
                word = amount()
            } else if random.chance(0.05) {
                word = number()
            } else if random.chance(0.04) {
                word = random.pick(Self.names)
            } else if random.chance(0.03) {
                word = "`\(camel())`"
            } else {
                word = random.pick(vocabulary)
            }
            if index == 0 { word = word.prefix(1).uppercased() + word.dropFirst() }
            if index < count - 1, random.chance(0.06) { word += "," }
            words.append(word)
        }
        return words.joined(separator: " ") + random.pick([".", ".", ".", ".", "?", "!", ":"])
    }

    // MARK: - Code

    enum CodeStyle: CaseIterable {
        case braces, python, yaml, json, sql, shell
    }

    mutating func code(lines count: Int, style: CodeStyle) -> [TokenLine] {
        switch style {
        case .braces: braces(count)
        case .python: python(count)
        case .yaml: yaml(count)
        case .json: json(count)
        case .sql: sql(count)
        case .shell: shell(count)
        }
    }

    private static let braceKeywords = ["val", "var", "let", "const", "final", "private", "public", "fun",
                                        "func", "def", "return", "if", "else", "for", "while", "class",
                                        "struct", "override", "suspend", "static", "async", "await", "new"]

    private mutating func expression(depth: Int = 0) -> [Token] {
        switch Int.random(in: 0..<(depth > 1 ? 4 : 7), using: &random) {
        case 0: return [Token(text: camel(), role: .plain)]
        case 1: return [Token(text: number(), role: .number)]
        case 2: return [Token(text: "\"\(sentence(words: Int.random(in: 1...5, using: &random)).dropLast())\"", role: .string)]
        case 3: return [Token(text: random.pick(["null", "true", "false", "this", "self", "nil"]), role: .keyword)]
        case 4:
            var tokens = [Token(text: camel(1) + ".", role: .plain), Token(text: camel(), role: .function),
                          Token(text: "(", role: .punctuation)]
            tokens += arguments(depth: depth + 1)
            tokens.append(Token(text: ")", role: .punctuation))
            return tokens
        case 5:
            var tokens = [Token(text: pascal(), role: .type), Token(text: "(", role: .punctuation)]
            tokens += arguments(depth: depth + 1)
            tokens.append(Token(text: ")", role: .punctuation))
            return tokens
        default:
            let op = random.pick([" + ", " - ", " * ", " / ", " == ", " != ", " < ", " >= ", " && ", " || ", " ?: "])
            return expression(depth: depth + 1) + [Token(text: op, role: .punctuation)] + expression(depth: depth + 1)
        }
    }

    private mutating func arguments(depth: Int) -> [Token] {
        let count = Int.random(in: 0...3, using: &random)
        var tokens: [Token] = []
        for index in 0..<count {
            if index > 0 { tokens.append(Token(text: ", ", role: .punctuation)) }
            tokens += expression(depth: depth)
        }
        return tokens
    }

    private mutating func comment(prefix: String) -> TokenLine {
        [Token(text: prefix + " " + sentence(words: Int.random(in: 3...12, using: &random)), role: .comment)]
    }

    private mutating func braces(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = []
        var indent = 0
        if random.chance(0.5) {
            for _ in 0..<Int.random(in: 1...5, using: &random) {
                lines.append([Token(text: "import ", role: .keyword),
                              Token(text: (0..<Int.random(in: 2...4, using: &random)).map { _ in word() }.joined(separator: ".")
                                    + "." + pascal(), role: .plain)])
            }
            lines.append([])
        }
        while lines.count < count {
            let pad = Token(text: String(repeating: " ", count: indent * 4), role: .plain)
            var line: TokenLine = [pad]
            let roll = Double.random(in: 0..<1, using: &random)
            if indent > 0, roll < 0.15 {
                indent -= 1
                line = [Token(text: String(repeating: " ", count: indent * 4) + "}", role: .punctuation)]
            } else if roll < 0.27, indent < 5 {
                let keyword = random.pick(["fun", "func", "private fun", "override fun", "public void", "suspend fun", "function"])
                line += [Token(text: keyword + " ", role: .keyword), Token(text: camel(), role: .function),
                         Token(text: "(", role: .punctuation)]
                for index in 0..<Int.random(in: 0...3, using: &random) {
                    if index > 0 { line.append(Token(text: ", ", role: .punctuation)) }
                    line += [Token(text: camel() + ": ", role: .plain), Token(text: pascal(), role: .type)]
                }
                line.append(Token(text: ") {", role: .punctuation))
                indent += 1
            } else if roll < 0.37, indent < 5 {
                line += [Token(text: random.pick(["if (", "while (", "for (", "} else if ("]), role: .keyword)]
                line += expression()
                line.append(Token(text: ") {", role: .punctuation))
                indent += 1
            } else if roll < 0.45 {
                line += comment(prefix: random.pick(["//", "//", "///", "/*", "#"]))
            } else if roll < 0.52 {
                line.append(Token(text: "return ", role: .keyword))
                line += expression()
            } else if roll < 0.57 {
                line = []
            } else if roll < 0.75 {
                line += [Token(text: random.pick(Self.braceKeywords) + " ", role: .keyword),
                         Token(text: camel(), role: .plain)]
                if random.chance(0.4) {
                    line += [Token(text: ": ", role: .punctuation), Token(text: pascal(), role: .type)]
                }
                line.append(Token(text: " = ", role: .punctuation))
                line += expression()
                if random.chance(0.3) { line.append(Token(text: ";", role: .punctuation)) }
            } else {
                line += expression(depth: 1)
                if random.chance(0.3) { line.append(Token(text: ";", role: .punctuation)) }
            }
            lines.append(line)
        }
        return lines
    }

    private mutating func python(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = []
        var indent = 0
        while lines.count < count {
            let pad = Token(text: String(repeating: " ", count: indent * 4), role: .plain)
            let roll = Double.random(in: 0..<1, using: &random)
            var line: TokenLine = [pad]
            if roll < 0.12 {
                indent = 0
                line = [Token(text: "def ", role: .keyword), Token(text: snake(), role: .function),
                        Token(text: "(" + (0..<Int.random(in: 0...3, using: &random)).map { _ in snake() }.joined(separator: ", ") + "):",
                              role: .punctuation)]
                indent = 1
            } else if roll < 0.22, indent < 4 {
                line += [Token(text: random.pick(["if ", "for item in ", "while ", "elif ", "with "]), role: .keyword)]
                line += expression(depth: 1)
                line.append(Token(text: ":", role: .punctuation))
                indent += 1
            } else if roll < 0.3 {
                line += comment(prefix: "#")
            } else if roll < 0.36 {
                line = []
                if indent > 1 { indent -= 1 }
            } else if roll < 0.44 {
                line.append(Token(text: "return ", role: .keyword))
                line += expression()
            } else {
                line += [Token(text: snake() + " = ", role: .plain)]
                line += expression()
            }
            lines.append(line)
        }
        return lines
    }

    private mutating func yaml(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = []
        var indent = 0
        while lines.count < count {
            let pad = String(repeating: "  ", count: indent)
            let roll = Double.random(in: 0..<1, using: &random)
            if roll < 0.2, indent < 4 {
                lines.append([Token(text: pad + snake() + ":", role: .keyword)])
                indent += 1
            } else if roll < 0.3 {
                indent = max(0, indent - 1)
                lines.append([Token(text: pad + "- ", role: .punctuation), Token(text: camel(), role: .string)])
            } else if roll < 0.35 {
                lines.append(comment(prefix: pad + "#"))
            } else {
                let value: Token = random.chance(0.5)
                    ? Token(text: number(), role: .number)
                    : Token(text: random.chance(0.5) ? "\"\(word())-\(word())\"" : camel(), role: .string)
                lines.append([Token(text: pad + camel() + ": ", role: .keyword), value])
                if random.chance(0.15) { indent = max(0, indent - 1) }
            }
        }
        return lines
    }

    private mutating func json(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = [[Token(text: "{", role: .punctuation)]]
        var indent = 1
        while lines.count < count - indent {
            let pad = String(repeating: "  ", count: indent)
            let roll = Double.random(in: 0..<1, using: &random)
            if roll < 0.15, indent < 5 {
                lines.append([Token(text: pad + "\"\(camel())\"", role: .keyword), Token(text: ": {", role: .punctuation)])
                indent += 1
            } else if roll < 0.25, indent > 1 {
                indent -= 1
                lines.append([Token(text: String(repeating: "  ", count: indent) + "},", role: .punctuation)])
            } else {
                let value: Token = random.chance(0.4)
                    ? Token(text: number(), role: .number)
                    : random.chance(0.2) ? Token(text: random.pick(["true", "false", "null"]), role: .keyword)
                    : Token(text: "\"\(sentence(words: Int.random(in: 1...4, using: &random)).dropLast())\"", role: .string)
                lines.append([Token(text: pad + "\"\(camel())\"", role: .keyword), Token(text: ": ", role: .punctuation),
                              value, Token(text: ",", role: .punctuation)])
            }
        }
        while indent > 0 {
            indent -= 1
            lines.append([Token(text: String(repeating: "  ", count: indent) + "}", role: .punctuation)])
        }
        return lines
    }

    private mutating func sql(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = []
        while lines.count < count {
            let table = snake()
            let columns = (0..<Int.random(in: 1...4, using: &random)).map { _ in snake() }.joined(separator: ", ")
            lines.append([Token(text: "SELECT ", role: .keyword), Token(text: columns, role: .plain)])
            lines.append([Token(text: "  FROM ", role: .keyword), Token(text: table, role: .plain)])
            lines.append([Token(text: "  WHERE ", role: .keyword), Token(text: snake() + " = ", role: .plain),
                          Token(text: random.chance(0.5) ? number() : "'\(word())'", role: random.chance(0.5) ? .number : .string)])
            if random.chance(0.5) {
                lines.append([Token(text: "  ORDER BY ", role: .keyword), Token(text: snake(), role: .plain),
                              Token(text: random.pick([" DESC", " ASC", ""]), role: .keyword)])
            }
            lines.append([Token(text: random.pick([";", " LIMIT \(Int.random(in: 1...500, using: &random));"]), role: .punctuation)])
            lines.append([])
        }
        return lines
    }

    private mutating func shell(_ count: Int) -> [TokenLine] {
        var lines: [TokenLine] = []
        while lines.count < count {
            if random.chance(0.3) {
                let command = random.pick(["git", "./gradlew", "kubectl", "docker", "npm", "ls", "cd", "grep", "curl", "make"])
                lines.append([Token(text: random.pick(["$ ", "% ", "❯ "]), role: .keyword),
                              Token(text: command + " ", role: .function),
                              Token(text: (0..<Int.random(in: 1...4, using: &random)).map { _ in
                                  random.chance(0.4) ? "--\(word())" : random.chance(0.5) ? word() : "\(word())/\(camel()).\(random.pick(["kt", "ts", "py", "yaml", "json"]))"
                              }.joined(separator: " "), role: .plain)])
            } else {
                lines.append(logLine())
            }
        }
        return lines
    }

    mutating func url() -> String {
        random.pick(["http://localhost:\(Int.random(in: 3000...9000, using: &random))", "https://\(word()).\(word()).com",
                     "http://0.0.0.0:\(Int.random(in: 3000...9000, using: &random))", "https://github.com/\(word())/\(word())"])
            + (random.chance(0.6) ? "/" + (0..<Int.random(in: 1...3, using: &random)).map { _ in word() }.joined(separator: "/") : "")
    }

    mutating func logLine() -> TokenLine {
        if random.chance(0.12) {
            // JVM-style warnings: "WARNING: ..."
            return [Token(text: random.pick(["WARNING: ", "SEVERE: ", "NOTE: ", "ERROR: "]), role: .function),
                    Token(text: String(sentence(words: Int.random(in: 4...12, using: &random)).dropLast()), role: .plain)]
        }
        let level = random.pick(["INFO ", "INFO ", "DEBUG", "WARN ", "ERROR", "TRACE", "WARNING"])
        let time = String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
                          2026, Int.random(in: 1...12, using: &random), Int.random(in: 1...28, using: &random),
                          Int.random(in: 0...23, using: &random), Int.random(in: 0...59, using: &random),
                          Int.random(in: 0...59, using: &random), Int.random(in: 0...999, using: &random))
        return [Token(text: time + " ", role: .number),
                Token(text: level, role: level.hasPrefix("ERROR") ? .string : level.hasPrefix("WARN") ? .function : .keyword),
                Token(text: " [\(word())-\(Int.random(in: 1...16, using: &random))] ", role: .comment),
                Token(text: "\(word().prefix(1)).\(word().prefix(1)).\(pascal())", role: .type),
                Token(text: " - " + String(sentence(words: Int.random(in: 3...10, using: &random)).dropLast())
                      + (random.chance(0.5) ? " \(camel())=\(number())" : ""), role: .plain)]
    }

    // MARK: - Prose

    /// Paragraph text wrapped by the renderer.
    mutating func paragraph(sentences: Int) -> String {
        let swedish = random.chance(0.3)
        return (0..<sentences).map { _ in sentence(words: Int.random(in: 5...18, using: &random), swedish: swedish) }
            .joined(separator: " ")
    }

    mutating func chatAuthor() -> String {
        random.pick(Self.names) + (random.chance(0.6) ? " " + random.pick(Self.names) + "son" : "")
    }

    mutating func timestamp() -> String {
        String(format: "%02d:%02d", Int.random(in: 7...19, using: &random), Int.random(in: 0...59, using: &random))
    }
}
