import Foundation

/// Numbered monetary tables with a fiscal row axis. Text extraction order is
/// unreliable for spreadsheet exports, so never zip a list of dates to amounts.
struct FiscalTableAmount {
  let title: String
  let column: String
  let period: String
  let year: String
  let unit: String
  let cost: Bool

  private static let groups = AnnotatedPageEvidence.groups

  init?(_ query: String) {
    guard query.utf8.count <= 300, query.contains("table "), let m = Self.groups(
      #"^(?:in table ([1-9]\d?), )?(.+?) in ([£€$] (?:thousand|million|billion))(?: according to table ([1-9]\d?))?\??$"#,
      query), m[1].isEmpty != m[4].isEmpty else { return nil }
    title = "table " + m[1] + m[4] + ":"
    unit = m[3]
    if let a = Self.groups(
      #"^what was the (grand total|total for [a-z -]{2,35}) in the (tax year ending [a-z]+) ([12]\d{3})$"#, m[2]) {
      column = a[1]
      period = a[2]
      year = a[3]
      cost = false
    } else if let a = Self.groups(
      #"^(?:what was the total estimated cost|how much did ([a-z -]{3,45}) cost) in ([12]\d{3}-\d{2})$"#, m[2]) {
      column = a[1].isEmpty ? "total" : a[1]
      period = ""
      year = a[2]
      cost = true
    } else { return nil }
  }

  // A spreadsheet export can put the header and data into consecutive
  // chunks. Keep the header as ranking context only, never as a citation.
  func splitHeaders(_ chunks: [DocumentChunk]) -> [UUID: String] {
    guard chunks.count <= 2048 else { return [:] }
    var result = [UUID: String]()
    for doc in Dictionary(grouping: chunks, by: \.documentID).values {
      for (page, parts) in Dictionary(grouping: doc, by: \.pageNumber) where page > 0 && (2...5).contains(parts.count) {
        let ordered = parts.sorted { $0.ordinal < $1.ordinal }
        if cost {
          for (a, b) in zip(ordered, ordered.dropFirst()) {
            guard a.ordinal < Int.max, a.ordinal + 1 == b.ordinal,
              a.body.utf8.count <= 8192, b.body.utf8.count <= 8192,
              let start = a.body.lowercased().split(whereSeparator: \.isNewline)
                .last(where: { $0.hasPrefix("table ") }),
              start.hasPrefix(title), start.hasSuffix("figures are in " + unit),
              let range = a.body.range(of: String(start), options: [.caseInsensitive, .backwards])
            else { continue }
            let head = String(a.body[range.lowerBound...]).lowercased()
            let values = b.body.split(whereSeparator: \.isNewline).prefix {
              Self.groups(#"^[12]\d{3}-\d\d\s+[\d,.]+(?:\s+[\d,.]+){2,}$"#, String($0)) != nil
            }
            guard values.contains(where: { $0.hasPrefix(year + " ") }),
              column.split(separator: " ").allSatisfy({ head.contains($0) }) else { continue }
            result[b.id] = SearchTextNormalizer.normalize(head)
          }
          continue
        }
        guard parts.count == 2 else { continue }
        let a = ordered[0], b = ordered[1]
        guard a.ordinal < Int.max, a.ordinal + 1 == b.ordinal,
          a.body.utf8.count <= 8192, b.body.utf8.count <= 8192 else { continue }
        let head = a.body.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let data = b.body.lowercased().split(whereSeparator: \.isWhitespace)
        guard head.hasPrefix(title), head.contains("amounts are in " + unit + "s;"),
          (" " + head + " ").contains(" " + period + " "), data.contains(Substring(year)),
          data.first?.count == 4, data.first?.allSatisfy(\.isNumber) == true,
          !data.contains("table"), data.filter({ $0.first?.isNumber == true }).count >= 8,
          column.split(separator: " ").allSatisfy({ head.split(separator: " ").contains($0) || data.contains($0) })
        else { continue }
        result[b.id] = SearchTextNormalizer.normalize(head)
      }
    }
    return result
  }

  func candidate(_ lines: [String]) -> Bool {
    guard lines.contains(where: { $0.hasPrefix(title) }) else { return false }
    // Keep competing editions even if one has an unrecognized currency.
    return lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).contains(Substring(year))
  }

  private struct Word {
    let value: String
    let box: CGRect
  }

