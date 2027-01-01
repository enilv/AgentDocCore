import Foundation

/// A narrow admission path for explicit, single-statistic questions and
/// year-specific requests for either achieved totals or planned targets.
struct StatisticalAssertionEvidence {
    private let proof: String
    private let korean: Bool

    init?(_ query: String) {
        let query = Self.flatten(query)
        let amount = #"([0-9][0-9,]*(?:\.[0-9]+)?(?:\s*(?:만|억|천))?\s*"#
        let unit = "(책|권|건|개|명|곳|회|톤|대|점|%|원|시간|분|일|초|kg|km)"
        if let fields = Self.groups(#"^(?:이 문서에 기록된 )?([12]\d{3})년 ([가-힣A-Za-z0-9][가-힣A-Za-z0-9 ·-]{3,80}?)의 (실제 완료 실적|계획 목표)(?:은|는) 몇\s*"#
                    + unit + #"(?:인가요|입니까|인가)\s*\?(?:\s*계획 목표를 말하는 게 아닙니다\.)?$"#, query),
           fields.count == 4 {
            let (year, subject, status, requiredUnit) = (fields[0], fields[1], fields[2], fields[3])
            // A trailing contrast can exclude targets only for an achieved query.
            guard status != "계획 목표" || !query.contains("아닙니다") else { return nil }
            proof = "(?:^|[.!?]\\s+)" + year + "년 " + Self.literal(subject) + "의 " + status
                + "(?:은|는)\\s*" + amount + Self.literal(requiredUnit) + ")(?:입니다|이다|이었다|이었습니다)\\s*(?:[.!?]|$)"
            korean = true
            return
        }

        if let fields = Self.groups(#"^(?:이 문서에 기록된 )?(?:([12]\d{3})년 )?([가-힣A-Za-z0-9][가-힣A-Za-z0-9 ·-]{1,42}?)의 ([가-힣A-Za-z0-9][가-힣A-Za-z0-9 ·-]{2,66}?) (중앙값|평균)(?:은|는) 몇\s*"#
                    + unit + #"(?:인가요|입니까|인가)\s*\?(?:\s*평균 말고 중앙값을 확인해주세요\.)?$"#, query),
           fields.count == 5 {
            let (year, owner, metric, statistic, requiredUnit) = (fields[0], fields[1], fields[2], fields[3], fields[4])
            guard statistic != "평균" || !query.contains("평균 말고") else { return nil }
            proof = "(?:^|[.!?]\\s+)" + (year.isEmpty ? #"(?:[12]\d{3}년 )?"# : year + "년 ")
                + Self.literal(owner) + "의 " + Self.literal(metric) + " " + statistic + "(?:은|는)\\s*"
                + amount + Self.literal(requiredUnit) + ")(?:입니다|이다|이었다|이었습니다)\\s*(?:[.!?]|$)"
            korean = true
            return
        }
        guard let fields = Self.groups(#"^what (?:is|was) the (median|average|mean) ([a-z][a-z -]{2,62}?) for ([a-z][a-z -]{2,62}?) in ([12]\d{3})\s*\?$"#, query),
              fields.count == 4 else { return nil }
        let stat = fields[0].lowercased() == "median" ? "median" : "(?:average|mean)"
        proof = "(?:^|[.!?]\\s+)in " + fields[3] + ",\\s+the " + stat + " "
            + Self.literal(fields[1]) + " for " + Self.literal(fields[2])
            + #"\s+(?:was|is)\s+([0-9][0-9,]*(?:\.[0-9]+)?(?:\s+(?:cases|items|books|units|hours|days|seconds|minutes|people)|%)?)\s*(?:[.!?]|$)"#
        korean = false
    }

    func answer(from results: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer {
        let ids = Set(results.map(\.chunk.id))
        let source = Dictionary(grouping: originals.filter { ids.contains($0.id) }, by: \.id)
        var matched: [(DocumentSearchResult, String)] = []
        var seen = Set<UUID>()
        for result in results where seen.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            guard let copies = source[chunk.id], copies.count == 1, let original = copies.first,
                  original.documentID == chunk.documentID, original.pageNumber == chunk.pageNumber,
                  original.ordinal == chunk.ordinal, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation, Data(original.body.utf8) == Data(chunk.body.utf8),
                  (chunk.pageNumber > 0 || chunk.sourceLineRange != nil), chunk.body.utf8.count <= 16_384,
                  let regex = try? NSRegularExpression(pattern: proof, options: [.caseInsensitive]) else { continue }
            // Preserve sentence boundaries; the capture only provides the exact
            // value, while the citation always points at the original bytes.
            let body = Self.flatten(chunk.body).replacingOccurrences(of: #"[.!?](?=\s)"#, with: "$0 ", options: .regularExpression)
            for sentence in body.components(separatedBy: "  ") {
                if let value = Self.groups(regex, sentence)?.first {
                    matched.append((result, value))
                }
            }
        }
        guard Set(matched.map(\.1)).count == 1, Set(matched.map { $0.0.chunk.documentID }).count == 1,
              let (result, value) = matched.first else {
            return GroundedAnswer(state: .insufficientEvidence,
                title: korean ? "요청한 통계 또는 실적을 확인하지 못했어요" : "Requested statistic not verified",
                summary: korean ? "원문에서 같은 대상·지표의 해당 통계나 실적을 확인할 수 없어요." : "The source does not verify that statistic for the requested subject and period.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: korean ? "평균과 중앙값, 계획과 실제 완료 실적은 서로 대신할 수 없어요." : "A mean does not establish a median, and a target is not an achieved result.")
        }
        return GroundedAnswer(state: .grounded, title: korean ? "원문 수치" : "Verified statistic", summary: value,
            highlights: [], snippets: [EvidenceSnippet(title: result.chunk.title, body: result.chunk.body,
              citation: result.citation, sourceChunkID: result.chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: korean ? "원문의 대상·지표·조건에 해당하는 수치입니다." : "Verified against the subject, statistic and period in the original.")
    }

    private static func flatten(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func literal(_ value: String) -> String { NSRegularExpression.escapedPattern(for: value) }

    private static func groups(_ pattern: String, _ value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return groups(regex, value)
    }

    private static func groups(_ regex: NSRegularExpression, _ value: String) -> [String]? {
        guard let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: value).map { String(value[$0]) } ?? ""
        }
    }
}
