import Foundation

// CoachReplyFormat.swift — a coach reply, parsed ONCE into the blocks the chat draws.
//
// WHY NOT A MARKDOWN VIEW. The transcript used MarkdownUI, which parses the whole reply on every body pass
// and lays it out as a deep tree of themed views (tables as grids, each paragraph its own block). Rows in
// a lazy stack are rebuilt as they scroll back in, so every scroll re-parsed and re-laid-out every reply
// passing the screen: the stutter. A reply is now parsed here, cached by message id + text
// (`CoachReplyCache`), and drawn as a handful of `Text`s.
//
// ONLY WHAT A CHAT NEEDS. Paragraphs, one quiet heading level, bullets with a hanging indent, bold /
// italic / code / links inline (Foundation's inline Markdown), and no raw symbols left over: a stray `**`
// is dropped, `#` becomes a heading, and a table's pipes become simple lines.
//
// INLINE CHARTS. A line may carry `[[chart:KEY:DAYS]]` (`CoachChartToken`). The reply is split there and
// the chat draws a small chart of the wearer's OWN stored series in its place; the model names a metric,
// never a value. An unknown key is stripped, and a token still being streamed is hidden.

// MARK: - Chart token

/// A metric the coach may chart inline. The raw value is the key the model writes.
enum CoachChartMetric: String, CaseIterable, Sendable {
    case charge, hrv, rhr, rest, sleep, effort, level, stress, weight, steps, vo2max, resp

    /// The key as written, tolerant of case and of the few aliases a model reaches for.
    static func parse(_ raw: String) -> CoachChartMetric? {
        let k = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let metric = CoachChartMetric(rawValue: k) { return metric }
        switch k {
        case "recovery": return .charge
        case "strain": return .effort
        case "resting_hr", "restinghr", "resting-hr": return .rhr
        case "vo2", "vo2_max", "vo2-max": return .vo2max
        case "respiration", "resp_rate", "respiratory": return .resp
        case "sleep_hours", "asleep": return .sleep
        case "sleep_score": return .rest
        default: return nil
        }
    }
}

/// `[[chart:hrv:30]]`: a metric and a window in days, clamped to 7–90.
struct CoachChartToken: Equatable, Hashable, Sendable {
    let metric: CoachChartMetric
    let days: Int

    static let minDays = 7
    static let maxDays = 90
    static let defaultDays = 30

    /// The inside of the brackets (`chart:hrv:30`, `chart:hrv`). Nil for anything else, an unknown key included.
    static func parse(inner: String) -> CoachChartToken? {
        let parts = inner.split(separator: ":", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, parts[0].lowercased() == "chart",
              let metric = CoachChartMetric.parse(parts[1]) else { return nil }
        var days = defaultDays
        if parts.count >= 3 {
            // "30", "30d", "30 days".
            let digits = String(parts[2].filter { $0.isASCII && $0.isNumber }.prefix(4))
            if let n = Int(digits) { days = n }
        }
        return CoachChartToken(metric: metric, days: min(max(days, minDays), maxDays))
    }

    /// Stable per token, for caching the series it reads.
    var cacheKey: String { "\(metric.rawValue):\(days)" }

    /// True for a line that is a complete chart token and nothing else (bullets and bold around it allowed).
    /// The streaming filter keeps such lines; every other `[[…` line is a memory command.
    static func isTokenLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "*-• `"))
        guard t.hasPrefix("[["), t.hasSuffix("]]") else { return false }
        return t.dropFirst(2).trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("chart")
    }
}

// MARK: - Blocks

/// One drawable piece of a reply. Text is already inline-parsed (bold, italic, code, links).
enum CoachReplyBlock: Equatable {
    case paragraph(AttributedString)
    /// A `#` heading of any level: drawn small and quiet.
    case heading(AttributedString)
    /// `marker` is "•" or "3."; `level` 0–2 is the nesting.
    case bullet(marker: String, text: AttributedString, level: Int)
    /// A table's header row, as one quiet line.
    case note(AttributedString)
    case quote(AttributedString)
    case code(String)
    case chart(CoachChartToken)
    /// The app's own confirmation of a reminder it set or deleted (`CoachReminderStore.chipPrefix`).
    case chip(String)
}

