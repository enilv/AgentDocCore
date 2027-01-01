import Foundation

/// An event that occurred must be named and dated in the original passage;
/// planned openings and dates from unrelated entities are not substitutes.
struct CompletedReopeningDateEvidence {
    private struct DateFact: Hashable {
        let year: Int?
        let month: Int
        let day: Int

        init?(year: Int?, month: Int, day: Int) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let checked = DateComponents(year: year ?? 2000, month: month, day: day)
            guard let value = calendar.date(from: checked) else { return nil }
            let roundTrip = calendar.dateComponents([.year, .month, .day], from: value)
            guard roundTrip.year == checked.year, roundTrip.month == month, roundTrip.day == day else { return nil }
            self.year = year
            self.month = month
            self.day = day
        }
    }

    private let english: Bool
    private let patterns: [NSRegularExpression]
    private static let koDate = #"(?:(?<year>[12][0-9]{3})년\s*)?(?<month>0?[1-9]|1[0-2])\s*월\s*(?<day>0?[1-9]|[12][0-9]|3[01])\s*일"#
    private static let months = ["january","february","march","april","may","june","july","august","september","october","november","december"]
    private static let start = #"(?m)(?:^\h*(?:[○□•-]\h*)?|(?<=[.!?;])\h+)"#

    init?(_ query: String) {
        let ko = #"^\s*([가-힣A-Za-z0-9·&() -]{2,70}?)(?:은|는|이|가)\s+(?:언제|며칠에|몇\s*월\s*며칠에)\s+(?:재개관했|재개장했|재개방했|다시\s*(?:문을\s*)?열었|문을\s*다시\s*열었)(?:나요|습니까|어|어요|죠|니)?[?？]?\s*$"#
        let en = #"^\s*(?:when|on what date) did (?:the )?([a-z0-9][a-z0-9 &'’().-]{1,70}?) reopen[?]?\s*$"#
        if let name = Self.capture(ko, query) {
            english = false
            let owner = Self.subject(name, allowKoreanLineWrap: true)
            let date = "(?<date>" + Self.koDate + ")"
            let occurred = #"(?:재개관|재개장|재개방)(?:했다|하였다|했습니다|하였습니다|했다는 것이 확인되었다)|(?:다시\s*(?:문을\s*)?열(?:었다|었습니다)|문을\s*다시\s*열(?:었다|었습니다))"#
            let end = #"(?=[.!?;。\n]|$)"#
            // Permit a completed preparatory-work phrase, not arbitrary
            // words between the named subject, date and completed reopening.
            let work = #"(?:(?:내부|외부|시설|안전|환경|건물|설비|전면|부분)\s+){0,2}(?:(?:보수|보강|정비|수리|개선|개편|복구|복원|보완)\s+){0,2}(?:공사|정비|수리|점검|준비|작업)(?:을|를)\s+(?:마치고|끝내고|완료하고)\s*[,，]?\s+"#
            patterns = [
                Self.start + owner + #"(?:은|는|이|가)\s+"# + date + #"(?:에|부터)?\s+(?:"# + occurred + ")" + end,
                Self.start + date + #"(?:에|부터)?\s+"# + owner + #"(?:은|는|이|가)\s+(?:"# + occurred + ")" + end,
                Self.start + owner + #"(?:은|는|이|가)\s+"# + work + date + #"(?:에|부터)?\s+(?:"# + occurred + ")" + end,
                // If a reconditioned venue explicitly opened after restoration,
                // the venue name belongs to both clauses; no schedule is used.
                #"(?:거쳐|마치고)\s+"# + owner + #"(?:으로|로)\s+(?:복원|복구)(?:되었으며|됐으며|되었고|됐고)\s*[,，]?\s*"#
                    + date + #"(?:부터|에)\s+(?:일반|대중)에\s+(?:다시\s+)?공개(?:되었다|됐다)"# + end
            ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
        } else if let name = Self.capture(en, query) {
            english = true
            let owner = #"(?:the )?"# + Self.subject(name, allowKoreanLineWrap: false)
            let date = #"(?<date>(?<month>"# + Self.months.joined(separator: "|")
                + #")\s+(?<day>0?[1-9]|[12][0-9]|3[01])(?:st|nd|rd|th)?(?:,?\s+(?<year>[12][0-9]{3}))?)"#
            let end = #"(?=[.!?;。\n]|$)"#
            patterns = [
                Self.start + owner + #"\s+reopened(?:\s+to the public)?\s+on\s+"# + date + end,
                Self.start + #"on\s+"# + date + #",\s+"# + owner + #"\s+reopened(?:\s+to the public)?"# + end
            ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
        } else { return nil }
    }

    func answer(from results: [DocumentSearchResult]) -> GroundedAnswer {
        var hits: [(source: DocumentSearchResult, date: DateFact, printed: String, quote: String)] = []
        for result in results {
            let text = result.chunk.body
            for pattern in patterns {
                for hit in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    guard let month = Self.group("month", hit, in: text),
                          let day = Self.group("day", hit, in: text).flatMap(Int.init),
                          let printed = Self.group("date", hit, in: text),
                          let range = Range(hit.range, in: text) else { continue }
                    let numericMonth = english ? Self.months.firstIndex(of: month.lowercased()).map { $0 + 1 } : Int(month)
                    guard let numericMonth, let date = DateFact(year: Self.group("year", hit, in: text).flatMap(Int.init),
                                                                 month: numericMonth, day: day) else { continue }
                    hits.append((result, date, printed, String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
        }
        let documents = Set(hits.map { $0.source.chunk.documentID })
        let monthsAndDays = Set(hits.map { "\($0.date.month)-\($0.date.day)" })
        let statedYears = Set(hits.compactMap { $0.date.year })
        guard documents.count == 1, monthsAndDays.count == 1, statedYears.count <= 1,
              let hit = hits.first(where: { $0.date.year != nil }) ?? hits.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: english ? "Reopening date not verified" : "재개 날짜를 확인하지 못했습니다",
                summary: english ? "No single completed reopening date is verified for that place." :
                    "해당 장소에서 실제로 다시 문을 연 날짜가 하나로 확인되지 않습니다.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "예정일이나 다른 장소의 날짜는 대신 인용하지 않았습니다.")
        }
        let date = hit.printed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return GroundedAnswer(state: .grounded, title: english ? "Reopening date" : "재개 날짜",
            summary: date + "\n\n" + hit.quote, highlights: [],
            snippets: [EvidenceSnippet(title: hit.source.chunk.title, body: hit.source.chunk.body,
                                       citation: hit.source.citation, sourceChunkID: hit.source.chunk.id)],
            confidenceLabel: "원문 근거", sourceCount: 1, footerNote: "같은 장소가 실제로 다시 문을 연 원문을 인용했습니다.")
    }

    private static func subject(_ name: String, allowKoreanLineWrap: Bool) -> String {
        name.split(whereSeparator: \.isWhitespace).map { word in
            guard allowKoreanLineWrap, word.unicodeScalars.allSatisfy({ (0xAC00...0xD7A3).contains($0.value) }) else {
                return NSRegularExpression.escapedPattern(for: String(word))
            }
            return word.map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"(?:[ \t]*\n[ \t]*)?"#)
        }.joined(separator: #"\s+"#)
    }

    private static func capture(_ pattern: String, _ input: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let hit = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)),
              let range = Range(hit.range(at: 1), in: input) else { return nil }
        return String(input[range])
    }

    private static func group(_ name: String, _ match: NSTextCheckingResult, in text: String) -> String? {
        Range(match.range(withName: name), in: text).map { String(text[$0]) }
    }
}
