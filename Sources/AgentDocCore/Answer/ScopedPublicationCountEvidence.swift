import Foundation

/// An explicitly staged people count is a different fact from the same
/// metric in a different release. Only a complete, local statement is proof.
enum ScopedPublicationCountEvidence {
    private enum Stage: String, CaseIterable {
        case final = "확정", provisional = "잠정"
        var labels: String { rawValue + #"(?:\s*(?:치|값|자료|통계|수치|보고서|집계)|(?:은|는))"# }
    }
    private struct Request {
        let stage: Stage
        let year: String
        let metric: String
        let exact: Bool
    }
    private struct Fact {
        let count: Int
        let quote: String
        let result: DocumentSearchResult
        let edition: EvidenceSnippet?
        let tableValue: String?

        init(count: Int, quote: String, result: DocumentSearchResult,
             edition: EvidenceSnippet? = nil, tableValue: String? = nil) {
            self.count = count
            self.quote = quote
            self.result = result
            self.edition = edition
            self.tableValue = tableValue
        }
    }

    private static let personQuestion = #"(?:몇\s*명|정확한\s*(?:인원|인구|인원수)|[0-9,]+\s*명(?:인가요|입니까|맞나요))"#
    private static let stages = #"(?<![가-힣])(?:확정|잠정)(?:\s*(?:치|값|자료|통계|수치|보고서|집계)|(?:은|는))"#
    private static let dataYear = #"(?<![0-9])((?:19|20|21)[0-9]{2})\s*년"#
    private static let activeStage = #"(확정해|확정하여|잠정으로|잠정치로)"#
    private static let releaseDate = #"(?<![0-9])((?:19|20|21)[0-9]{2})\s*년(?:\s*([0-9]{1,2})\s*월(?:\s*([0-9]{1,2})\s*일)?)?\s*(?:에\s*)?(?:(?:확정해|확정하여|잠정으로|잠정치로)\s+)?발표"#
    private static let metric = #"([가-힣]{2,12}(?:\s+[가-힣]{1,12}){0,5}?\s*(?:인원수|인구수|인원|인구|수))"#
    private static let publishedClaim = #"(?<![가-힣])\#(activeStage)\s+발표(?:한|했던)\s+\#(dataYear)\s*\#(metric)(?:은|는|이|가)?\s*[:：]?\s*(?:(?:정확히|약|대략)\s*)?몇\s*명(?:인가요|입니까|이었나요|인지\s*알려\s*주세요)?\s*[.?!？]?\s*$"#
    private static let exactCount = #"((?:[1-9][0-9]{0,2}(?:,[0-9]{3}){1,3}|[1-9][0-9]{0,11}|0))\s*명"#
    private static let boundaries = #"(?<=[.!?])\s+|\n|[;；]"#

