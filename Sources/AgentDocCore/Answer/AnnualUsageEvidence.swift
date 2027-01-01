import Foundation

/// A consumption series with an explicit date range, a standalone unit
/// and a numeric year axis. The chart between heading and table is never
/// itself a source of cells. Only complete, labelled rows may be cited.
struct AnnualUsageEvidence {
    private let titles: Set<String>
    private let labels: Set<String>
    private let years: [String]
    private let unit: String
    private static let groups = AnnotatedPageEvidence.groups

    init?(_ question: String) {
        guard question.utf8.count <= 260 else { return nil }
        let q = question.trimmingCharacters(in:.whitespacesAndNewlines)
        let subject: String
        if let m = Self.groups(#"^in the ([a-z][a-z -]{1,45}) table, how many ([a-z]{1,12}) did (?:the )?([a-z][a-z -]{1,35}) (?:use|consume) in ([12]\d{3})(?: and ([12]\d{3}))?\??$"#,q) {
            let title = m[1].lowercased()
            guard [" consumption"," demand"," usage"," use"].contains(where:title.hasSuffix) else { return nil }
            titles = [title]; unit = m[2]; subject = m[3]; years = [m[4],m[5]].filter { !$0.isEmpty }
        } else if let m = Self.groups(#"^how much ([a-z][a-z -]{1,36}) did (?:the )?([a-z][a-z -]{1,35}) (?:use|consume) in ([12]\d{3})(?: and ([12]\d{3}))?,? in ([a-z]{1,12})\??$"#,q) {
            titles = Set([" consumption"," demand"," usage"," use"].map { m[1].lowercased() + $0 })
            subject = m[2]; years = [m[3],m[4]].filter { !$0.isEmpty }; unit = m[5]
        } else { return nil }
        let label = subject.lowercased()
        var names: Set<String> = [label]
        if label.hasSuffix(" sector") { names.insert(String(label.dropLast(7))) }
        labels = names
        guard Set(years).count == years.count else { return nil }
    }

    private struct Line {
        let text: String
        let chunk: DocumentChunk
        var tokens: [String] { text.split(separator:" ").map(String.init) }
    }

    private static func lines(_ chunks: [DocumentChunk]) -> [Line] {
        chunks.sorted { $0.ordinal < $1.ordinal }.flatMap { chunk in
            chunk.body.split(whereSeparator:\.isNewline).map {
                Line(text:$0.split(whereSeparator:\.isWhitespace).joined(separator:" "),chunk:chunk)
            }
        }
    }

    private static let condition = #"[*†‡]|\b(?:except|exception|exceptions|unless|excluding|excludes|estimated|provisional|subject to|revised|correction|preliminary|projected|forecast|note|notes|only if)\b"#
    private static let number = #"^-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?$"#

    struct Grid {
        let title: String
        let heading: String
        let header: [String]
        let labels: Set<String>
        let years: [String]
        let unit: String
        let parts: [DocumentChunk]
    }

    enum Selection {
        case refuse(ClaimDecision)
        case printed(Grid)
        case text(String, [DocumentChunk])
    }