/// A parsed reply: what to draw, and the plain text Copy / Share / Journal use (chart tokens removed).
struct CoachParsedReply {
    let blocks: [CoachReplyBlock]
    let plain: String
}

enum CoachReplyFormat {

    /// At most this many charts are drawn per reply; later tokens are stripped.
    static let maxCharts = 1

    /// Parse a reply. `streaming` hides a token whose closing brackets have not arrived yet.
    static func parse(_ raw: String, streaming: Bool) -> CoachParsedReply {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        text = hidingPartialToken(text, streaming: streaming)

        var blocks: [RawBlock] = []
        var paragraph: [String] = []
        var code: [String] = []
        var inCode = false
        var charts = 0
        /// The bullet an indented line continues, while there is one.
        var openBullet: Int? = nil

        func flushParagraph() {
            let joined = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { blocks.append(.paragraph(joined)) }
            paragraph = []
        }

        func handle(_ line: String, next: String?) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            let indent = leadingIndent(line)

            // A reminder confirmation the app appended: drawn as a chip, never as prose.
            if trimmed.hasPrefix("⏰") {
                flushParagraph()
                openBullet = nil
                let body = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !body.isEmpty { blocks.append(.chip(body)) }
                return
            }

            // A rule (---, ***, ___): only a break, no line drawn.
            if isRule(trimmed) {
                flushParagraph()
                openBullet = nil
                return
            }
            // A table: header row as one quiet line, each other row as a bullet, separators dropped.
            if isTableSeparator(trimmed) {
                openBullet = nil
                return
            }
            if isTableRow(trimmed, next: next) {
                flushParagraph()
                openBullet = nil
                let cells = tableCells(trimmed)
                guard !cells.isEmpty else { return }
                if let next, isTableSeparator(next.trimmingCharacters(in: .whitespaces)) {
                    blocks.append(.note(cells.joined(separator: " · ")))
                } else if cells.count == 1 {
                    blocks.append(.bullet(marker: "•", text: cells[0], level: 0))
                } else {
                    blocks.append(.bullet(marker: "•",
                                          text: cells[0] + ": " + cells.dropFirst().joined(separator: " · "),
                                          level: 0))
                }
                return
            }
            if let heading = headingText(trimmed) {
                flushParagraph()
                openBullet = nil
                if !heading.isEmpty { blocks.append(.heading(heading)) }
                return
            }
            if let (marker, body) = bulletParts(trimmed) {
                flushParagraph()
                blocks.append(.bullet(marker: marker, text: body, level: min(indent / 2, 2)))
                openBullet = blocks.count - 1
                return
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                openBullet = nil
                let body = trimmed.drop(while: { $0 == ">" }).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty { blocks.append(.quote(body)) }
                return
            }
            // An indented line under a bullet continues it.
            if indent >= 2, let i = openBullet, case .bullet(let marker, let body, let level) = blocks[i] {
                blocks[i] = .bullet(marker: marker, text: body + " " + trimmed, level: level)
                return
            }
            openBullet = nil
            paragraph.append(trimmed)
        }

        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let next = index + 1 < lines.count ? lines[index + 1] : nil
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    if !code.isEmpty { blocks.append(.code(code.joined(separator: "\n"))) }
                    code = []
                    inCode = false
                } else {
                    flushParagraph()
                    inCode = true
                }
                openBullet = nil
                continue
            }
            if inCode {
                code.append(line)
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                openBullet = nil
                continue
            }
            // A chart token splits the line: what comes before it, the chart, what comes after.
            if trimmed.contains("[[") {
                let split = pieces(line)
                if split.hadToken {
                    for piece in split.pieces {
                        switch piece {
                        case .text(let s):
                            // The bullet or bold the token sat in ("- ", "**") is not text of its own.
                            let leftover = s.trimmingCharacters(in: CharacterSet(charactersIn: "*-•_` "))
                            if !leftover.isEmpty { handle(s, next: nil) }
                        case .chart(let token):
                            guard charts < maxCharts else { continue }
                            charts += 1
                            flushParagraph()
                            openBullet = nil
                            blocks.append(.chart(token))
                        }
                    }
                    continue
                }
            }
            handle(line, next: next)
        }
        // A fence still open (a reply cut off, or still streaming) shows what it has.
        if inCode, !code.isEmpty { blocks.append(.code(code.joined(separator: "\n"))) }
        flushParagraph()

        return CoachParsedReply(blocks: blocks.map(\.rendered), plain: plainText(text))
    }

    /// The reply without its chart tokens, for Copy, Share and Save to Journal.
    static func plainText(_ text: String) -> String {
        guard text.contains("[[") else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let kept = text.components(separatedBy: "\n").compactMap { line -> String? in
            let split = pieces(line)
            guard split.hadToken else { return line }
            let rest = split.pieces.compactMap { piece -> String? in
                if case .text(let s) = piece { return s }
                return nil
            }.joined()
            return rest.trimmingCharacters(in: .whitespaces).isEmpty ? nil : rest
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Tokens

    private enum Piece {
        case text(String)
        case chart(CoachChartToken)
    }

    /// The line cut around its `[[chart…]]` tokens. A chart token with an unknown key is dropped; any other
    /// double-bracketed text is left alone.
    private static func pieces(_ line: String) -> (pieces: [Piece], hadToken: Bool) {
        var out: [Piece] = []
        var hadToken = false
        var rest = Substring(line)
        while let open = rest.range(of: "[[") {
            guard let close = rest.range(of: "]]", range: open.upperBound..<rest.endIndex) else { break }
            let inner = String(rest[open.upperBound..<close.lowerBound])
            let kind = inner.trimmingCharacters(in: .whitespaces).lowercased()
            // A reminder directive is carried out when the reply finishes; it is never shown.
            if kind.hasPrefix("reminder") {
                hadToken = true
                out.append(.text(String(rest[..<open.lowerBound])))
                rest = rest[close.upperBound...]
                continue
            }
            guard kind.hasPrefix("chart") else {
                out.append(.text(String(rest[..<close.upperBound])))
                rest = rest[close.upperBound...]
                continue
            }
            hadToken = true
            out.append(.text(String(rest[..<open.lowerBound])))
            if let token = CoachChartToken.parse(inner: inner) { out.append(.chart(token)) }
            rest = rest[close.upperBound...]
        }
        out.append(.text(String(rest)))
        return (out, hadToken)
    }

    /// Cut a token whose closing brackets have not arrived. While streaming any short unclosed `[[…` at
    /// the end is held back (it reappears if it turns out to be text); a finished reply only loses an
    /// unclosed `[[chart…`.
    static func hidingPartialToken(_ text: String, streaming: Bool) -> String {
        var text = text
        if streaming, text.hasSuffix("["), !text.hasSuffix("[[") { text.removeLast() }
        guard let open = text.range(of: "[[", options: .backwards) else { return text }
        let tail = text[open.upperBound...]
        guard !tail.contains("]"), !tail.contains("\n"), tail.count <= 40 else { return text }
        if !streaming, !tail.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("chart") { return text }
        return String(text[..<open.lowerBound])
    }

    // MARK: Line kinds

    private static func leadingIndent(_ line: String) -> Int {
        var n = 0
        for c in line {
            if c == " " { n += 1 } else if c == "\t" { n += 4 } else { break }
        }
        return n
    }

    private static func isRule(_ t: String) -> Bool {
        let compact = t.filter { $0 != " " }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ t: String) -> Bool {
        guard t.contains("-"), t.contains("|") || t.hasPrefix(":-") else { return false }
        return t.allSatisfy { "|-: ".contains($0) }
    }

    private static func isTableRow(_ t: String, next: String?) -> Bool {
        if t.hasPrefix("|") && t.dropFirst().contains("|") { return true }
        // A header row written without its outer pipes: "Day | Plan", followed by "---|---".
        guard t.contains("|"), let next else { return false }
        return isTableSeparator(next.trimmingCharacters(in: .whitespaces))
    }

    private static func tableCells(_ t: String) -> [String] {
        t.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// "## Plan" → "Plan". Nil when the line is not a heading.
    private static func headingText(_ t: String) -> String? {
        guard t.hasPrefix("#") else { return nil }
        let hashes = t.prefix(while: { $0 == "#" }).count
        guard hashes <= 6 else { return nil }
        let rest = t.dropFirst(hashes)
        // "#1 priority" is not a heading; "##Plan" is treated as one.
        guard let first = rest.first, first == " " || first.isLetter else { return nil }
        var body = rest.trimmingCharacters(in: .whitespaces)
        while body.hasSuffix("#") { body.removeLast() }
        return body.trimmingCharacters(in: .whitespaces)
    }

    /// "- x", "* x", "• x", "2. x", "2) x" → (marker, body).
    private static func bulletParts(_ t: String) -> (String, String)? {
        guard let first = t.first else { return nil }
        if "-*+•–".contains(first) {
            let rest = t.dropFirst()
            guard let space = rest.first, space == " " else { return nil }
            let body = rest.trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : ("•", body)
        }
        let digits = t.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = t.dropFirst(digits.count)
        guard let dot = rest.first, dot == "." || dot == ")" else { return nil }
        let afterDot = rest.dropFirst()
        guard let space = afterDot.first, space == " " else { return nil }
        let body = afterDot.trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : ("\(digits).", body)
    }

    // MARK: Inline

    private static let inlineOptions = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false,
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible)

    /// Bold, italic, code and links, with no stray markers left visible.
    static func inline(_ source: String) -> AttributedString {
        var s = source
        // An odd marker is one still being written, or a typo: drop the last so it never shows.
        for marker in ["**", "__", "`"] {
            if s.components(separatedBy: marker).count % 2 == 0,
               let r = s.range(of: marker, options: .backwards) {
                s.removeSubrange(r)
            }
        }
        if let parsed = try? AttributedString(markdown: s, options: inlineOptions),
           !String(parsed.characters).contains("**") {
            return parsed
        }
        // Markers the parser would not pair ("** 62**"): lose the bold rather than show the asterisks.
        let bare = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        return (try? AttributedString(markdown: bare, options: inlineOptions)) ?? AttributedString(bare)
    }

    /// A block before its text is inline-parsed, so an indented line can still extend a bullet.
    private enum RawBlock {
        case paragraph(String)
        case heading(String)
        case bullet(marker: String, text: String, level: Int)
        case note(String)
        case quote(String)
        case code(String)
        case chart(CoachChartToken)
        case chip(String)

        var rendered: CoachReplyBlock {
            switch self {
            case .paragraph(let s): return .paragraph(CoachReplyFormat.inline(s))
            case .heading(let s): return .heading(CoachReplyFormat.inline(s))
            case .bullet(let marker, let s, let level):
                return .bullet(marker: marker, text: CoachReplyFormat.inline(s), level: level)
            case .note(let s): return .note(CoachReplyFormat.inline(s))
            case .quote(let s): return .quote(CoachReplyFormat.inline(s))
            case .code(let s): return .code(s)
            case .chart(let token): return .chart(token)
            case .chip(let s): return .chip(s)
            }
        }
    }
}

// MARK: - Cache

/// Parsed replies by message id + text, so a row scrolling back into view does not parse again. A reply
/// still streaming is parsed fresh each update (it changes ten times a second) and never cached.
final class CoachReplyCache: @unchecked Sendable {
    static let shared = CoachReplyCache()

    private final class Entry {
        let text: String
        let reply: CoachParsedReply
        init(_ text: String, _ reply: CoachParsedReply) {
            self.text = text
            self.reply = reply
        }
    }

    private let cache = NSCache<NSString, Entry>()

    init() { cache.countLimit = 120 }

    func reply(id: UUID, text: String, streaming: Bool) -> CoachParsedReply {
        if streaming { return CoachReplyFormat.parse(text, streaming: true) }
        // PERF: keyed by id + UTF-8 length (O(1)), not a hash of the whole reply per render. The stored
        // text is compared on a hit, which is a storage-identity check when nothing changed.
        let key = NSString(string: "\(id.uuidString)|\(text.utf8.count)")
        if let hit = cache.object(forKey: key), hit.text == text { return hit.reply }
        let parsed = CoachReplyFormat.parse(text, streaming: false)
        cache.setObject(Entry(text, parsed), forKey: key)
        return parsed
    }
}
