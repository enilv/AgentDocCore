import Foundation

/// A rectangular text table with one unit. Never infer a missing cell by
/// shifting its neighbours. Every cited line must belong to one physical page.
struct MatrixEvidence {
    private let topic: String
    private let row: String
    private let unit: String
    private let columns: [String]
    private let edition: String?
    private static let match = AnnotatedPageEvidence.groups

    // Only a closed list of *other* excluded rows can be kept as a
    // qualification. Unknown or overlapping scopes still veto the cell.
    private func unrelatedOmission(_ note: String) -> Bool {
        guard edition != nil, !note.contains(row),
              let list = Self.match(#"^[*] ((?:[가-힣]{2,8}, ){1,10}[가-힣]{2,8}) 지역(?:은|는) [가-힣 ]{1,36} 표에서 제외$"#,note),
              !list[1].components(separatedBy:", ").contains(where: { row.contains($0) }) else { return false }
        return true
    }

    init?(_ question: String) {
        guard question.utf8.count <= 300 else { return nil }
        let q = question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = Self.match(#"^in the ([a-z][a-z -]{1,50}) table, how many ([a-z]{2,18}) did ([a-z][a-z -]{1,32}) have in ([12]\d{3})(?: and ([12]\d{3}))?\??$"#, q) {
            topic = m[1]; unit = m[2]; row = m[3]; edition = nil
            columns = [m[4],m[5]].filter { !$0.isEmpty }
        } else if let m = Self.match(#"^([가-힣 ]{2,40}) 표에서 ([가-힣]{1,16})의 ([12]\d{3})년(?:과 ([12]\d{3})년)?(?: 수치)?(?:은|는) (?:각각 )?몇 ?([가-힣]{1,6}?)(?:이야|야|이었어|였어|인가요)\??$"#, q) {
            topic = m[1]; row = m[2]; unit = m[5]; edition = nil
            columns = [m[3],m[4]].filter { !$0.isEmpty }
        } else if let m = Self.match(#"^([12]\d{3})년 ([가-힣 ]{2,32}) 표에서 ([가-힣]{1,16})의 ([0-9]{1,2}[가-힣]{1,4}(?: 이상| 이하)?|합계)(?: [가-힣]{1,6})?(?:은|는) 몇 ?([가-힣]{1,6}?)(?:이야|야|이었어|였어|인가요)\??$"#, q) {
            edition = m[1]; topic = m[2]; row = m[3]; columns = [m[4]]; unit = m[5]
            let tail = q.components(separatedBy: "의 ").last ?? ""
            guard ["은","는"," " + unit + "은"," " + unit + "는"].contains(where: { tail.hasPrefix(m[4] + $0 + " 몇") }) else { return nil }
        } else { return nil }
        guard Set(columns).count == columns.count else { return nil }
    }

    private struct Line {
        let value: String
        let chunk: DocumentChunk
    }

    private static func lines(_ chunks: [DocumentChunk]) -> [Line] {
        chunks.sorted { $0.ordinal < $1.ordinal }.flatMap { chunk in
            chunk.body.split(whereSeparator: \.isNewline).map {
                Line(value: $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator:" "), chunk: chunk)
            }
        }
    }