  func verify(_ lines: [String], _ boxes: (Int, String) -> [CGRect]) -> String? {
    let titles = lines.indices.filter { lines[$0].lowercased().hasPrefix(title) }
    guard titles.count == 1, let h = titles.first,
      !lines.dropFirst(h + 1).contains(where: { $0.lowercased().hasPrefix("table ") }),
      let legend = lines.indices.dropFirst(h).prefix(6).first(where: {
        let s = lines[$0].lowercased()
        return s.hasSuffix("figures are in " + unit) || s.hasPrefix("amounts are in " + unit + "s;")
      }),
      let top = boxes(legend, #".+"#).first, legend + 1 < lines.count
    else { return nil }
    var words = [Word]()
    for i in lines.indices.dropFirst(legend + 1) {
      let tokens = lines[i].lowercased().split(separator: " ")
      guard words.count + tokens.count <= 750 else { return nil }
      let bounds = boxes(i, #"\S+"#)
      guard bounds.count == tokens.count else { return nil }
      for (token, rect) in zip(tokens, bounds) where rect.midY < top.midY {
        words.append(Word(value: String(token), box: rect))
      }
    }
    // A change footer may repeat both year labels on the same left axis.
    let footer = cost ? words.first { word in
      word.value == "change" && words.contains {
        $0.value == "%" && abs($0.box.midY - word.box.midY) < 3
          && (0...12).contains(word.box.minX - $0.box.maxX)
      }
    } : nil
    let dates = words.filter {
      $0.box.midX < top.minX + 75 && $0.box.midY > (footer?.box.midY ?? -.infinity)
        && Self.groups(cost ? #"^[12]\d{3}-\d\d$"# : #"^[12]\d{3}$"#, $0.value) != nil
    }.sorted { $0.box.midY > $1.box.midY }
    guard let first = dates.first else { return nil }
    let axis = dates.filter { abs($0.box.midX - first.box.midX) < 5 }
    let years = axis.map(\.value)
    guard axis.count >= 2, Set(years).count == axis.count,
      years == years.sorted() || years == years.sorted(by: >),
      zip(axis, axis.dropFirst()).allSatisfy({ (8...44).contains($0.box.midY - $1.box.midY) }),
      let date = axis.first(where: { $0.value == year }) else { return nil }
    let header = words.filter { $0.box.midY > first.box.midY + 5 }
    let row = words.filter { abs($0.box.midY - date.box.midY) < 3 && $0.box.minX > date.box.maxX }
      .sorted { $0.box.minX < $1.box.minX }
    guard row.count >= 2, zip(row, row.dropFirst()).allSatisfy({ $0.box.maxX < $1.box.minX }) else { return nil }
    let value: String?
    if cost {
      guard lines[h].lowercased().contains("estimated costs ") else { return nil }
      value = costCell(header, row)
    } else {
      guard stack(header, at: first.box.midX) == period,
        !row.contains(where: { ["<", ">", "than", "except", "excluding"].contains($0.value) })
      else { return nil }
      let cells = row.filter { stack(header, at: $0.box.midX) == column }
      guard cells.count == 1, let chosen = cells.first,
        axis.allSatisfy({ label in
          words.filter {
            abs($0.box.midY - label.box.midY) < 3 && abs($0.box.midX - chosen.box.midX) < 4
          }.count == 1
        }) else { return nil }
      value = chosen.value
    }
    guard let value, Self.groups(#"^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?$"#, value) != nil else { return nil }
    return lines[h] + " / " + column + " / " + (period.isEmpty ? "" : period + " ") + year
      + " → " + value + " " + unit
  }

  // Match every tier of the centered header, not just its last word.
  private func stack(_ header: [Word], at x: CGFloat) -> String {
    let nearby = header.filter { abs($0.box.midX - x) < 23 }
    let sorted = nearby.sorted { $0.box.midY > $1.box.midY }
    var parts = [String]()
    var i = 0
    while i < sorted.count {
      let tier = sorted[i...].prefix { abs($0.box.midY - sorted[i].box.midY) < 3 }
        .sorted { $0.box.minX < $1.box.minX }
      guard let left = tier.first, let right = tier.last,
        abs((left.box.minX + right.box.maxX) / 2 - x) < 4 else { return "" }
      parts += tier.map(\.value)
      i += tier.count
    }
    return parts.joined(separator: " ")
  }

  private func costCell(_ header: [Word], _ row: [Word]) -> String? {
    let costs = header.filter { $0.value == "cost" }.sorted { $0.box.maxX < $1.box.maxX }
    guard costs.count >= 2, row.count == costs.count * 2 + 1,
      let total = row.last, let base = costs.first else { return nil }
    let upper = header.filter { $0.box.midY > base.box.midY + 12 }
    // The final heading can be centered over a right-aligned amount.
    // Require the whole heading in the last column, beyond the last share.
    let lastShare = row[row.count - 2]
    let final = upper.filter { $0.box.midX > lastShare.box.maxX }
    guard final.count == 1, let heading = final.first, heading.value == "total",
      heading.box.minX > lastShare.box.maxX,
      total.box.minX <= heading.box.midX, heading.box.midX <= total.box.maxX
    else { return nil }
    var matches = [String]()
    for (i, label) in costs.enumerated() {
      let cell = row[2 * i], share = row[2 * i + 1]
      guard abs(label.box.maxX - cell.box.maxX) < 3,
        header.contains(where: { $0.value == "%" && $0.box.midX > cell.box.maxX
          && $0.box.midX < share.box.maxX && abs($0.box.midY - label.box.midY) < 5 }),
        header.contains(where: { $0.value == "total" && abs($0.box.maxX - share.box.maxX) < 3 })
      else { return nil }
      let words = upper.filter {
        $0.box.midX > cell.box.minX - 10 && $0.box.midX < share.box.maxX && !$0.value.allSatisfy(\.isNumber)
      }
      if words.map(\.value).joined(separator: " ") == column { matches.append(cell.value) }
    }
    if column == "total" { return total.value }
    return matches.count == 1 ? matches.first : nil
  }
}
