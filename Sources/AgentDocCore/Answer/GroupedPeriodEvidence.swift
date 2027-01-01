import Foundation
import PDFKit

/// A two-tier period axis over repeated count, subset and percentage rows.
/// Values are transcribed, never added or divided to reconstruct a total.
struct GroupedPeriodEvidence {
  private enum Measure { case total, count, percent }
  private let table: String?
  private let target: String
  private let relation: String?
  private let measure: Measure
  private let period: String
  private let annual: Bool
  private let allTypes: Bool
  private static let groups = AnnotatedPageEvidence.groups

  init?(_ query: String) {
    guard query.utf8.count <= 260 else { return nil }
    var q = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if q.last == "?" { q.removeLast() }
    if let match = Self.groups(#"^in table ([1-9]\d{0,2}), (.+)$"#, q) {
      table = match[1]
      q = match[2]
    } else {
      table = nil
    }
    for (index, name) in ["first", "second", "third", "fourth"].enumerated() {
      q = q.replacingOccurrences(of: "the " + name + " quarter of ", with: "q\(index+1) ")
    }
    // Move only a complete, delimited period. A fronted group is the
    // denominator even when the predicate mentions a second category.
    let endpoint = #"(the year ending )?q([1-4]) ([12]\d{3})"#
    let predicate = #"(involved|used|had) ([a-z][a-z -]{1,64})"#
    if let group = Self.groups(
      #"^(?:of|among) (?:all )?(?:the )?([a-z][a-z -]{1,54}?) (?:in|during) ("#
        + endpoint + #"), (how many|what share|what percentage) "# + predicate + "$", q)
    {
      let measure = group[6] == "how many" ? group[6] : group[6] + " of"
      q = "\(measure) \(group[1]) \(group[7]) \(group[8]) in \(group[2])"
    } else if let front = Self.groups(#"^(?:in|during) ("# + endpoint + #"), (.+)$"#, q) {
      q = front[5] + " in " + front[1]
    }
    guard let time = Self.groups(#"^(.+) (?:in|during) "# + endpoint + "$", q) else {
      return nil
    }
    period = time[4] + " Q" + time[3]
    annual = !time[2].isEmpty
    allTypes = time[1].hasPrefix("across all types, ")
    let core = time[1].replacingOccurrences(
      of: #"^across all types, "#, with: "", options: .regularExpression)
    if let count = Self.groups(
      #"^how many ([a-z][a-z -]{1,54}) were there( overall| in total)?$"#, core)
    {
      target = count[1]
      measure = .total
      relation = nil
    } else if let part = Self.groups(
      #"^(how many|what (?:percentage|share) of) ([a-z][a-z -]{1,54}) (?:involved|used|had) ([a-z][a-z -]{1,64})$"#,
      core)
    {
      target = part[2]
      relation = "involving " + part[3]
      measure = part[1] == "how many" ? .count : .percent
    } else {
      return nil
    }
    guard !target.hasPrefix("total "), !target.contains(" or "), !target.contains(" and ") else {
      return nil
    }
  }

  struct Choice {
    let parts: [DocumentChunk]
    let block: [String]
    let summary: String
  }

  private static func flat(_ body: String) -> [String] {
    body.split(whereSeparator: \.isNewline).map {
      $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
  }

  func select(_ chunks: [DocumentChunk]) -> Choice? {
    guard chunks.count <= 2048, chunks.reduce(0, { $0 + $1.body.utf8.count }) <= 3_000_000 else {
      return nil
    }
    var choice: Choice?
    var pagesSeen = 0
    for doc in Dictionary(grouping: chunks, by: \.documentID).values {
      for (page, parts) in Dictionary(grouping: doc, by: \.pageNumber)
      where page > 0
        && parts.contains(where: { $0.body.localizedCaseInsensitiveContains("Quarter ending") })
      {
        pagesSeen += 1
        guard pagesSeen <= 40, parts.count <= 32 else { return nil }
        let ordered = parts.sorted { $0.ordinal < $1.ordinal }
        let pairs = ordered.flatMap { part in Self.flat(part.body).map { ($0, part) } }
        let lines = pairs.map { $0.0 }
        for i in lines.indices where lines[i].lowercased() == "quarter ending year ending" {
          guard i >= 2, i + 5 < lines.count,
            let title = Self.groups(#"^Table ([1-9]\d{0,2}): .+$"#, lines[i - 2]),
            table == nil || table == title[1], lines[i + 1].contains(period)
          else { continue }
          // Other tables can repeat this calendar with no grouped
          // totals at all. Require the row hierarchy before treating
          // period labels as evidence for this query.
          guard lines[i + 3].hasPrefix("Total "),
            lines[(i + 2)...].prefix(48).contains(where: {
              $0.lowercased() == target || $0.lowercased() == "total " + target
            })
          else { continue }
          let tokens = lines[i + 1].split(separator: " ")
          guard tokens.count == 8 else { return nil }
          let keys = stride(from: 0, to: 8, by: 2).map {
            String(tokens[$0]) + " " + String(tokens[$0 + 1])
          }
          guard keys[0] != keys[1], keys[0] == keys[2], keys[1] == keys[3],
            keys.allSatisfy({ Self.groups(#"^[12]\d{3} Q[1-4]$"#, String($0)) != nil }),
            let index = keys.firstIndex(of: period)
          else { return nil }
          let column = index + (annual ? 2 : 0)
          var j = i + 2
          var names = Set<String>()
          var matched: String?
          var total: String?
          while j + 3 < lines.count {
            let name = lines[j].lowercased()
            guard Self.groups(#"^[a-z][a-z -]{1,55}$"#, name) != nil,
              lines[j + 1].hasPrefix("Total ")
            else { break }
            guard names.insert(name).inserted else { return nil }
            let rows = lines[(j + 1)...(j + 3)].map { $0.split(separator: " ").map(String.init) }
            guard
              rows.allSatisfy({
                $0.count >= 5
                  && $0.suffix(4).allSatisfy {
                    Self.groups(#"^(?:0|[1-9]\d{0,8}|[1-9]\d{0,2}(?:,\d{3}){1,3})$"#, $0) != nil
                  }
              })
            else { return nil }
            let labels = rows.map { $0.dropLast(4).joined(separator: " ").lowercased() }
            guard labels[0] == "total", labels[1].hasPrefix("number involving "),
              labels[2] == "% " + labels[1].dropFirst(7)
            else { return nil }
            if name.hasPrefix("total ") {
              guard total == nil else { return nil }
              total = String(name.dropFirst(6))
            }
            if name == target || name == "total " + target {
              guard !allTypes || name == "total " + target, matched == nil,
                relation == nil || labels[1] == "number " + (relation ?? "")
              else { return nil }
              let values = rows.map { Array($0.suffix(4))[column] }
              let n = values.compactMap { Int($0.replacingOccurrences(of: ",", with: "")) }
              guard n.count == 3, n[1] <= n[0], n[2] <= 100,
                measure != .percent || n[0] > 0
              else { return nil }
              let k = measure == .total ? 0 : measure == .count ? 1 : 2
              let detail = relation.map { " / " + $0 } ?? ""
              let result = lines[j] + detail + " → " + values[k] + (measure == .percent ? "%" : "")
              matched = result
            }
            j += 4
          }
          guard let answer = matched else { continue }
          guard choice == nil, let total, names.count >= 2,
            names.allSatisfy({ $0.hasSuffix(" " + total) }),
            !lines[j...].prefix(2).contains(where: {
              $0.hasPrefix("Total ") || $0.hasPrefix("*") || $0.hasPrefix("Note")
            }),
            !lines[(i - 2)..<j].contains(where: {
              Self.groups(#"[*†‡]|\b(?:except|excluding|unless)\b"#, $0) != nil
            })
          else { return nil }
          let scope = lines[i - 1]
          guard Self.groups(#"(?i)quarters and years ending"#, scope) != nil,
            scope.contains(String(period.prefix(4)))
          else { return nil }
          let label = (annual ? "Year ending " : "Quarter ending ") + period
          var ids = Set<UUID>()
          let evidence = pairs[(i - 2)..<j].map { $0.1 }.filter { ids.insert($0.id).inserted }
          guard evidence.count <= 5 else { return nil }
          choice = Choice(
            parts: evidence, block: Array(lines[(i - 2)..<j]),
            summary: lines[i - 2] + " / " + scope + " / " + label + " / " + answer + " (as printed)"
          )
        }
      }
    }
    return choice
  }

  // Recheck the exact block and both header tiers on the stored page.
  @MainActor static func verify(_ choice: Choice, page: PDFPage) -> Bool {
    guard page.rotation == 0, let raw = page.string, raw.utf8.count <= 48000 else { return false }
    let s = raw as NSString
    let ranges = raw.split(whereSeparator: \.isNewline).map {
      NSRange($0.startIndex..<$0.endIndex, in: raw)
    }
    let lines = ranges.map {
      s.substring(with: $0).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    let starts = lines.indices.filter { lines[$0] == choice.block[0] }
    guard starts.count == 1, let start = starts.first,
      lines.dropFirst(start).prefix(choice.block.count).elementsEqual(choice.block)
    else { return false }
    func boxes(_ index: Int, _ pattern: String) -> [CGRect] {
      guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
        return []
      }
      return regex.matches(in: raw, range: ranges[start + index]).compactMap {
        page.selection(for: $0.range)?.bounds(for: page)
      }
    }
    let groups = boxes(2, #"(?:quarter|year)\s+ending"#)
    let columns = boxes(3, #"\d{4}\s+Q[1-4]"#)
    guard groups.count == 2, columns.count == 4, groups[0].maxX < groups[1].minX else {
      return false
    }
    for k in columns.indices {
      let group = groups[k / 2]
      guard group.midY > columns[k].midY, abs(columns[k].midY - columns[0].midY) < 3,
        columns[k / 2 * 2].minX <= group.midX, group.midX <= columns[k / 2 * 2 + 1].maxX,
        k == 0 || columns[k - 1].maxX + 4 < columns[k].minX
      else { return false }
    }
    var y = columns[0].midY
    for i in 4..<choice.block.count {
      guard let line = page.selection(for: ranges[start + i])?.bounds(for: page),
        y - line.midY >= 6, y - line.midY <= 48
      else { return false }
      y = line.midY
      if i % 4 == 0 {
        guard line.maxX < columns[0].minX else { return false }
        continue
      }
      let cells = boxes(i, #"[0-9][0-9,]*"#)
      guard cells.count == 4,
        cells.indices.allSatisfy({ k in
          abs(cells[k].maxX - columns[k].maxX) < 3 && abs(cells[k].midY - y) < 3
            && (k == 0 || cells[k].minX > columns[k - 1].maxX)
        })
      else { return false }
    }
    return true
  }
}
