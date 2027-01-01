import Foundation

/// A narrow Korean question form asking for two separately named values.
enum TwoNamedValuesEvidence {
    private struct Request {
        let year: String
        let metric: String
        let first: String
        let second: String
        let unit: String
    }
    private struct Fact {
        let key: [String?]
        let values: [String?]
        let ambiguous: Bool
        let statement: String
        let caption: String?
        let result: DocumentSearchResult
        let cover: (chunk: DocumentChunk, line: String)?
    }
    private static let queryPattern = #"^\s*((?:19|20|21)[0-9]{2})년(?:도)?\s+([가-힣]{2,18}(?:\s+[가-힣]{2,18}){0,3}?)(?:은|는|이|가)\s+([가-힣]{2,14}(?:\s+[가-힣]{2,14}){0,2}?)(?:과|와|\s*,)\s*([가-힣]{2,14}?(?:\s+[가-힣]{2,14}?){0,2}?)(?:에서|의|은|는)?\s+각각\s+몇\s*([A-Za-z가-힣%°℃·]{1,8}?)(?:인가요|입니까|인가|이었나요)\s*[?？]?$"#
    private static let statusWords = #"전년\s*(?:대비|보다|의|수치)|증감|변화량|증가|감소|추정(?:치|값)?|잠정(?:치|값)?|예상|예측|전망|목표|가정|예시|미포함|제외"#
    private static let section = #"^\s*(?:[0-9]{1,2}[.)]\s+|제\s*[0-9]{1,2}\s*(?:장|절)[.\s])"#
    private static let caption = #"^\s*\[표\s*[0-9]{1,3}\]"#
    private static let coverHeading = #"^\s*((?:19|20|21)[0-9]{2})년(?:도)?\s+[가-힣A-Za-z]{2,18}(?:\s+[가-힣A-Za-z]{2,18}){0,5}\s+(?:통계|현황|보고서)\s*$"#
    private static let explicitYear = #"(?<![0-9])(?:19|20|21)[0-9]{2}년(?:도)?"#
    private static let number = #"([+−-]?(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})(?:\.[0-9]{1,8})?)"#

