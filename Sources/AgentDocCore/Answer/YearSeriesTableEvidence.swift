import Foundation

/// A bounded plain-text table interpreter. It admits a value only when the
/// entity heading, exact year, quantitative label and unit all occur in the
/// same verified source chunk. It does not alter retrieved candidates.
struct YearSeriesTableEvidence {
    private enum Measure {
        case proportion(label: String, projected: Bool, net: Bool)
        case millionPounds(label: String)
    }
    private let year: String
    private let entity: String
    private let measure: Measure

    init?(_ query: String) {
        let cost = Self.groups(#"^\s*for\s+projects\s+commissioning\s+in\s+([12]\d{3}),\s*what\s+is\s+the\s+([a-z][a-z -]{2,55}?)\s+cost\s+in\s+millions\s+of\s+pounds\s+in\s+the\s+([a-z][a-z -]{2,60}?)\s+main\s+cost\s+assumptions\s+table\s*\??\s*$"#, query)
        if let cost, cost.count == 3 {
            year = cost[0]; entity = cost[2]; measure = .millionPounds(label: cost[1])
            return
        }
        let metric = #"((?:projected\s+)?(?:net\s+)?[a-z][a-z -]{1,46}?(?:factor|rate|share|percentage))"#
        let prefix = Self.groups(#"^\s*for\s+([a-z][a-z -]{2,65}?)\s+commissioning\s+in\s+([12]\d{3}),\s*what\s+is\s+the\s+"#
            + metric + #"(?:,\s*not\s+the\s+[^?]{2,65})?\s*\??\s*$"#, query)
        let suffix = Self.groups(#"^\s*what\s+is\s+the\s+"# + metric
            + #"\s+(?:in\s+the\s+(?:report|table)\s+)?for\s+([a-z][a-z -]{2,65}?)\s+(?:first\s+)?commissioning\s+in\s+([12]\d{3})(?:\s+specifically)?(?:,\s*not\s+the\s+[^?]{2,65})?\s*\??\s*$"#, query)
        let fields = prefix ?? suffix.map { [$0[1], $0[2], $0[0]] } ?? []
        guard fields.count == 3 else { return nil }
        let who = fields[0].replacingOccurrences(of: #"\s+(?:turbines|stations|facilities|plants|projects|units)$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        guard who.split(whereSeparator: \.isWhitespace).count >= 2 else { return nil }
        let words = fields[2].lowercased().split(whereSeparator: \.isWhitespace)
        let projected = words.first == "projected"
        let rest = projected ? words.dropFirst() : words[...]
        let net = rest.first == "net"
        let label = (net ? rest.dropFirst() : rest).joined(separator: " ")
        guard label.split(separator: " ").count >= 2 else { return nil }
        entity = who; year = fields[1]; measure = .proportion(label: label, projected: projected, net: net)
    }

    func answer(from results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer {
        let ids = Set(results.map(\.chunk.id))
        let originals = Dictionary(grouping: sourceChunks.filter { ids.contains($0.id) }, by: \.id)
        var hits: [(DocumentSearchResult, String, String)] = []
        var seen = Set<UUID>()
        for result in results where seen.insert(result.chunk.id).inserted {
            let row = result.chunk
            guard let copies = originals[row.id], copies.count == 1, let original = copies.first,
                  original.documentID == row.documentID, original.pageNumber == row.pageNumber,
                  original.ordinal == row.ordinal, original.sourceLineRange == row.sourceLineRange,
                  original.citation == result.citation, Data(original.body.utf8) == Data(row.body.utf8),
                  row.pageNumber > 0 || row.sourceLineRange != nil, row.body.utf8.count <= 16_384 else { continue }
            let lines = row.body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            for start in lines.indices where Self.has(#"^table\s+\d{1,3}[a-z]?\s*[-–:]\s+[^\n]{2,110}\s+for\s+(?:the\s+)?"# + Self.phrase(entity) + "$", lines[start]) {
                let next = lines[(start+1)...].firstIndex(where: { Self.has(#"^table\s+\d"#, $0) }) ?? lines.count
                let end = min(next, start + 23)
                guard end > start + 1 else { continue }
                let content = Array(lines[(start+1)..<end])
                switch measure {
                case let .proportion(label, projected, net):
                    for (value, quote) in proportions(content, title: lines[start], label: label, projected: projected, net: net) {
                        hits.append((result, value, quote))
                    }
                case .millionPounds(let label):
                    for (value, quote) in millions(content, title: lines[start], label: label) {
                        hits.append((result, value, quote))
                    }
                }
            }
        }
        let values = Set(hits.map(\.1))
        let documents = Set(hits.map { $0.0.chunk.documentID })
        guard values.count == 1, documents.count == 1, let (result, value, quote) = hits.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: "Exact table value not verified",
                summary: "The named table did not establish a single value for that metric and exact year.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "Figures from other entities, metrics, or year groups are not substitutes.")
        }
        return GroundedAnswer(state: .grounded, title: "Exact table value", summary: value + "\n\n" + quote,
            highlights: [], snippets: [EvidenceSnippet(title: result.chunk.title, body: result.chunk.body,
              citation: result.citation, sourceChunkID: result.chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: "The original named table includes this metric and exact year.")
    }

    private func proportions(_ lines: [String], title: String, label: String, projected: Bool, net: Bool) -> [(String, String)] {
        guard let firstRow = lines.firstIndex(where: { Self.has(#"^[12]\d{3}(?:\+)?\s+"#, $0) }), firstRow > 0, firstRow <= 8 else { return [] }
        let heading = lines.prefix(firstRow)
        guard heading.contains(where: { Self.has(#"\byear\b"#, $0) }),
              heading.filter({ Self.has(#"\b(?:factor|rate|share|percentage)\b"#, $0) }).count == 1,
              heading.contains(where: { Self.has("^" + (projected ? #"projected\s+"# : #"(?:projected\s+)?"#) + Self.phrase(label) + "$", $0) }),
              !net || heading.contains(where: { Self.has(#"^\(net(?:\s+of\s+[a-z ]{2,42})?\)$"#, $0) }) else { return [] }
        let contiguous = lines[firstRow...].prefix { Self.has(#"^[12]\d{3}(?:\+)?\s+"#, $0) }
        return contiguous.compactMap { line in
            guard let row = Self.groups("^" + year + #"\s+((?:\d[\d,.]*\s+[a-z]{1,6}\s+){0,4})(\d+(?:\.\d+)?%)$"#, line),
                  row.count == 2 else { return nil }
            return (row[1], ([title] + Array(heading) + [line]).joined(separator: "\n"))
        }
    }

    private func millions(_ lines: [String], title: String, label: String) -> [(String, String)] {
        guard Self.has(#"^table\s+\d{1,3}[a-z]?\s*[-–:]\s+main\s+cost\s+assumptions\s+for\s+"#, title),
              let header = lines.prefix(3).firstIndex(where: { Self.has(#"^[12]\d{3}(?:\s+[12]\d{3}){1,9}$"#, $0) }) else { return [] }
        let years = lines[header].split(whereSeparator: \.isWhitespace)
        guard Set(years).count == years.count, let column = years.firstIndex(of: Substring(year)) else { return [] }
        let metric = "^" + Self.phrase(label) + #"\s+\((?:£m|£\s+million|millions?\s+of\s+pounds)\)\s+"#
        return lines.dropFirst(header + 1).compactMap { line in
            guard let row = Self.groups(metric + #"((?:\d[\d,.]*\s+)*\d[\d,.]*)$"#, line), row.count == 1 else { return nil }
            let values = row[0].split(whereSeparator: \.isWhitespace)
            guard years.count == values.count else { return nil }
            return (String(values[column]) + " million pounds", [title, lines[header], line].joined(separator: "\n"))
        }
    }

    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression,.caseInsensitive]) != nil
    }
    private static func groups(_ pattern: String, _ input: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: input).map {String(input[$0])} }
    }
}
