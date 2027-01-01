import Foundation

/// A claim that one range applies without qualification needs evidence of
/// the overall range, not just a numeric interval in a nearby section.
enum UnqualifiedRangeEvidence {
    private static let question = try! NSRegularExpression(
        pattern: #"(?i)^\s*does\s+(?:the\s+)?[a-z][a-z0-9 '\-]{0,45}?\s+(?:give|state|specify|list)\s+a\s+single\s+(?:unqualified|overall)\s+range\s+in\s+([a-zµ°][a-zµ°/%²0-9 -]{0,19}?)\s+for\s+(?:the\s+)?([a-z][a-z0-9 &'\-]{1,79}?)[?!.]?\s*$"#
    )
    private static let statementBoundary = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+"#)

    static func answer(query: String, results: [DocumentSearchResult]) -> GroundedAnswer? {
        guard let request = question.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let unit = group(1, request, query), let field = group(2, request, query) else { return nil }

        let unitPattern: String
        switch unit.trimmingCharacters(in: .whitespaces).lowercased() {
        case "°c", "degree celsius", "degrees celsius": unitPattern = #"(?:°[ \t]*C|degrees?\s+Celsius)"#
        case "minute", "minutes", "min": unitPattern = #"(?:minutes?|min)"#
        case "kilometer", "kilometers", "kilometre", "kilometres", "km":
            unitPattern = #"(?:kilometers?|kilometres?|km)"#
        default: unitPattern = escapedWords(unit)
        }
        let metric = escapedWords(field.trimmingCharacters(in: .whitespaces))
        let number = #"([-−+]?\d{1,12}(?:\.\d{1,6})?)"#
        // Compare only full literal assertions of this field; neighboring
        // metrics and other subjects must not enter the comparison.
        let declaration = try! NSRegularExpression(pattern:
            #"(?i)^\s*((?:For|During|At|In)\s+[^,.;]{1,70},\s+)?(?:the\s+)?(overall\s+)?"#
            + metric + #"(?:\s+range)?\s+(?:is\s+|runs\s+from\s+|ranges\s+from\s+)"#
            + number + #"\s*(?:to|[-–—])\s*"# + number + #"\s*"# + unitPattern + #"[.。]?\s*$"#)

        struct Fact {
            let key: String
            let overall: Bool
            let quote: String
            let result: DocumentSearchResult
        }
        var facts: [Fact] = []
        for result in results {
            let body = result.chunk.body
            let paragraphs = statementBoundary.stringByReplacingMatches(
                in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "\u{001F}"
            ).components(separatedBy: "\u{001F}")
            for quote in paragraphs {
                guard let match = declaration.firstMatch(in: quote, range: NSRange(quote.startIndex..., in: quote)),
                      let low = group(3, match, quote).flatMap(decimal),
                      let high = group(4, match, quote).flatMap(decimal),
                      low <= high else { continue }
                facts.append(Fact(key: "\(low)|\(high)", overall: match.range(at: 1).location == NSNotFound
                    && match.range(at: 2).location != NSNotFound,
                    quote: quote.trimmingCharacters(in: .whitespacesAndNewlines), result: result))
            }
        }

        let distinct = Set(facts.map(\.key))
        if distinct.count > 1 {
            var seen = Set<UUID>()
            let support = facts.filter { seen.insert($0.result.chunk.id).inserted }
            return GroundedAnswer(state: .insufficientEvidence, title: "Different stated ranges",
                summary: "The retrieved passages state different ranges for the requested field. They do not establish one unqualified range.",
                highlights: [], snippets: support.map { cite($0.result) }, confidenceLabel: "Compare the sources",
                sourceCount: support.count, footerNote: "The order of search results does not establish which range governs.")
        }
        guard let fact = facts.first(where: \.overall) else {
            return GroundedAnswer(state: .insufficientEvidence, title: "No unqualified range verified",
                summary: "I couldn't verify one unqualified range from the retrieved evidence.",
                highlights: [], snippets: [], confidenceLabel: "Check the source", sourceCount: 0,
                footerNote: "A range tied to one context does not establish an overall range.")
        }
        return GroundedAnswer(state: .grounded, title: "Explicit overall range", summary: fact.quote,
            highlights: [], snippets: [cite(fact.result)], confidenceLabel: "Quoted source", sourceCount: 1,
            footerNote: "This is the overall range explicitly stated in the cited passage.")
    }

    private static func decimal(_ text: String) -> Decimal? {
        Decimal(string: text.replacingOccurrences(of: "−", with: "-"), locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func cite(_ result: DocumentSearchResult) -> EvidenceSnippet {
        EvidenceSnippet(title: result.chunk.title, body: result.chunk.body,
                        citation: result.citation, sourceChunkID: result.chunk.id)
    }

    private static func group(_ i: Int, _ match: NSTextCheckingResult, _ text: String) -> String? {
        Range(match.range(at: i), in: text).map { String(text[$0]) }
    }

    private static func escapedWords(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
}
