import Foundation

/// Literal values in a versioned, pipe-delimited table. No inferred layout,
/// revision precedence, unit conversion or whole-table answer.
enum ScopedTableQuantityEvidence {
    private struct Scope: Equatable {
        let owner: String
        let revision: String
    }

    private enum Field: CaseIterable {
        case power, coolant, sound, voltage, current, mass, temperature, pressure, speed, flow

        var headerLabels: [String] {
            switch self {
            case .power: ["input", "input power", "power", "power consumption", "소비전력", "입력 전력", "전력"]
            case .coolant: ["coolant", "coolant volume", "냉각수", "냉각수 용량"]
            case .sound: ["sound level", "noise", "noise level", "소음", "소음 수준", "음압"]
            case .voltage: ["voltage", "input voltage", "전압", "입력 전압"]
            case .current: ["current", "input current", "전류", "입력 전류"]
            case .mass: ["mass", "weight", "질량", "중량", "무게"]
            case .temperature: ["temperature", "온도"]
            case .pressure: ["pressure", "압력"]
            case .speed: ["speed", "회전 속도", "속도"]
            case .flow: ["flow", "flow rate", "유량"]
            }
        }
    }

    private struct Table {
        let scope: Scope?
        let heading: String, header: String
        let headings: [String]
        let rows: [(line: String, columns: [String])]
        let result: DocumentSearchResult
    }
    private struct Fact {
        let quantity: String
        let key: String
        let row: String
        let column: String
        let snippet: EvidenceSnippet
    }

