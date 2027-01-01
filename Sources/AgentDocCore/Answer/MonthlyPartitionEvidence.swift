import Foundation

/// Literal monthly shares of an exhaustive two-category population movement
/// partition. A denominator, report period and both printed values must
/// coexist. Never derive a missing share, confuse migration rate/change with
/// composition share, or join a report heading to another chunk.
struct MonthlyPartitionEvidence {
    private let year: String
    private let month: String
    private let withinRegion: Bool

    init?(_ query: String) {
        let q = Self.flat(query)
        guard let groups = Self.groups(#"^(?:([12][0-9]{3})년\s+)?(1[0-2]|[1-9])월(?:에)?\s+(시도 경계를 넘어 옮긴 사람|시도간 이동자|시도내 이동자|시도 안에서 옮긴 사람)(?:은|는)\s+(?:그달\s+)?전체 이동자 중 몇\s*(?:퍼센트|%)(?:였나요|인가요|입니까)[?？]?$"#, q) else { return nil }
        year = groups[0]
        month = groups[1]
        withinRegion = groups[2] == "시도내 이동자" || groups[2] == "시도 안에서 옮긴 사람"
    }

    func answer(ranked: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer? {
        guard !originals.isEmpty, originals.count <= 512,
              originals.reduce(0, { $0 + $1.body.utf8.count }) <= 2_000_000,
              Set(originals.map(\.id)).count == originals.count else { return nil }
        let heading = #"^([12][0-9]{3})년\s+(1[0-2]|[1-9])월\s+국내\s*인구\s*이동\s*통계$"#
        let share = #"((?:100|[0-9]{1,2})(?:\.[0-9]{1,3})?)\s*%"#
        let marker = #"(?:총|전체)\s*이동자\s*중|(?:시도내|시도간)\s*이동자[^\n]{0,80}(?:차지|구성비|비율|점유율)"#
        let statement = #"^(?:[□○•-]\s*)?(?:총|전체) 이동자 중 시도내 이동자는 "# + share
            + #",\s*시도간 이동자는 "# + share + #"를\s*차지(?:함|합니다|한다)\s*\.$"#
        var proofs: [(chunk: DocumentChunk, period: String, value: String, quote: String)] = []
        for chunk in originals {
            let lines = chunk.body.components(separatedBy: .newlines).map(Self.flat).filter { !$0.isEmpty }
            let headings = lines.compactMap { Self.groups(heading, $0) }
            let candidates = lines.filter { Self.has(marker, $0) }
            guard !candidates.isEmpty else { continue }
            // A statement outside a uniquely identified period could
            // contradict a candidate; do not assign it to a nearby heading.
            guard headings.count == 1, let period = headings.first,
                  Self.groups(heading, lines.first ?? "") != nil else { return nil }
            if period[1] != month || (!year.isEmpty && year != period[0]) { continue }
            // The report period alone does not make a regional subsection
            // a national count. Require the explicit nationwide section
            // and no unparsed intervening heading/forecast before the proof.
            guard lines.count > 2, Self.has(#"^(?:[0-9]{1,2}\.\s*)?전국\s+인구이동$"#, lines[1]),
                  candidates.count == 1, let quote = candidates.first, quote.utf8.count <= 240,
                  let i = lines.firstIndex(of: quote), (2...3).contains(i),
                  i == 2 || (Self.has(#"^(?:[□○•-]\s*)?"# + period[0] + #"년\s+"# + period[1]
                    + #"월\s+이동자\s*수는\s+[0-9][^\n]{1,180}[.]$"#, lines[2])
                    && !Self.has(#"예측|전망|예상|가정|추정|계획|목표|잠정|미정"#, lines[2])),
                  let values = Self.groups(statement, quote), values.count == 2,
                  let local = Decimal(string: values[0], locale: Locale(identifier: "en_US_POSIX")),
                  let cross = Decimal(string: values[1], locale: Locale(identifier: "en_US_POSIX")),
                  local >= 0, cross >= 0, local <= 100, cross <= 100, local + cross == 100 else { return nil }
            let value = withinRegion ? values[0] : values[1]
            let label = withinRegion ? "시도내 이동자는 " : "시도간 이동자는 "
            // Use a literal substring of the printed statement, never a
            // computed value. The full original remains the citation body.
            guard let span = quote.range(of: NSRegularExpression.escapedPattern(for: label + value) + #"\s*%"#,
                                         options: .regularExpression) else { return nil }
            proofs.append((chunk, period[0] + "-" + period[1], value, String(quote[span])))
        }
        guard Set(proofs.map(\.period)).count == 1, Set(proofs.map(\.value)).count == 1,
              Set(proofs.map { $0.chunk.documentID }).count == 1 else { return nil }
        for result in ranked.prefix(5) {
            guard let proof = proofs.first(where: { $0.chunk.id == result.chunk.id }) else { continue }
            let original = proof.chunk, chunk = result.chunk
            guard original.documentID == chunk.documentID, original.ordinal == chunk.ordinal,
                  original.pageNumber == chunk.pageNumber, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation, original.body.utf8.elementsEqual(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil else { continue }
            return GroundedAnswer(state: .grounded, title: "원문 구성비", summary: proof.quote,
                highlights: [], snippets: [EvidenceSnippet(title: chunk.title, body: chunk.body,
                    citation: result.citation, sourceChunkID: chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
                footerNote: "원문에 명시된 월별 전체 이동자 중 구성비를 인용했습니다.")
        }
        return nil
    }

    private static func flat(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func has(_ pattern: String, _ s: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
    private static func groups(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
}