    private func heading(_ line: String) -> Bool {
        let clean = line.replacingOccurrences(of: #"^(?:\d+[.] |table \d+[.:] )"#, with: "", options: .regularExpression)
        return clean == topic || (edition != nil && clean.hasSuffix("별 " + topic))
    }

    func resolve(_ chunks: [DocumentChunk], results: inout [DocumentSearchResult]) -> (ClaimDecision, GroundedAnswer?) {
        guard chunks.count <= 2048, chunks.reduce(0, { $0 + $1.body.utf8.count }) <= 3_000_000 else { return (.scanLimit,nil) }
        var hits = [(String,[DocumentChunk])]()
        var inspected = 0
        for source in Dictionary(grouping: chunks, by: \.documentID).values {
            let pages = Dictionary(grouping: source, by: \.pageNumber)
            for (number, parts) in pages where parts.contains(where: { $0.body.localizedCaseInsensitiveContains(topic) }) {
                inspected += 1
                guard inspected <= 40, parts.count <= 64 else { return (.scanLimit,nil) }
                let lines = Self.lines(parts)
                for i in lines.indices where heading(lines[i].value) {
                    // Contents entries and other breakdowns can repeat the same
                    // heading. Only inspect dated grids with this dimension.
                    if edition != nil {
                        guard i+2 < lines.count, lines[i+1].value.contains("단위"),
                              columns.allSatisfy({ lines[i+2].value.contains($0) }) else { continue }
                    }
                    if let edition {
                        guard i > 0, let date = Self.match(#"^([12]\d{3})년(?: [가-힣 ]{1,25})?$"#,lines[i-1].value) else { return (.missingPeriodOrSubject,nil) }
                        guard date[1] == edition else { continue }
                        if Self.match("잠정|추정|예외|제외|계획|전망", date[0]) != nil { return (.conditional,nil) }
                    }
                    let start = edition == nil ? i : i-1
                    guard i+3 < lines.count,
                          let legend = Self.match(#"^(?:\((?:단위|units?) *: *([a-z가-힣%]+)\)|units? *: *([a-z]+))$"#, lines[i+1].value),
                          legend[1] + legend[2] == unit else { return (.unitOrRelation,nil) }
                    let header = lines[i+2].value.replacingOccurrences(of: #"(\d+[가-힣]+) (이상|이하)"#, with: "$1_$2", options: .regularExpression)
                    var labels = header.split(separator:" ").map { String($0).replacingOccurrences(of:"_",with:" ") }
                    guard labels.count >= 3, labels.count <= 25,
                          ["구분","지역","region","area","category","site","year","name"].contains(labels.removeFirst()) else { return (.unitOrRelation,nil) }
                    if edition == nil {
                        guard labels.allSatisfy({ Self.match(#"^[12]\d{3}년?$"#,$0) != nil }) else { return (.unitOrRelation,nil) }
                        labels = labels.map { String($0.prefix(4)) }
                    } else if !labels.allSatisfy({ Self.match(#"^(?:합계|\d+[가-힣]+(?: 이상| 이하)?)$"#,$0) != nil }) {
                        return (.unitOrRelation,nil)
                    }
                    guard Set(labels).count == labels.count else { return (.multipleValues,nil) }
                    let indices = columns.compactMap { labels.firstIndex(of:$0) }
                    guard indices.count == columns.count else { continue }
                    let following = pages[number+1] ?? []
                    guard following.count <= 64 else { return (.scanLimit,nil) }
                    let next = Self.lines(following).prefix(12)
                    // Context can veto an answer. Never attach next-page numbers to this header.
                    let body = lines[(i+3)...]
                    let section = body.prefix { Self.match(#"^(?:\d+[.] |table \d+|-\s*\d+\s*-$)"#,$0.value) == nil }
                    let notes = section.filter { unrelatedOmission($0.value) }
                    guard notes.count <= 1 else { return (.conditional,nil) }
                    let context = (lines.prefix(i).suffix(2).map(\.value) + section.filter { !unrelatedOmission($0.value) }.map(\.value) + next.map(\.value)).joined(separator:" ")
                    if Self.match(#"제외|예외|주석|단,|다만|잠정|추정|정정|단서|†|‡|\b(?:except|unless|forecast|projected|notes|subject to|excluding|excludes|revised|provisional|preliminary|estimated|however|only if|note|correction)\b"#, context) != nil {
                        return (.conditional,nil)
                    }
                    for j in section.indices {
                        let text = lines[j].value
                        if unrelatedOmission(text) { continue }
                        let cells = text.split(separator:" ").map(String.init)
                        guard cells.count > labels.count else { return (.unitOrRelation,nil) }
                        let values = Array(cells.suffix(labels.count))
                        let key = cells.dropLast(labels.count).joined(separator:" ")
                        guard Self.match(#"^[a-z가-힣][a-z가-힣 -]*$"#,key) != nil,
                              values.allSatisfy({ Self.match(#"^(?:\*|-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?)$"#,$0) != nil }) else { return (.unitOrRelation,nil) }
                        guard key == row else { continue }
                        guard indices.allSatisfy({ values[$0] != "*" }) else { return (.unitOrRelation,nil) }
                        var ids = Set<UUID>()
                        let evidence = ([start,i,i+1,i+2,j].map { lines[$0].chunk } + notes.map(\.chunk)).filter { ids.insert($0.id).inserted }
                        guard evidence.count <= 5 else { return (.scanLimit,nil) }
                        let pairs = zip(columns,indices).map { $0 + " → " + values[$1] + " " + unit }
                        let title = edition.map { $0 + "년 " + topic } ?? topic
                        let suffix = notes.first.map { " (" + $0.value + ")" } ?? ""
                        hits.append((title + " / " + row + " / " + pairs.joined(separator:", ") + suffix, evidence))
                        if hits.count > 1 { return (.multipleValues,nil) }
                    }
                }
            }
        }
        guard let (summary, evidence) = hits.first else { return (.missingPeriodOrSubject,nil) }
        return Self.publish(summary,evidence,results:&results)
    }

    static func publish(_ summary: String, _ evidence: [DocumentChunk],
                        results: inout [DocumentSearchResult]) -> (ClaimDecision,GroundedAnswer?) {
        let ids = Set(evidence.map(\.id))
        let ranked = evidence.map { DocumentSearchResult(chunk:$0, score:1, matchedTerms:[], sourceLabel:"Table evidence") }
        results = Array((ranked + results.filter { !ids.contains($0.chunk.id) }).prefix(5))
        let citations = evidence.map { EvidenceSnippet(title:$0.title, body:$0.body, citation:$0.citation, sourceChunkID:$0.id) }
        return (.bound, GroundedAnswer(state:.grounded, title:"표에서 확인", summary:summary, highlights:[], snippets:citations,
            confidenceLabel:"원문 확인", sourceCount:1, footerNote:"표의 열 제목과 행, 단위를 함께 확인했습니다."))
    }
}
