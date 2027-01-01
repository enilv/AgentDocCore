import Foundation

/// Literal support only: a component and operation, an interval, and the
/// stated start event. Product names, dates, and locations are never guessed.
enum ScopedCoverageIntervalEvidence {
    private static let question = try! NSRegularExpression(
        pattern: #"(?i)\bhow\s+long\s+after\s+([a-z]+(?:[ -][a-z]+){0,3}?)\s+is\s+(?:the\s+)?(?:([a-z0-9]+(?:[ _-][a-z0-9]+){0,7})\s+)?([a-z][a-z-]{2,30})\s+(replacement|repair|inspection)\s+covered(?=\s|\?|$)"#
    )
    private static let region = try! NSRegularExpression(
        pattern: #"(?i)^\s*in\s+the\s+([a-z]+(?:[ -][a-z]+){0,3}?)\s+region\s*,\s*$"#
    )
    private static let datedRecords = try! NSRegularExpression(
        pattern: #"(?i)^\s+under\s+the\s+([a-z]+\s+\d{1,2},\s*\d{4})\s+records?\s*$"#
    )
    private static let statements = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+"#)

    static func requestedComponent(in query: String) -> String? {
        guard let request = match(question, in: query) else { return nil }
        return group(3, of: request, in: query)?.lowercased()
    }

    static func answer(query: String, results: [DocumentSearchResult]) -> GroundedAnswer? {
        let requested = query.components(separatedBy: "?").first ?? query
        guard let match = Self.match(question, in: requested),
              let entire = Range(match.range, in: requested),
              let component = group(3, of: match, in: requested),
              let action = group(4, of: match, in: requested),
              let event = group(1, of: match, in: requested) else { return nil }
        let prefix = String(requested[..<entire.lowerBound])
        let suffix = String(requested[entire.upperBound...])
        let requestedRegion = Self.match(region, in: prefix).flatMap { group(1, of: $0, in: prefix) }
        let requestedDate = Self.match(datedRecords, in: suffix).flatMap { group(1, of: $0, in: suffix) }
        guard prefix.trimmingCharacters(in: .whitespaces).isEmpty || requestedRegion != nil,
              suffix.trimmingCharacters(in: .whitespaces).isEmpty || requestedDate != nil else { return refusal() }
        let owner = group(2, of: match, in: requested)
        let qualifiers = [owner, requestedRegion.map { $0 + " region" }, requestedDate].compactMap { $0 }
        let name = escapedWords(component + " " + action)
        let interval = try! NSRegularExpression(
            pattern: #"(?i)(?<![a-z0-9])(?:covered\s+\#(name)\s+interval|\#(name)\s+coverage)(?:\s+for\s+this\s+(?:bulletin|record))?\s*(?::\s*|is\s+|lasts\s+)([1-9][0-9]{0,3})\s+(days?|weeks?|months?|years?)\s+after\s+\#(escapedWords(event))(?![a-z0-9])"#
        )
        var facts: [(key: String, result: DocumentSearchResult, quote: String, source: String)] = []
        var seen = Set<String>()
        for result in results {
            let body = result.chunk.body
            let blocks = result.chunk.isTextSource
                ? body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
                : [body]
            for block in blocks where qualifiers.allSatisfy({ contains($0, in: block) }) {
                let lines = statements.stringByReplacingMatches(in: block, range: NSRange(block.startIndex..., in: block),
                                                                 withTemplate: "\u{001F}").components(separatedBy: "\u{001F}")
                for quote in lines {
                    guard let term = Self.match(interval, in: quote),
                          let amount = group(1, of: term, in: quote).flatMap(Int.init),
                          let unit = group(2, of: term, in: quote)?.lowercased() else { continue }
                    let key: String
                    if unit.hasPrefix("year") { key = "\(amount * 12)m" }
                    else if unit.hasPrefix("month") { key = "\(amount)m" }
                    else if unit.hasPrefix("week") { key = "\(amount * 7)d" }
                    else { key = "\(amount)d" }
                    let identity = result.chunk.id.uuidString + ":" + key
                    if seen.insert(identity).inserted { facts.append((key, result, quote, block)) }
                }
            }
        }
        guard let first = facts.first else { return refusal() }
        if Set(facts.map(\.key)).count > 1 {
            var seen = Set<UUID>()
            let sources = facts.filter { seen.insert($0.result.chunk.id).inserted }
            return GroundedAnswer(state: .insufficientEvidence, title: "Conflicting coverage intervals",
                summary: "The retrieved records give different intervals. I can't choose one without a governing source.\n\n"
                    + facts.map { $0.quote.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n"),
                highlights: [], snippets: sources.map { citation($0.result, body: $0.source) },
                confidenceLabel: "Compare the sources", sourceCount: sources.count,
                footerNote: "Record order alone does not establish precedence.")
        }
        return GroundedAnswer(state: .grounded, title: "Stated coverage interval",
            summary: first.quote.trimmingCharacters(in: .whitespacesAndNewlines),
            highlights: [], snippets: [citation(first.result, body: first.source)], confidenceLabel: "Quoted source",
            sourceCount: 1, footerNote: "This is the interval stated in the retrieved record, not an eligibility decision.")
    }

    private static func refusal() -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "Coverage interval not verified",
            summary: "The retrieved passages do not identify the requested component, operation, and interval together.",
            highlights: [], snippets: [], confidenceLabel: "Check the source", sourceCount: 0,
            footerNote: "A passage about another component does not establish this interval.")
    }

    private static func citation(_ result: DocumentSearchResult, body: String) -> EvidenceSnippet {
        EvidenceSnippet(title: result.chunk.title, body: body, citation: result.citation, sourceChunkID: result.chunk.id)
    }
    private static func match(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }
    private static func group(_ index: Int, of match: NSTextCheckingResult, in text: String) -> String? {
        Range(match.range(at: index), in: text).map { String(text[$0]) }
    }
    private static func escapedWords(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func contains(_ literal: String, in text: String) -> Bool {
        text.range(of: #"(?i)(?<![a-z0-9])\#(escapedWords(literal))(?![a-z0-9])"#,
                   options: .regularExpression) != nil
    }
}