    static func answer(query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer? {
        let parts = query.split(whereSeparator: { $0 == "?" || $0 == "？" })
        guard let first = parts.first, let requested = values(queryPattern, String(first)), requested.count == 5 else { return nil }
        let request = Request(year: requested[0], metric: requested[1], first: requested[2], second: requested[3], unit: requested[4])

        guard request.first != request.second,
              validSuffix(Array(parts.dropFirst()), request: request) else { return refusal() }
        let available = Set(results.map(\.chunk.id))
        let sources = Dictionary(sourceChunks.lazy.filter { available.contains($0.id) }.map { ($0.id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        let candidateDocumentIDs = Set(results.map(\.chunk.documentID))
        let covers = Dictionary(grouping: sourceChunks.lazy.filter {
            $0.pageNumber == 1 && !$0.isTextSource && candidateDocumentIDs.contains($0.documentID)
        }, by: \.documentID)
        let metric = literal(request.metric)
        let subject = #"(?:은|는|이|가|:)\s*(.+)$"#
        let explicit = #"^\s*[○□●•-]?\s*\#(request.year)년(?:도)?\s+\#(metric)\#(subject)"#
        let implicit = #"^\s*[○□●•-]?\s*\#(metric)\#(subject)"#
        var facts = [Fact]()
        for result in results {
            let chunk = result.chunk
            guard let actual = sources[chunk.id], actual.documentID == chunk.documentID,
                  Data(actual.body.utf8) == Data(chunk.body.utf8) else { continue }
            let lines = chunk.body.components(separatedBy: .newlines)
            for i in lines.indices where lines[i].count <= 550 && !has(section, lines[i]) {
                let clauses = lines[i].replacingOccurrences(of: #"(?<=[.!?])\s+|[;；]"#, with: "\u{001f}", options: .regularExpression)
                for clause in clauses.components(separatedBy: "\u{001f}") where !has(statusWords, clause) {
                    let line = clause.trimmingCharacters(in: .whitespaces)
                    if let statement = values(explicit, line)?.first,
                       let matches = paired(statement, request: request) {
                        facts.append(.init(key: matches.keys, values: matches.text, ambiguous: matches.ambiguous, statement: line,
                                           caption: nil, result: result, cover: nil))
                    } else if !chunk.isTextSource && !has(explicitYear, line),
                              let statement = values(implicit, line)?.first,
                              let matches = paired(statement, request: request),
                              let authority = cover(for: request, chunks: covers[chunk.documentID] ?? []),
                              let local = localCaption(for: request, in: lines, statementIndex: i) {
                        facts.append(.init(key: matches.keys, values: matches.text, ambiguous: matches.ambiguous, statement: line,
                                           caption: local, result: result, cover: authority))
                    }
                }
            }
        }
        guard let best = facts.first(where: { !$0.ambiguous && $0.key.allSatisfy { $0 != nil } }),
              let first = best.values[0], let second = best.values[1] else { return refusal() }
        let conflicts = facts.filter { fact in
            fact.ambiguous || zip(fact.key, best.key).contains { candidate, selected in
                candidate != nil && candidate != selected
            }
        }
        if !conflicts.isEmpty { return refusal(citations: snippets([best] + conflicts)) }
        let evidence = snippets([best])
        return GroundedAnswer(state: .grounded, title: "원문에서 각각 확인한 수치",
            summary: "\(request.first) \(first) · \(request.second) \(second)",
            highlights: [], snippets: evidence, confidenceLabel: "원문 검증", sourceCount: evidence.count,
            footerNote: "한 원문 문장에서 두 대상과 해당 수치를 각각 확인했습니다.")
    }

    private static func validSuffix(_ clauses: [Substring], request: Request) -> Bool {
        if clauses.isEmpty { return true }
        guard clauses.count == 1,
              let excluded = values(#"^\s*([가-힣]{2,14})\s+(?:수치|값)(?:은|는)\s*(?:빼\s*주세요|제외해\s*주세요)\s*\.?\s*$"#,
                                    String(clauses[0]))?.first else { return false }
        return excluded != request.first && excluded != request.second
    }

    private static func paired(_ body: String, request: Request) -> (keys: [String?], text: [String?], ambiguous: Bool)? {
        var keys = [String?](), text = [String?]()
        var ambiguous = false
        for name in [request.first, request.second] {
            let p = #"(?:^|[·ㆍ,;:])\s*\#(literal(name))\s*\(\s*(\#(number)\s*\#(literal(request.unit)))\s*\)"#
            let tokens = collect(p, body) ?? []
            var figures = [(String, String)]()
            for token in tokens where token.count == 2 {
                let raw = token[1].replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "−", with: "-")
                if let decimal = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) {
                    figures.append((String(describing: decimal), token[0]))
                }
            }
            if Set(figures.map(\.0)).count > 1 { ambiguous = true }
            keys.append(figures.first?.0)
            text.append(figures.first?.1)
        }
        guard keys.contains(where: { $0 != nil }) else { return nil }
        return (keys, text, ambiguous)
    }

    private static func cover(for request: Request, chunks: [DocumentChunk]) -> (DocumentChunk, String)? {
        let dated: [(DocumentChunk, String, String)] = chunks.flatMap { c in
            c.body.components(separatedBy: .newlines).compactMap { line in
                values(coverHeading, line)?.first.map { (c, line, $0) }
            }
        }
        guard Set(dated.map { $0.2 }) == [request.year], let first = dated.first else { return nil }
        return (first.0, first.1)
    }

    private static func localCaption(for request: Request, in lines: [String], statementIndex i: Int) -> String? {
        guard i > 0, i + 1 < lines.count,
              let start = lines[..<i].lastIndex(where: { has(section, $0) }),
              i - start <= 8,
              has(#"(?<![가-힣])\#(literal(request.metric))(?![가-힣])"#, lines[start]) else { return nil }
        let siblings = lines[(start + 1)..<i]
        guard !siblings.contains(where: { has(caption, $0) || has(explicitYear, $0) }) else { return nil }
        for line in lines[(i + 1)...].prefix(14) {
            if has(section, line) || has(#"^\s*\[그림"#, line) { return nil }
            if has(caption, line) {
                let p = #"(?<![가-힣])\#(literal(request.metric))(?![가-힣]).*[,，]\s*(?:(?:19|20|21)[0-9]{2}\s*[-–~]\s*)?\#(request.year)(?:년)?\s*$"#
                return has(p, line) ? line : nil
            }
            if has(explicitYear, line) { return nil }
        }
        return nil
    }

    private static func snippets(_ facts: [Fact]) -> [EvidenceSnippet] {
        var seen = Set<String>(), output = [EvidenceSnippet]()
        for fact in facts {
            let part = fact.statement + (fact.caption.map { "\n…\n" + $0 } ?? "")
            let c = fact.result.chunk
            if seen.insert(c.id.uuidString + part).inserted {
                output.append(.init(title: c.title, body: part, citation: fact.result.citation, sourceChunkID: c.id))
            }
            if let (cover, line) = fact.cover, seen.insert(cover.id.uuidString + line).inserted {
                let source = DocumentSearchResult(chunk: cover, score: 0, matchedTerms: [])
                output.append(.init(title: cover.title, body: line, citation: source.citation, sourceChunkID: cover.id))
            }
        }
        return output
    }

    private static func refusal(citations: [EvidenceSnippet] = []) -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "두 대상의 수치 확인 필요",
            summary: citations.isEmpty ? "같은 연도와 항목의 원문에서 두 대상의 수치를 모두 확인하지 못했습니다."
                : "같은 연도와 항목의 원문에 수치가 서로 달라 하나로 확정할 수 없습니다.",
            highlights: [], snippets: citations, confidenceLabel: "원문 확인 필요", sourceCount: citations.count,
            footerNote: "다른 하위 지역이나 다른 항목의 수치로 대신하지 않습니다.")
    }

    private static func literal(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func has(_ pattern: String, _ source: String) -> Bool {
        source.range(of: pattern, options: .regularExpression) != nil
    }
    private static func values(_ pattern: String, _ source: String) -> [String]? { collect(pattern, source)?.first }
    private static func collect(_ pattern: String, _ source: String) -> [[String]]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).map { match in
            (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: source).map { String(source[$0]) } }
        }
    }
}
