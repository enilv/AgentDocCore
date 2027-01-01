import Foundation

/// Admission from storage-neutral source text. Only explicit ordered,
/// pipe-delimited headers and right-width year rows can establish a column.
enum StagedCountTableEvidence {
    struct Match {
        let count: Int
        let display: String
        let quote: String
        let result: DocumentSearchResult
        let edition: EvidenceSnippet
    }

    private struct Edition {
        let stage: String
        let line: String
        let chunk: DocumentChunk
    }

    private static let stageField = #"(?i)^\s*(?:발표\s*단계|공표\s*상태|release status|publication stage)\s*[:：]\s*(확정|잠정|final|provisional)(?:치|본)?\s*[.!]?\s*$"#
    private static let ownStage = #"^\s*[○□●•]?\s*이\s*(?:자료|결과|보고서|집계)는\s*(확정|잠정)치(?:입니다[.!]?\s*$|이다[.!]?\s*$|로서(?=\s)|이며(?=\s))"#
    private static let disclaimed = #"^\s*[○□●•]?\s*이\s*(?:자료|결과|보고서|집계)는\s*(?:확정|잠정)치가\s*(?:아니|아닙)"#
    private static let headerName = #"^\s*([^()]+?)(?:\s*\(([^()]*)\))?\s*$"#
    private static let cellValue = #"^\s*((?:[1-9][0-9]{0,2}(?:,[0-9]{3}){1,3}|[1-9][0-9]{0,11}|0))(?:\s*(명))?\s*$"#
    private static let dataYear = #"^((?:19|20|21)[0-9]{2})(?:년(?:도)?)?$"#

    static func matches(
        year: String, metric: String, stage: String, in results: [DocumentSearchResult],
        sourceChunks: [DocumentChunk]
    ) -> [Match] {
        let candidateTables = results.filter { $0.chunk.body.contains("|") && $0.chunk.body.utf8.count <= 16_000 }
        guard !candidateTables.isEmpty else { return [] }
        let hits = Set(candidateTables.map(\.chunk.id)), documents = Set(candidateTables.map(\.chunk.documentID))
        let original = Dictionary(sourceChunks.lazy.filter { hits.contains($0.id) }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let front = Dictionary(grouping: sourceChunks.lazy.filter {
            documents.contains($0.documentID) && ($0.isTextSource ? (1...80).contains($0.sourceLineStart ?? .max) : (1...3).contains($0.pageNumber))
        }, by: \.documentID)
        var result = [Match]()
        for hit in candidateTables {
            guard let actual = original[hit.chunk.id], actual.documentID == hit.chunk.documentID,
                  Data(actual.body.utf8) == Data(hit.chunk.body.utf8),
                  let edition = edition(in: front[actual.documentID] ?? [], and: actual),
                  edition.stage == stage,
                  let row = tableCell(year: year, metric: metric, body: actual.body) else { continue }
            let ref = DocumentSearchResult(chunk: edition.chunk, score: 0, matchedTerms: [])
            result.append(.init(count: row.amount, display: row.display, quote: row.header + "\n…\n" + row.row,
                                result: hit, edition: .init(title: edition.chunk.title, body: edition.line,
                                citation: ref.citation, sourceChunkID: edition.chunk.id)))
        }
        return result
    }

    private static func edition(in front: [DocumentChunk], and row: DocumentChunk) -> Edition? {
        // Front matter establishes authority. A contradictory explicit
        // statement in the row chunk also invalidates it, never supplies it.
        guard !front.isEmpty, front.count <= 16 else { return nil }
        var found = [Edition]()
        let selected = Set(front.map(\.id))
        for section in front + (selected.contains(row.id) ? [] : [row]) {
            let lines = section.body.components(separatedBy: .newlines)
            for (offset, line) in lines.enumerated() {
                if section.isTextSource, selected.contains(section.id),
                   let first = section.sourceLineStart, first + offset > 80 { break }
                guard line.count <= 350 else { continue }
                guard !has(disclaimed, line) else { return nil }
                if let token = groups(stageField, line)?.first ?? groups(ownStage, line)?.first {
                    let stage = token.lowercased() == "final" ? "확정" : token.lowercased() == "provisional" ? "잠정" : token
                    found.append(.init(stage: stage, line: line, chunk: section))
                }
            }
        }
        guard Set(found.map(\.stage)).count == 1 else { return nil }
        return found.first { selected.contains($0.chunk.id) }
    }

    private static func tableCell(year: String, metric: String, body: String) -> (amount: Int, display: String, header: String, row: String)? {
        let lines = body.components(separatedBy: .newlines)
        guard (2...250).contains(lines.count) else { return nil }
        var found = [(amount: Int, display: String, header: String, row: String)]()
        for i in 0..<(lines.count - 1) where lines[i].contains("|") {
            let header = cells(lines[i])
            guard (2...12).contains(header.count),
                  ["연도", "집계 연도", "year", "data year"].contains(normalized(header[0])) else { continue }
            let cols = header.indices.dropFirst().compactMap { index -> (Int, String?)? in
                guard let fields = groups(headerName, header[index]), let label = fields.first,
                      normalized(label) == normalized(metric) else { return nil }
                return (index, fields.dropFirst().first)
            }
            guard cols.count == 1, let (column, unit) = cols.first, unit == nil || unit == "명" else { continue }
            var seenYears = Set<String>()
            var requested: (Int, String, String)?
            for line in lines[(i + 1)...] {
                guard line.contains("|") else { break }
                let row = cells(line)
                if row.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == ":" || $0 == "-" } }),
                   seenYears.isEmpty { continue }
                guard let thisYear = row.first.flatMap({ groups(dataYear, $0)?.first }) else { break }
                guard row.count == header.count, seenYears.insert(thisYear).inserted else { return nil }
                guard thisYear == year else { continue }
                guard let value = groups(cellValue, row[column]), let raw = value.first,
                      unit == "명" || value.dropFirst().first == "명",
                      let number = Int(raw.replacingOccurrences(of: ",", with: "")) else { return nil }
                requested = (number, raw, line)
            }
            if let (count, raw, row) = requested { found.append((count, raw, lines[i], row)) }
        }
        return found.count == 1 ? found.first : nil
    }

    private static func cells(_ line: String) -> [String] {
        var fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        if fields.first == "" { fields.removeFirst() }
        if fields.last == "" { fields.removeLast() }
        return fields
    }
    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}