    func select(_ chunks: [DocumentChunk]) -> Selection {
        guard chunks.count <= 2048, chunks.reduce(0, { $0 + $1.body.utf8.count }) <= 3_000_000 else { return .refuse(.scanLimit) }
        var proof: (String,[DocumentChunk])?
        var inspected = 0
        var grid: Grid?
        var matchingTitles = 0
        for doc in Dictionary(grouping:chunks,by:\.documentID).values {
            let pages = Dictionary(grouping:doc,by:\.pageNumber)
            for (page,parts) in pages where parts.contains(where: { part in
                titles.contains { part.body.localizedCaseInsensitiveContains($0) }
            }) {
                inspected += 1
                guard inspected <= 32, parts.count <= 48 else { return .refuse(.scanLimit) }
                let lines = Self.lines(parts)
                for i in lines.indices {
                    guard let title = Self.groups(#"^([a-z -]+), ([12]\d{3}) (?:to|–|-) ([12]\d{3})$"#,lines[i].text),
                          titles.contains(title[1].lowercased()), years.allSatisfy({ title[2] <= $0 && $0 <= title[3] }) else { continue }
                    matchingTitles += 1
                    if matchingTitles > 1 { return .refuse(.multipleValues) }
                    let window = lines.dropFirst(i+1).prefix(40)
                    let axes = window.indices.filter { j in
                        j > i+1 && lines[j-1].text == unit && lines[j].tokens.count >= 2 &&
                        lines[j].tokens.allSatisfy { Self.groups(#"^[12]\d{3}$"#,$0) != nil }
                    }
                    guard axes.count == 1, let axis = axes.first else { return .refuse(.unitOrRelation) }
                    let header = lines[axis].tokens
                    guard header.count <= 32, header.first == title[2], header.last == title[3],
                          header == header.sorted(), Set(header).count == header.count else { return .refuse(.unitOrRelation) }
                    let indices = years.compactMap { header.firstIndex(of:$0) }
                    guard indices.count == years.count else { return .refuse(.missingPeriodOrSubject) }
                    let intervening = lines[(i+1)..<(axis-1)]
                    guard !intervening.contains(where: { Self.groups(#", [12]\d{3} (?:to|–|-) [12]\d{3}|^table \d+"#,$0.text) != nil }) else { return .refuse(.unitOrRelation) }
                    guard (pages[page+1]?.count ?? 0) <= 48 else { return .refuse(.scanLimit) }
                    let context = lines[i...].map(\.text) + Self.lines(pages[page+1] ?? []).prefix(6).map(\.text)
                    if Self.groups(Self.condition,context.joined(separator:" ")) != nil { return .refuse(.conditional) }
                    if page > 0 {
                        guard parts.count <= 5, header.count <= 12 else { return .refuse(.scanLimit) }
                        grid = Grid(title: title[1], heading: lines[i].text, header: header, labels: labels,
                                    years: years, unit: unit, parts: parts.sorted { $0.ordinal < $1.ordinal })
                        continue
                    }
                    var rows = 0
                    var detachedUntil = axis
                    for j in lines.indices.dropFirst(axis+1) {
                        if j <= detachedUntil { continue }
                        let tokens = lines[j].tokens
                        guard let first = tokens.firstIndex(where:{ Self.groups(Self.number,$0) != nil || ["..","-"].contains($0) }) else { break }
                        let values = Array(tokens.dropFirst(first))
                        if values.count != header.count && rows >= 2 && lines[j].text.hasSuffix(".") {
                            guard !labels.contains(tokens.prefix(first).joined(separator:" ").lowercased()) else {
                                return .refuse(.unitOrRelation)
                            }
                            break
                        }
                        let label = tokens.prefix(first).joined(separator:" ")
                        guard first > 0, values.count == header.count,
                              values.allSatisfy({ Self.groups(Self.number,$0) != nil || ["..","-"].contains($0) }) else {
                            return .refuse(.unitOrRelation)
                        }
                        // Some PDF text layers put several labels before one
                        // vector, followed by bare numeric vectors. Quarantine
                        // the whole run, including its first row. Never guess
                        // where one label ends and the next starts.
                        var end = j
                        while end+1 < lines.count {
                            let bare = lines[end+1].tokens
                            guard bare.count == header.count,
                                  bare.allSatisfy({ Self.groups(Self.number,$0) != nil || ["..","-"].contains($0) })
                            else { break }
                            end += 1
                        }
                        if end > j {
                            let padded = " " + label.lowercased() + " "
                            guard first > end-j, !labels.contains(where: { padded.contains(" " + $0 + " ") }) else {
                                return .refuse(.unitOrRelation)
                            }
                            detachedUntil = end
                            continue
                        }
                        rows += 1
                        guard labels.contains(label.lowercased()) else { continue }
                        guard proof == nil else { return .refuse(.multipleValues) }
                        guard indices.allSatisfy({ Self.groups(Self.number,values[$0]) != nil }) else { return .refuse(.unitOrRelation) }
                        var seen = Set<UUID>()
                        let sources = [i,axis-1,axis,j].map { lines[$0].chunk }.filter { seen.insert($0.id).inserted }
                        let pairs = zip(years,indices).map { $0 + " → " + values[$1] + " " + unit }
                        proof = (title[1] + " / " + label + " / " + pairs.joined(separator:", "), sources)
                    }
                    guard rows >= 2 else { return .refuse(.unitOrRelation) }
                }
            }
        }
        if let grid { return .printed(grid) }
        guard let (summary,evidence) = proof else { return .refuse(.missingPeriodOrSubject) }
        return .text(summary,evidence)
    }
}