    private static let owner = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])([a-z][a-z0-9-]{1,30}\s+[a-z]{1,8}[0-9]{1,6}[a-z]?)\s+(?:revision|rev\.?|개정판|개정)\s+([a-z]{1,5}[0-9]{1,6})(?![a-z0-9])"#)
    private static let requestedUnit = try! NSRegularExpression(
        pattern: #"(?<![a-zA-Z])(?:[iI]n\s+|몇\s*)(W|kW|mW|L|mL|dB|V|mV|A|mA|kg|g|°C|℃|kPa|Pa|bar|rpm|L/min)(?![a-zA-Z/])"#)
    private static let value = try! NSRegularExpression(
        pattern: #"^([+−-]?[0-9]{1,12}(?:\.[0-9]{1,10})?)\s*(W|kW|mW|L|mL|dB|V|mV|A|mA|kg|g|°C|℃|kPa|Pa|bar|rpm|L/min)$"#)

    static func answer(query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer? {
        guard let requestedScope = scope(in: query),
              let units = onlyMatch(requestedUnit, in: query),
              let rawUnit = capture(1, units, query) else { return nil }
        let unit = canonicalUnit(rawUnit)
        let surfaces = Set(results.map(\.chunk.id))
        let sources = Dictionary(sourceChunks.lazy.filter { surfaces.contains($0.id) }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let found = results.flatMap { result -> [Table] in
            guard let original = sources[result.chunk.id], original.documentID == result.chunk.documentID,
                  Data(original.body.utf8) == Data(result.chunk.body.utf8) else { return [] }
            return tables(in: result)
        }
        guard !found.isEmpty else { return nil }
        let korean = query.range(of: #"[가-힣]"#, options: .regularExpression) != nil
        let fields = Field.allCases.filter { field in field.headerLabels.contains { contains($0, in: query) } }
        guard fields.count == 1,
              query.range(of: #"(?i)\b(?:if|unless|except|versus|vs)\b|제외|빼면|경우|차이|아니라"#,
                          options: .regularExpression) == nil else { return refusal(korean) }

        var facts = [Fact]()
        var witnessedRows = Set<String>()
        var ambiguous = false
        for table in found where table.scope == requestedScope {
            let rows = table.rows.filter { contains($0.columns[0], in: query) }
            witnessedRows.formUnion(rows.map { normalized($0.columns[0]) })
            let columns = table.headings.indices.dropFirst().filter {
                fields[0].headerLabels.contains(normalized(table.headings[$0]))
            }
            if !rows.isEmpty && (rows.count > 1 || columns.count > 1) { ambiguous = true }
            guard rows.count == 1, columns.count == 1, let column = columns.first,
                  let match = onlyMatch(value, in: rows[0].columns[column]),
                  let amount = capture(1, match, rows[0].columns[column]),
                  let actualUnit = capture(2, match, rows[0].columns[column]),
                  canonicalUnit(actualUnit) == unit else { continue }
            let raw = rows[0].columns[column]
            let numberKey = Decimal(string: amount.replacingOccurrences(of: "−", with: "-"),
                                    locale: Locale(identifier: "en_US_POSIX")).map(String.init(describing:)) ?? amount
            let result = table.result
            facts.append(.init(quantity: raw, key: numberKey + ":" + unit,
                row: rows[0].columns[0], column: table.headings[column],
                snippet: EvidenceSnippet(title: result.chunk.title, body: table.heading + "\n" + table.header + "\n" + rows[0].line,
                                         citation: result.citation, sourceChunkID: result.chunk.id)))
        }
        guard !ambiguous, witnessedRows.count == 1, let first = facts.first else { return refusal(korean) }
        if Set(facts.map(\.key)).count > 1 {
            // Multiple blocks can share a chunk. Preserve distinct scoped rows.
            var seen = Set<String>()
            let snippets = facts.map(\.snippet).filter {
                seen.insert(($0.sourceChunkID?.uuidString ?? "") + "\n" + $0.body).inserted
            }
            return refusal(korean, conflicts: snippets)
        }
        return GroundedAnswer(state: .grounded, title: korean ? "표에서 확인한 값" : "Value in the table",
            summary: "\(first.row) · \(first.column): \(first.quantity)",
            highlights: [], snippets: [first.snippet], confidenceLabel: korean ? "표 원문" : "Table source",
            sourceCount: 1, footerNote: korean ? "선택한 행과 열이 만나는 값입니다." : "The value at the stated row and column.")
    }

    private static func refusal(_ korean: Bool, conflicts: [EvidenceSnippet] = []) -> GroundedAnswer {
        let summary: String
        if conflicts.isEmpty {
            summary = korean ? "요청한 모델·개정판·행·항목·단위가 맞는 표의 값을 찾지 못했습니다."
                : "No table value could be verified for the requested model, revision, row, field and unit."
        } else {
            summary = korean ? "같은 조건의 표에 서로 다른 값이 있어 하나를 고를 수 없습니다."
                : "The tables contain different values for the same scope, so no single value is verified."
        }
        return GroundedAnswer(state: .insufficientEvidence, title: korean ? "표의 값 확인 필요" : "Table value not verified",
            summary: summary, highlights: [], snippets: conflicts, confidenceLabel: korean ? "원문 확인" : "Check the source",
            sourceCount: conflicts.count, footerNote: korean ? "다른 행이나 열의 값을 대신 사용하지 않습니다."
                : "A value from another row or column is not substituted.")
    }

    private static func tables(in result: DocumentSearchResult) -> [Table] {
        let lines = result.chunk.body.components(separatedBy: .newlines)
        guard lines.count >= 3 else { return [] }
        var tables = [Table]()
        for i in 1..<(lines.count - 1) where lines[i].contains("|") {
            let header = columns(lines[i])
            guard (2...12).contains(header.count),
                  ["profile", "mode", "setting", "configuration", "모드", "설정", "운전 모드"].contains(normalized(header[0]))
                  && header.dropFirst().contains(where: { name in
                      Field.allCases.contains { $0.headerLabels.contains(normalized(name)) }
                  }) else { continue }
            var rows: [(line: String, columns: [String])] = []
            var malformed = false
            for line in lines[(i + 1)...] {
                guard line.contains("|") else { break }
                let cells = columns(line)
                if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } }) {
                    if rows.isEmpty { continue }
                    malformed = true
                    break
                }
                guard cells.count == header.count, !cells[0].isEmpty else { malformed = true; break }
                rows.append((line, cells))
            }
            tables.append(Table(scope: scope(in: lines[i - 1]), heading: lines[i - 1], header: lines[i], headings: header,
                                rows: malformed ? [] : rows, result: result))
        }
        return tables
    }

    private static func columns(_ line: String) -> [String] {
        var cells = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }
    private static func canonicalUnit(_ unit: String) -> String { unit == "℃" ? "°C" : unit }
    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func scope(in text: String) -> Scope? {
        guard let m = onlyMatch(owner, in: text), let name = capture(1, m, text),
              let revision = capture(2, m, text) else { return nil }
        return Scope(owner: normalized(name), revision: normalized(revision))
    }
    private static func contains(_ label: String, in text: String) -> Bool {
        guard !label.isEmpty, label.count <= 60 else { return false }
        let words = normalized(label).split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
        let core = words.joined(separator: #"\s+"#)
        if label.range(of: #"[가-힣]"#, options: .regularExpression) != nil {
            return text.range(of: #"(?<![가-힣a-zA-Z0-9])\#(core)(?:(?:은|는|이|가|을|를|의|에서|에|과|와|로))?(?![가-힣a-zA-Z0-9])"#,
                              options: [.regularExpression, .caseInsensitive]) != nil
        }
        return text.range(of: #"(?<![a-zA-Z0-9])\#(core)(?![a-zA-Z0-9])"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func onlyMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.count == 1 ? matches.first : nil
    }
    private static func capture(_ index: Int, _ match: NSTextCheckingResult, _ string: String) -> String? {
        Range(match.range(at: index), in: string).map { String(string[$0]) }
    }
}
