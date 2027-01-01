import Foundation

/// Only handle explicit elapsed-time questions. A page hit is never sufficient:
/// the subject must own a duration predicate, or an immediately linked follow-up.
struct EventDurationEvidence {
    private let subject: String
    private let unit: String
    private let monthScoped: Bool

    init?(_ question: String) {
        let q = Self.flat(question).lowercased()
        monthScoped = q.contains("한 달짜리") || q.contains("month-long")
        let forms = [
            #"^(?:한 달짜리 )?(.+?)(?:에는|에|은|는|이|가) (?:길어도 |최대 |약 )?몇 *(?:분|시간)"#,
            #"^how many (?:minutes|hours) (?:(?:should (?:i|we) (?:set aside|allow|reserve)|are needed) for|is|are) (?:the )?(.+?)[?]?$"#,
            #"^(?:for a month-long [^,]+, )?how (?:long|many minutes|many hours) (?:can|does|will) (?:the )?(.+?) (?:run|last|take|go on)(?: at most)?[?]?$"#
        ]
        guard let name = forms.compactMap({ Self.capture($0, q) }).first else { return nil }
        subject = NSRegularExpression.escapedPattern(for: name)
        if q.contains("몇 분") || q.contains("몇분") { unit = "분" }
        else if q.contains("몇 시간") || q.contains("몇시간") { unit = "시간" }
        else if q.contains("many minutes") { unit = "minutes?" }
        else if q.contains("many hours") { unit = "hours?" }
        else { unit = "(?:hours?|minutes?)" }
    }

    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func capture(_ pattern: String, _ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    func select(_ results: [DocumentSearchResult]) -> (DocumentSearchResult, String)? {
        let number = #"(?:\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty|fifty|sixty)"#
        let value = #"(?<![\p{L}\d.-])("# + number + #"(?:\s*(?:to|[-–~])\s*"# + number + #")?[\s-]*"# + unit + #")(?![a-z])"#
        let owner = #"^(?:the )?"# + subject
        let direct = owner + #"(?: (?:is|takes|lasts|runs)(?: for| a| an| up to| at most| limited to)* |(?:은|는|이|가) (?:최대 |약 |(?:[가-힣]+ ){0,6}[가-힣]+(?:하는|되는|진행되는) )?)"# + value
        let followUp = #"^it (?:is (?:timeboxed|limited) to (?:a maximum of )?|lasts |takes )"# + value
        var selected: (DocumentSearchResult, String)?
        var amounts = Set<String>()
        for result in results {
            let chunk = result.chunk
            // Restore only immediate continuations, never search rank neighbors.
            func neighbor(_ offset: Int) -> String {
                guard let other = results.first(where: {
                    $0.chunk.documentID == chunk.documentID && $0.chunk.ordinal == chunk.ordinal + offset &&
                    $0.chunk.pageNumber == chunk.pageNumber
                }) else { return "" }
                return Self.flat(other.chunk.body).lowercased()
            }
            let parts = chunk.body.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\u{1F}", options: .regularExpression)
                .components(separatedBy: "\u{1F}")
            for (i, part) in parts.enumerated() {
                let line = Self.flat(part).lowercased()
                var quote = part
                var context = line
                var amount = Self.capture(direct, line)
                if amount == nil, i > 0, let linked = Self.capture(followUp, line) {
                    let previous = Self.flat(parts[i - 1]).lowercased()
                    guard !previous.contains(" and "), !previous.contains(" followed by ") else { continue }
                    guard previous.range(of: owner + #" (?:concludes|ends|starts|begins|is) [^,;]+[.]$"#, options: .regularExpression) != nil else { continue }
                    quote = parts[i - 1] + " " + part
                    amount = linked
                    if line.hasSuffix("-") {
                        context += neighbor(1)
                        guard let end = quote.range(of: linked, options: .caseInsensitive) else { continue }
                        quote = String(quote[..<end.upperBound])
                    }
                }
                // A split conditional limit needs both the preceding event and
                // the same event's explicit duration comparison in this chunk.
                if amount == nil, i == 0, parts.count > 1,
                   let limit = Self.capture(#"^[가-힣]+인 경우 "# + value + #"(?:이|가|을|를) (?:넘지|초과하지|넘을 수 없)"#, line),
                   Self.flat(parts[1]).lowercased().contains(" " + subject + " 시간"),
                   let prefix = Self.capture(#"(?:^|[.] )("# + subject + #"(?:를|을|은|는) [^.]+[.] (?:최대|제한|소요|전체) 시간[^.]+)$"#, neighbor(-1)) {
                    context = prefix + " " + line
                    quote += " " + parts[1]
                    amount = limit
                }
                guard let amount else { continue }
                if monthScoped && context.range(of: #"(?:one[- ]month|일 개월|한 달|1개월)"#, options: .regularExpression) == nil { continue }
                amounts.insert(amount)
                if selected == nil { selected = (result, quote) }
            }
        }
        return amounts.count == 1 ? selected : nil
    }
}