    static func answer(query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer? {
        guard has(personQuestion, query) else { return nil }
        let active = matches(publishedClaim, query)
        var requested = Set(Stage.allCases.filter { has(#"(?<![가-힣])"# + $0.labels, query) })
        for claim in active {
            guard let verb = claim.first ?? nil else { continue }
            requested.insert(verb.hasPrefix("확정") ? .final : .provisional)
        }
        guard !requested.isEmpty, has(dataYear, query) else { return nil }
        guard requested.count == 1, let stage = requested.first, active.count <= 1 else { return refusal() }
        let releaseDates = matches(releaseDate, query)
        guard releaseDates.count <= 1 else { return refusal() }
        let release = releaseDates.first?.map { $0 ?? "" } ?? []
        let request: Request
        if let claim = active.first, claim.count == 3, let year = claim[1], let metric = claim[2] {
            let explicitReleaseYear = release.first
            let otherYears = matches(dataYear, query).compactMap { $0.first ?? nil }.filter { $0 != year }
            // A year in a report name is not a certified publication date.
            // Do not substitute a similarly named dataset or mistake that
            // preceding edition label for the year of the requested count.
            guard otherYears.allSatisfy({ $0 == explicitReleaseYear }) else { return refusal() }
            let exact = !has(#"약\s*몇\s*명|대략\s*몇\s*명|몇\s*명\s*정도"#, query)
            request = Request(stage: stage, year: year, metric: metric, exact: exact)
        } else {
            guard let parsed = parse(query, stage: stage) else { return refusal() }
            request = parsed
        }
        let anyRelease = #"(?:(?:19|20|21)[0-9]{2}\s*년(?:\s*[0-9]{1,2}\s*월(?:\s*[0-9]{1,2}\s*일)?)?\s*(?:에\s*)?발표(?:한|된|자료)?\s*[,：:]?\s*)?"#
        let publication = release.isEmpty ? anyRelease : releasePrefix(release)
        guard release.isEmpty || !publication.isEmpty else { return refusal() }
        let ids = Set(results.map(\.chunk.id))
        let sources = Dictionary(sourceChunks.lazy.filter { ids.contains($0.id) }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let year = #"(?<![0-9])\#(request.year)\s*년"#
        let metric = request.metric.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s*"#)
        let label = request.stage.rawValue + #"(?:\s*(?:치|값|수치|집계))?"#
        let count = request.exact ? exactCount : #"(?:(?:약|대략)\s*)?"# + exactCount
        // The data year has its own position. A separate publication-year
        // mention or a heading next to an unrelated count cannot supply it.
        let metricThenStage = #"^\s*[○□●•]?\s*\#(publication)\#(year)\s*\#(metric)(?:의|은|는)?\s*\#(label)(?:은|는|이|가)?\s*[:：]?\s*\#(count)(?:이다|입니다|이었다|으로\s*집계되었다)?[.!]?\s*$"#
        let stageThenMetric = #"^\s*[○□●•]?\s*\#(publication)\#(year)\s*\#(label)\s*\#(metric)(?:은|는|이|가)?\s*[:：]?\s*\#(count)(?:이다|입니다|이었다|으로\s*집계되었다)?[.!]?\s*$"#
        var facts = [Fact]()
        for result in results {
            guard let original = sources[result.chunk.id], original.documentID == result.chunk.documentID,
                  Data(original.body.utf8) == Data(result.chunk.body.utf8) else { continue }
            let body = original.body.replacingOccurrences(of: boundaries, with: "\u{001f}", options: .regularExpression)
            for line in body.components(separatedBy: "\u{001f}").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                guard let raw = groups(metricThenStage, line)?.first ?? groups(stageThenMetric, line)?.first,
                      let amount = Int(raw.replacingOccurrences(of: ",", with: "")) else { continue }
                facts.append(.init(count: amount, quote: line, result: result))
            }
        }
        if release.isEmpty {
            // Explicit publication-date questions keep the existing inline
            // proof: a same-document stage marker alone cannot establish a date.
            for match in StagedCountTableEvidence.matches(year: request.year, metric: request.metric,
                                                          stage: request.stage.rawValue, in: results, sourceChunks: sourceChunks) {
                facts.append(.init(count: match.count, quote: match.quote, result: match.result,
                                   edition: match.edition, tableValue: match.display))
            }
        }
        guard let first = facts.first else { return refusal() }
        if Set(facts.map(\.count)).count > 1 {
            return refusal(conflicts: citations(facts))
        }
        let selected = citations([first])
        return GroundedAnswer(state: .grounded, title: "자료에 명시된 인원",
            summary: first.tableValue.map { "\(request.year)년 \(request.metric): \($0)명" } ?? first.quote,
            highlights: [], snippets: selected, confidenceLabel: "원문 인용", sourceCount: selected.count,
            footerNote: first.edition == nil ? "같은 문장에 적힌 집계 연도, 항목, 발표 단계의 수치입니다."
                : "같은 문서의 발표 단계와 표의 연도·항목·단위를 확인했습니다.")
    }

    private static func parse(_ query: String, stage: Stage) -> Request? {
        let exact = !has(#"약\s*몇\s*명|대략\s*몇\s*명|몇\s*명\s*정도"#, query)
        let direct = dataYear + #"\s*"# + metric + #"(?:의|은|는)?\s*"# + stages
        if let parts = groups(direct, query), parts.count == 2 {
            return Request(stage: stage, year: parts[0], metric: parts[1], exact: exact)
        }

        // E.g., "… 잠정치의 [metric]는 약 몇 명"; the nearest year
        // before the metric is the data year only when directly preceding
        // the release-stage description, not a number in the answer text.
        let prefixed = dataYear + #"(?:\s+[가-힣·]{2,16}){0,4}\s*"# + stages + #"(?:의)?\s*"# + metric + #"(?:은|는|이|가)?\s*(?:약\s*)?몇\s*명"#
        if let parts = groups(prefixed, query), parts.count == 2 {
            return Request(stage: stage, year: parts[0], metric: parts[1], exact: exact)
        }
        let trailing = metric + #"(?:은|는|이|가)\s*"# + dataYear + #"(?:에|에는)?\s*(?:정확히\s*)?몇\s*명"#
        if let parts = groups(trailing, query), parts.count == 2 {
            return Request(stage: stage, year: parts[1], metric: parts[0], exact: exact)
        }
        return nil
    }

    private static func releasePrefix(_ fields: [String]) -> String {
        guard fields.count == 3, let year = Int(fields[0]) else { return "" }
        var pattern = #"\#(year)\s*년"#
        if let month = Int(fields[1]) {
            guard (1...12).contains(month) else { return "" }
            pattern += #"\s*0?\#(month)\s*월"#
        } else {
            pattern += #"(?:\s*[0-9]{1,2}\s*월)?"#
        }
        if let day = Int(fields[2]) {
            guard (1...31).contains(day) else { return "" }
            pattern += #"\s*0?\#(day)\s*일"#
        } else {
            pattern += #"(?:\s*[0-9]{1,2}\s*일)?"#
        }
        return pattern + #"\s*(?:에\s*)?발표(?:한|된|자료)?\s*[,：:]?\s*"#
    }

    private static func citations(_ facts: [Fact]) -> [EvidenceSnippet] {
        var seen = Set<String>()
        return facts.flatMap { [cite($0)] + ($0.edition.map { [$0] } ?? []) }.filter { snippet in
            seen.insert((snippet.sourceChunkID?.uuidString ?? "") + snippet.body).inserted
        }
    }

    private static func cite(_ fact: Fact) -> EvidenceSnippet {
        .init(title: fact.result.chunk.title, body: fact.quote, citation: fact.result.citation,
              sourceChunkID: fact.result.chunk.id)
    }

    private static func refusal(conflicts: [EvidenceSnippet] = []) -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "집계 수치 확인 필요",
            summary: conflicts.isEmpty
                ? "요청한 집계 연도·항목·발표 단계와 일치하는 인원수를 원문에서 확인하지 못했습니다."
                : "같은 연도와 발표 단계의 자료에 서로 다른 인원수가 있어 하나를 고를 수 없습니다.",
            highlights: [], snippets: conflicts, confidenceLabel: "원문 확인 필요", sourceCount: conflicts.count,
            footerNote: "다른 연도 또는 다른 발표 단계의 수치로 대신하지 않습니다.")
    }

    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
    private static func matches(_ pattern: String, _ text: String) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        }
    }
    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}
