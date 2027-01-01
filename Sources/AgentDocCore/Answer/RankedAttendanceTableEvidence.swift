import Foundation

/// A bounded proof path for a rank + entity + city + two annual counts +
/// change table. Unlabeled lists and unrelated prose cannot fill missing cells.
struct RankedAttendanceTableEvidence {
    private enum Column { case year(Int), earlier, later }
    private enum Target {
        case rank(Int, year: Int?, context: String?)
        case count(entity: String, column: Column, metric: String?)
        case change(entity: String, newer: Int, older: Int, decrease: Bool, metric: String)
    }

    private let target: Target
    private let english: Bool

    init?(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if let g = Self.groups(#"^(?:붙임\s*)?(?:([12][0-9]{3})년\s+)?([^?？]{0,48}?)순위(?:표)?에서\s+([1-9][0-9]{0,3})\s*위(?:인|는|가)?\s*(?:곳|기관|박물관|미술관|업체|기업|단체)(?:은|는|이|가)?\s*(?:어디|어느\s*곳)(?:인가요|야|입니까|였나요)?[?？]?$"#, q),
           let rank = Int(g[2]) {
            target = .rank(rank, year: Int(g[0]), context: g[1])
        } else if let g = Self.groups(#"^표에서\s+([가-힣A-Za-z0-9· ]{2,48}?)의\s+([12][0-9]{3})년\s+(?:연간\s+)?(관람객|방문객|참가자|참석자)\s*수(?:는|가|가요)?\s+몇\s*명(?:인가요|이었나요|입니까|이야)?[?？]?$"#, q),
                  let year = Int(g[1]) {
            target = .count(entity: g[0], column: .year(year), metric: g[2])
        } else if let g = Self.groups(#"^([가-힣A-Za-z0-9· ]{2,48}?)(?:은|는|이|가)\s+표에\s+나온\s+두\s+해\s+중\s+(앞선|이전|나중|최근)\s*해에\s+몇\s*명(?:이|을)?\s*(?:왔어|왔나요|방문했나요|방문했어|기록했나요)[?？]?$"#, q) {
            target = .count(entity: g[0], column: ["앞선","이전"].contains(g[1]) ? .earlier : .later, metric: nil)
        } else if let g = Self.groups(#"^표의\s+([가-힣A-Za-z0-9· ]{2,48}?)\s+([12][0-9]{3})년\s+(?:연간\s+)?(관람객|방문객|참가자|참석자)\s*수는\s+([12][0-9]{3})년보다\s+몇\s*(?:퍼센트|%)\s*(늘었나요|증가했나요|줄었나요|감소했나요)[?？]?$"#, q),
                  let newer = Int(g[1]), let older = Int(g[3]), newer > older {
            target = .change(entity: g[0], newer: newer, older: older,
                             decrease: ["줄었나요", "감소했나요"].contains(g[4]), metric: g[2])
        } else if let g = Self.groups(#"^how many (visitors|attendees|participants) did (?:the )?([a-z0-9][a-z0-9 '&’-]{1,60}?) (?:have|record|receive) in ([12][0-9]{3}) according to (?:the |this )?table[?]?$"#, q),
                  let year = Int(g[2]) {
            target = .count(entity: g[1], column: .year(year), metric: g[0])
        } else if let g = Self.groups(#"^which (?:venue|museum|gallery|organization|site) (?:was )?ranked ([1-9][0-9]{0,3})(?:st|nd|rd|th)? in (?:the |this )?(?:([12][0-9]{3}) )?(?:ranking|rankings) table[?]?$"#, q),
                  let rank = Int(g[0]) {
            target = .rank(rank, year: Int(g[1]), context: nil)
        } else { return nil }
        english = !q.contains(where: { $0.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } })
    }

    private struct Row {
        let rank: Int
        let entityAndCity: String
        let counts: [String]
        let change: String
        let raw: String
    }
    private static let number = #"(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})"#
    private static let row = #"^\s*([1-9][0-9]{0,3})[.\t ]+([^\n\t]+?)\s+("# + number + #")\s+("# + number + #")\s+([△−+-]?\s*[0-9]{1,3}(?:\.[0-9]{1,3})?\s*%)\s*$"#

    private static func parse(_ text: String) -> (heading: String, metric: String, years: [Int], rows: [Row])? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count >= 5, lines.count <= 150 else { return nil }
        guard let start = lines.firstIndex(where: { groups(row, String($0)) != nil }), start <= 14 else { return nil }
        let headerLines = lines[..<start]
        // The heading is distinct from the column labels. A PDF row-only
        // continuation, a same-number paragraph, or a nearby prose date
        // cannot provide the year mapping.
        guard let heading = headerLines.first, headerLines.count >= 3,
              contains(#"순위|ranking"#, String(heading)) else { return nil }
        let columns = headerLines.dropFirst().joined(separator: " ")
        let metric = #"((?:관람객|방문객|참가자|참석자))\s*수\s*\(\s*명\s*\)|\b(visitors|attendees|participants)\b"#
        guard contains(#"순\s*위|\brank\b"#, columns),
              contains(#"도시|\bcity\b"#, columns),
              contains(#"증감\s*비율\s*\(%\)|\bchange\s*\(%\)"#, columns),
              let metricRegex = try? NSRegularExpression(pattern: metric, options: .caseInsensitive),
              let yr = try? NSRegularExpression(pattern: #"(?<![0-9])[12][0-9]{3}(?![0-9년])"#) else { return nil }
        let metricNames = metricRegex.matches(in: columns, range: NSRange(columns.startIndex..., in: columns)).compactMap { match in
            (1...2).compactMap { Range(match.range(at: $0), in: columns).map { columns[$0].lowercased() } }.first
        }
        guard metricNames.count == 2, let metricName = metricNames.first, metricNames[1] == metricName else { return nil }
        let years = yr.matches(in: columns, range: NSRange(columns.startIndex..., in: columns)).compactMap {
            Range($0.range, in: columns).flatMap { Int(columns[$0]) }
        }
        guard years.count == 2, years[0] != years[1] else { return nil }
        let rows = lines[start...].compactMap { line -> Row? in
            let raw = String(line)
            guard let g = groups(row, raw), let rank = Int(g[0]) else { return nil }
            return Row(rank: rank, entityAndCity: g[1], counts: [g[2],g[3]], change: g[4], raw: raw)
        }
        guard rows.count >= 2, Set(rows.map(\.rank)).count == rows.count,
              zip(rows,rows.dropFirst()).allSatisfy({ $0.rank < $1.rank }) else { return nil }
        return (String(heading), metricName, years, rows)
    }

    func answer(from results: [DocumentSearchResult]) -> GroundedAnswer {
        var supported: [(DocumentSearchResult,String)] = []
        for result in results {
            guard let table = Self.parse(result.chunk.body) else { continue }
            let candidates: [Row]
            switch target {
            case let .rank(rank, year, context):
                guard year == nil || year == table.years[0], Self.hasRankContext(context, heading: table.heading) else { continue }
                candidates = table.rows.filter { $0.rank == rank }
            case let .count(entity, _, metric):
                guard metric == nil || metric?.lowercased() == table.metric else { continue }
                candidates = Self.entityRows(entity, in: table.rows)
            case let .change(entity, _, _, _, metric):
                guard metric.lowercased() == table.metric else { continue }
                candidates = Self.entityRows(entity, in: table.rows)
            }
            for candidate in candidates {
                let rendered: String
                switch target {
                case .rank:
                    rendered = candidate.raw
                case let .count(_, column, _):
                    let wanted: Int
                    switch column {
                    case .year(let year): wanted = year
                    case .earlier: wanted = table.years.min()!
                    case .later: wanted = table.years.max()!
                    }
                    guard let index = table.years.firstIndex(of: wanted) else { continue }
                    let value = candidate.counts[index]
                    rendered = english ? "\(wanted): \(value)\n\n\(candidate.raw)" :
                        "\(wanted)년: \(value)명\n\n\(candidate.raw)"
                case let .change(_, newer, older, decrease, _):
                    guard table.years == [newer, older],
                          let recent = Int(candidate.counts[0].replacingOccurrences(of: ",", with: "")),
                          let baseline = Int(candidate.counts[1].replacingOccurrences(of: ",", with: "")),
                          baseline > 0, decrease ? recent < baseline : recent > baseline else { continue }
                    let signed = candidate.change.first.map { "△−-".contains($0) } ?? false
                    guard signed == decrease else { continue }
                    rendered = "\(older)년 대비 \(newer)년: \(candidate.change)\n\n\(candidate.raw)"
                }
                supported.append((result, rendered))
            }
        }
        guard supported.count == 1, let (source, exact) = supported.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: english ? "Table row not verified" : "표에서 확인할 수 없습니다",
                summary: english ? "The selected table does not establish one matching row and column." :
                    "질문에 해당하는 행과 열을 원문 표에서 하나로 확인하지 못했습니다.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "관련 제목이나 다른 행의 값으로 대신 답하지 않았습니다.")
        }
        return GroundedAnswer(state: .grounded, title: source.chunk.documentTitle, summary: exact, highlights: [],
            snippets: [EvidenceSnippet(title: source.chunk.title, body: source.chunk.body,
                                       citation: source.citation, sourceChunkID: source.chunk.id)],
            confidenceLabel: "원문 표", sourceCount: 1, footerNote: "같은 행의 이름·순위와 표 머리글의 연도를 대조했습니다.")
    }

    private static func entityRows(_ entity: String, in rows: [Row]) -> [Row] {
        let exact = rows.filter { names($0, entity: entity, withOptionalPrefix: false) }
        return exact.isEmpty ? rows.filter { names($0, entity: entity, withOptionalPrefix: true) } : exact
    }

    private static func names(_ row: Row, entity: String, withOptionalPrefix: Bool) -> Bool {
        let escaped = entity.split(whereSeparator: \.isWhitespace).map {
            NSRegularExpression.escapedPattern(for: String($0))
        }.joined(separator: #"\s+"#)
        let prefix = withOptionalPrefix ? #"(?:국립|시립|도립)"# : ""
        // Without actual cell separators, require a single city token
        // after an exact entity name/optional parenthetical translation.
        // An appended branch name cannot be mistaken for a city column.
        return contains("^" + prefix + escaped + #"(?:\s*\([^()]{2,70}\))?\s+[^\s()]+$"#, row.entityAndCity)
    }

    private static func hasRankContext(_ context: String?, heading: String) -> Bool {
        guard let context else { return true }
        let tokens = context.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 1 }
        let normalizedHeading = heading.lowercased()
        return tokens.allSatisfy(normalizedHeading.contains)
    }

    private static func contains(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let expr = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expr.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }
}
