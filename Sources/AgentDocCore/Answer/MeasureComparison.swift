import Foundation
import PDFKit

/// Match a printed currency row or a self-contained change statement.
/// Never infer a scale, subtract adjacent values, or choose the newest edition.
enum MeasureComparison {
  case fiscal(FiscalTableAmount)
  case paired(TableSearchContext)
  case period(table: String, row: String, span: String, year: String, unit: String)
  case annual(table: String, target: String, year: String, unit: String)
  case worth(phrase: String, year: String)
  case money(row: String, subject: String, year: String, unit: String, compare: Bool)
  case change(subject: String, place: String, year: String, baseline: String)

  private static let groups = AnnotatedPageEvidence.groups
  private static let number = #"-?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,12})(?:\.[0-9]+)?"#
  init?(_ request: String) {
    guard request.utf8.count <= 300 else { return nil }
    let q = request.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if let amount = FiscalTableAmount(q) {
      self = .fiscal(amount)
      return
    }
    if let context = TableSearchContext(q), context.measure != nil {
      self = .paired(context)
      return
    }
    if let m = Self.groups(
      #"^(?:in table ([1-9]\d?), )?how much was ([a-z -]{2,65}) from ([a-z]+ to [a-z]+) ([12]\d{3}) in ((?:thousand|million|billion) [a-z]{2,24})(?: according to table ([1-9]\d?))?\??$"#,
      q), m[1].isEmpty != m[6].isEmpty,
      request.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(" " + m[5])
    {
      self = .period(table: m[1] + m[6], row: m[2], span: m[3], year: m[4], unit: m[5])
    } else if let m = Self.groups(
      #"^(?:in table ([1-9]\d?), )?what was ([a-z -]{3,80}) in ([12]\d{3}) in ((?:thousand|million|billion) [a-z]{2,24})(?: according to table ([1-9]\d?))?\??$"#,
      q), m[1].isEmpty != m[5].isEmpty
    {
      // Accept spelled-out lowercase units, never case-fold an SI symbol.
      guard let word = m[4].split(separator: " ").last,
        Self.groups(#"\s(?-i:"# + word + #")(?:\s+according\s+to\s+table\s+\d+)?\??\s*$"#, request) != nil
      else { return nil }
      self = .annual(table: m[1] + m[5], target: m[2], year: m[3], unit: m[4])
    } else if let m = Self.groups(
      #"^(?:in ([12]\d{3}), )?what (?:were|was) ([a-z -]{2,32}) of ([a-z -]{2,75}?)(?: in ([12]\d{3}))?,? in ([£$€] (?:thousand|million|billion))(, and how did that compare with the previous peak)?\??$"#,
      q),
      m[1].isEmpty != m[4].isEmpty
    {
      self = .money(row: m[2], subject: m[3], year: m[1] + m[4], unit: m[5], compare: !m[6].isEmpty)
    } else if let m = Self.groups(
      #"^(?:in ([12]\d{3}), )?(?:how much (?:was|were) ([a-z -]{3,110}) worth|what was the value of ([a-z -]{3,110}?))(?: in ([12]\d{3}))?\??$"#,
      q), m[1].isEmpty != m[4].isEmpty
    {
      self = .worth(phrase: m[2] + m[3], year: m[1] + m[4])
    } else if let m = Self.groups(
      #"^how many ([a-z -]{2,56}) were there (on the [a-z -]{2,32}|in [a-z -]{2,32}) in ([12]\d{3}), and how did that change from ([12]\d{3})\??$"#,
      q), m[3] > m[4]
    {
      self = .change(subject: m[1], place: m[2], year: m[3], baseline: m[4])
    } else {
      return nil
    }
  }

  // Resolve both noun orderings from printed labels. Count competing tables
  // before checking units so an incomplete legend cannot break an edition tie.
  private struct Binding {
    let heading: Int
    let subject: String
    let row: String
    let unit: String
  }

  private static func bindings(_ lines: [String], phrase: String, year: String) -> [Binding] {
    var matches = [Binding]()
    for i in lines.indices where i > 0 && lines[i].split(separator: " ").contains(Substring(year)) {
      let legend = lines[i - 1]
      for line in lines.dropFirst(i + 1).prefix(24) {
        if line.hasPrefix("source:") { break }
        let row = line.split(separator: " ").prefix { token in
          token.first?.isLetter == true
        }.joined(separator: " ")
        guard !row.isEmpty else { continue }
        // Derive the subject independently of the currency notation. An unknown
        // suffix can veto a tie but can never supply a unit during verification.
        var subject: String
        if phrase.hasPrefix(row + " of ") {
          subject = String(phrase.dropFirst(row.count + 4))
        } else if phrase.hasSuffix(" " + row) {
          subject = String(phrase.dropLast(row.count + 1))
          if legend.hasPrefix(subject + "s"), groups(#"[a-z]{2}[bdfgklmnprt]$"#, subject) != nil {
            subject += "s"
          }
        } else { continue }
        guard !subject.isEmpty, subject.count <= 75,
          legend == subject || legend.hasPrefix(subject + " ")
        else { continue }
        let unit = String(legend.dropFirst(subject.count)).trimmingCharacters(in: .whitespaces)
        matches.append(Binding(heading: i - 1, subject: subject, row: row, unit: unit))
        if matches.count > 1 { return matches }
      }
    }
    return matches
  }

  func candidate(_ chunks: [DocumentChunk]) -> [DocumentChunk]? {
    guard chunks.count <= 2048, chunks.reduce(0, { $0 + $1.body.utf8.count }) <= 3_000_000 else {
      return nil
    }
    var result: [DocumentChunk]?
    for doc in Dictionary(grouping: chunks, by: \.documentID).values {
      for (page, parts) in Dictionary(grouping: doc, by: \.pageNumber) where page > 0 {
        let ordered = parts.sorted { $0.ordinal < $1.ordinal }
        let lines = ordered.flatMap {
          $0.body.lowercased().split(whereSeparator: \.isNewline).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
          }
        }
        switch self {
        case .fiscal(let amount):
          guard amount.candidate(lines) else { continue }
        case .paired(let context):
          // Numbering restarts in each publication. Keep every edition
          // carrying this row, including those with an unsupported legend.
          guard lines.contains(where: { $0.hasPrefix(context.title) }),
            lines.contains(where: { $0.hasPrefix(context.row + " ") }) else { continue }
        case .annual(let table, _, _, _), .period(let table, _, _, _, _):
          guard lines.contains(where: { $0.hasPrefix("table " + table + ": ") }) else { continue }
        case .worth(let phrase, let year):
          let matches = Self.bindings(lines, phrase: phrase, year: year)
          if matches.isEmpty { continue }
          guard matches.count == 1 else { return nil }
        case .money(let row, let subject, let year, _, _):
          guard
            lines.indices.contains(where: { i in
              i + 1 < lines.count && lines[i].hasPrefix(subject + " ")
                && lines[i + 1].split(separator: " ").contains(Substring(year))
                && lines.dropFirst(i + 2).prefix(24).contains(where: { $0.hasPrefix(row + " ") })
            })
          else { continue }
        case .change(let subject, let place, let year, _):
          let text = lines.joined(separator: " ").replacingOccurrences(of: ",", with: "")
          guard text.contains("in " + year + " there were "), text.contains(subject + " " + place)
          else { continue }
        }
        guard result == nil, ordered.count <= 5 else { return nil }
        result = ordered
      }
    }
    return result
  }

  @MainActor func verify(_ page: PDFPage, parts: [DocumentChunk]) -> String? {
    guard let first = parts.first, page.rotation == 0, let raw = page.string,
      raw.utf8.count < 48000,
      DocumentImportService.chunks(onPage: raw, pageNumber: first.pageNumber, startingOrdinal: 0)
        .map(\.body) == parts.map(\.body)
    else { return nil }
    let ranges = raw.split(whereSeparator: \.isNewline).map {
      NSRange($0.startIndex..<$0.endIndex, in: raw)
    }
    let lines = ranges.map {
      (raw as NSString).substring(with: $0).split(whereSeparator: \.isWhitespace).joined(
        separator: " ")
    }
    func boxes(_ i: Int, _ pattern: String) -> [CGRect] {
      guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
      return regex.matches(in: raw, range: ranges[i]).compactMap {
        page.selection(for: $0.range)?.bounds(for: page)
      }
    }
    switch self {
    case .fiscal(let amount):
      return amount.verify(lines, boxes)
    case .paired(let context):
      return Self.pairedValue(lines, boxes, context) {
        PDFTableCellGeometry.hasIsolatedInk(page, $0, nextGlyph: $1)
      }
    case .period(let table, let row, let span, let year, let unit):
      return Self.periodValue(lines, boxes, table: table, row: row, span: span, year: year, unit: unit)
        ?? Self.columnPeriodValue(lines, boxes, table: table, row: row, span: span, year: year, unit: unit)
    case .annual(let table, let target, let year, let unit):
      return Self.annualValue(lines, boxes, table: table, target: target, year: year, unit: unit)
    case .worth(let phrase, let year):
      let matches = Self.bindings(lines.map { $0.lowercased() }, phrase: phrase, year: year)
      guard matches.count == 1, let b = matches.first,
        Self.groups(#"^[£$€] (?:thousand|million|billion)$"#, b.unit) != nil
      else { return nil }
      let words = boxes(b.heading, #"\S+"#)
      guard words.count == b.subject.split(separator: " ").count + 2, let firstWord = words.first,
        words.allSatisfy({ abs($0.midY - firstWord.midY) < 3 }),
        zip(words, words.dropFirst()).allSatisfy({ $0.maxX <= $1.minX })
      else { return nil }
      return Self.money(row: b.row, subject: b.subject, year: year, unit: b.unit, compare: false)
        .verify(page, parts: parts)
    case .change(let subject, let place, let year, let baseline):
      let words = subject.split(separator: " ").joined(separator: ",? ")
      let pattern =
        "^In " + year + ",? there were " + Self.number + " " + words + ",? " + place
        + ",? which is (?:a decrease|an increase) of " + Self.number + " \\(" + Self.number
        + "%\\) from " + baseline + #"\.(?: |$)"#
      var found: String?
      for i in lines.indices where lines[i].lowercased().hasPrefix("in " + year) {
        var sentence = ""
        var previous: CGRect?
        for j in i..<min(lines.count, i + 5) {
          guard let box = page.selection(for: ranges[j])?.bounds(for: page) else { return nil }
          if let previous {
            guard abs(previous.minX - box.minX) < 6, (5...35).contains(previous.midY - box.midY)
            else { break }
          }
          previous = box
          sentence += (sentence.isEmpty ? "" : " ") + lines[j]
          if let match = Self.groups(pattern, sentence) {
            guard found == nil else { return nil }
            found = match[0].trimmingCharacters(in: .whitespaces)
            break
          }
        }
      }
      return found
    case .money(let row, let subject, let year, let unit, let compare):
      let headings = lines.indices.filter { lines[$0].lowercased() == subject + " " + unit }
      guard headings.count == 1, let h = headings.first, h + 2 < lines.count else { return nil }
      let years = lines[h + 1].split(separator: " ").map(String.init)
      guard (2...12).contains(years.count), years == years.sorted(),
        Set(years).count == years.count,
        years.allSatisfy({ Self.groups(#"^[12]\d{3}$"#, $0) != nil }),
        let col = years.firstIndex(of: year)
      else { return nil }
      let header = boxes(h + 1, #"\d{4}"#)
      guard header.count == years.count,
        let legend = page.selection(for: ranges[h])?.bounds(for: page),
        (6...40).contains(legend.midY - header[0].midY)
      else { return nil }
      var y = header[0].midY
      var names = Set<String>()
      var value: String?
      var end = h + 2
      while end < lines.count && !lines[end].hasPrefix("Source:") {
        let tokens = lines[end].split(separator: " ").map(String.init)
        let name = tokens.dropLast(years.count).joined(separator: " ").lowercased()
        let cells = boxes(end, Self.number)
        guard Self.groups(#"^[a-z][a-z -]+$"#, name) != nil, names.insert(name).inserted,
          tokens.suffix(years.count).allSatisfy({ Self.groups("^" + Self.number + "$", $0) != nil }
          ),
          cells.count == header.count, (6...40).contains(y - cells[0].midY),
          cells.indices.allSatisfy({ k in
            abs(cells[k].maxX - header[k].maxX) < 3 && abs(cells[k].midY - cells[0].midY) < 3
              && abs(header[k].midY - header[0].midY) < 3
              && (k == 0 || cells[k].minX > header[k - 1].maxX)
          })
        else { return nil }
        y = cells[0].midY
        if name == row {
          guard PDFTableCellGeometry.hasIsolatedInk(page, cells[col]) else { return nil }
          value = Array(tokens.suffix(years.count))[col]
        }
        end += 1
      }
      guard let value, names.count >= 2, end < lines.count,
        Self.groups(
          #"[*†‡]|\b(?:except|excluding|revised|provisional|estimated|unless)\b"#,
          lines[h...].joined(separator: " ")) == nil
      else { return nil }
      let summary = subject + " / " + row + " / " + year + " → " + value + " " + unit
      if !compare { return summary }
      let amount = String(unit.prefix(1)) + value + String(unit.dropFirst())
      let prose = lines.dropFirst(end + 1).joined(separator: " ")
      let literal = NSRegularExpression.escapedPattern(for: amount)
      let pattern =
        #"(?:^|\. )(In "# + year + #", (?:(?-i:[A-Z]{2,4}) )?"# + row + #" (?:was|were) "# + literal
        + #", [0-9]+(?:\.[0-9]+)?% (?:higher|lower) than the previous peak in [12]\d{3}\.)"#
      guard let peak = AnnotatedPageEvidence.soleMatch(pattern, prose), peak.count == 2,
        let comparison = Self.groups(#"previous peak in ([12]\d{3})"#, peak[1]),
        comparison[1] < year
      else { return nil }
      return summary + " / " + peak[1]
    }
  }

  // The printed scale applies to quantities. The percentage and direction
  // glyph alongside each quantity are layout checks, never answer values.
  static func pairedValue(
    _ lines: [String], _ boxes: (Int, String) -> [CGRect], _ context: TableSearchContext,
    acceptsCell: (CGRect, CGRect) -> Bool = { _, _ in true }
  ) -> String? {
    let lower = lines.map { $0.lowercased() }
    let titles = lower.indices.filter { lower[$0].hasPrefix(context.title) }
    guard titles.count == 1, let h = titles.first, let measure = context.measure,
      context.year.contains("/"), measure.split(separator: " ").count >= 2 else { return nil }
    let scalePrefix = context.year + " figure ("
    let scales = lower.indices.dropFirst(h + 1).prefix(4).filter { lower[$0].hasPrefix(scalePrefix) }
    guard scales.count == 1, let scale = scales.first, scale + 2 < lines.count else { return nil }
    let above = lower[scale] == scalePrefix + context.unit + "s) and change compared with previous year"
    let header = above ? scale + 1 : scale - 1
    let pattern = #"(?i)\b"# + measure.components(separatedBy: " ").joined(separator: #"\s+"#) + #"\b"#
    let labels = boxes(header, pattern)
    guard labels.count == 1, let heading = labels.first,
      let legend = boxes(scale, #".+"#).first,
      (5...35).contains(above ? legend.midY - heading.midY : heading.midY - legend.midY),
      groups(#"[*†‡]|\b(?:except|excluding|unless|provisional|revised)\b"#,
             lines[h...].joined(separator: " ")) == nil
    else { return nil }
    if !above {
      // A shared legend below the metrics may have an unrelated definition
      // in the next column. Only use the horizontal span it actually covers.
      let definition = scalePrefix + context.unit.prefix(1) + "=" + context.unit + "s) and change"
      let comparison = "compared with the previous year"
      for (j, text) in [(scale, definition), (scale + 1, comparison)] {
        guard lower[j].hasPrefix(text) else { return nil }
        let literal = NSRegularExpression.escapedPattern(for: String(text))
          .replacingOccurrences(of: " ", with: #"\s+"#)
        guard let part = boxes(j, "(?i)^" + literal + #"\b"#).first,
          part.minX <= heading.midX, heading.midX <= part.maxX,
          (5...42).contains(heading.midY - part.midY),
          !boxes(j, #"\S+"#).contains(where: { $0.midX > part.maxX && $0.minX < heading.maxX })
        else { return nil }
      }
    }
    let dataStart = above ? header + 1 : scale + 2
    let rows = lower.indices.dropFirst(dataStart).filter {
      lower[$0].hasPrefix(context.row + " ") && lower[$0].dropFirst(context.row.count + 1).first?.isNumber == true
    }
    guard rows.count == 1, let i = rows.first, i - header <= 32,
      let name = boxes(i, #"^[A-Za-z -]*[A-Za-z]"#).first, name.maxX < heading.minX,
      (6...350).contains(heading.midY - name.midY)
    else { return nil }
    let fields = lines[i].dropFirst(context.row.count + 1).split(separator: " ").map(String.init)
    let cells = boxes(i, number + "%?")
    let glyphs = boxes(i, #"[^\x00-\x7F]"#)
    guard (6...24).contains(fields.count), fields.count.isMultiple(of: 3),
      cells.count == fields.count / 3 * 2, glyphs.count == fields.count / 3,
      cells.allSatisfy({ abs($0.midY - name.midY) < 3 }),
      zip(cells, cells.dropFirst()).allSatisfy({ $0.maxX < $1.minX })
    else { return nil }
    var selected: String?
    for k in 0..<(fields.count / 3) {
      let value = fields[3 * k]
      let marker = fields[3 * k + 1]
      guard groups("^" + number + "$", value) != nil,
        marker.count == 1, marker.first?.isASCII == false, marker.first?.isNumber == false,
        glyphs[k].minX > cells[2 * k].maxX, glyphs[k].maxX < cells[2 * k + 1].minX,
        abs(glyphs[k].midY - name.midY) < 3,
        groups("^" + number + "%$", fields[3 * k + 2]) != nil else { return nil }
      let pair = cells[2 * k].union(cells[2 * k + 1])
      if abs(pair.midX - heading.midX) > (above ? 5 : pair.width / 4) { continue }
      guard selected == nil,
        above ? (heading.minX >= pair.minX - 8 && heading.maxX <= pair.maxX + 8)
          : (heading.minX < glyphs[k].midX && glyphs[k].midX < heading.maxX),
        !boxes(header, #"\S+"#).contains(where: {
          $0.midX >= pair.minX && $0.midX <= pair.maxX && !heading.contains(CGPoint(x: $0.midX, y: $0.midY))
        }) else { return nil }
      for j in dataStart..<i {
        guard !lower[j].hasPrefix("table "),
          !boxes(j, #"\S+"#).contains(where: {
            $0.midX >= pair.minX && $0.midX <= pair.maxX && $0.midY > name.midY
              && $0.midY < heading.midY && $0.width > 0
              && !lines[j].hasSuffix("%")
          }) else { return nil }
      }
      guard acceptsCell(cells[2 * k], glyphs[k]) else { return nil }
      selected = value
    }
    guard let selected else { return nil }
    return context.title + " " + context.row + " / " + context.year + " → "
      + selected + " " + context.unit + " " + measure
  }

  // Some PDFs emit entire header columns before the next column. Require
  // an intact target line even when neighboring subrows are interleaved.
  static func columnPeriodValue(
    _ lines: [String], _ boxes: (Int, String) -> [CGRect],
    table: String, row: String, span: String, year: String, unit: String
  ) -> String? {
    let titles = lines.indices.filter { lines[$0].lowercased().hasPrefix("table " + table + ": ") }
    guard titles.count == 1, let h = titles.first, h + 2 < lines.count,
      let change = lines.indices.dropFirst(h + 2).prefix(36).first(where: {
        lines[$0].lowercased() == "% change"
      }), change >= h + 10, change + 2 < lines.count,
      let notes = lines.indices.dropFirst(change + 2).first(where: { lines[$0].lowercased() == "notes" }),
      groups(#"[*†‡]|\b(?:excluding|except|unless)\b"#, lines[h...].joined(separator: " ")) == nil
    else { return nil }
    let caption = lines[h] + " " + lines[h + 1]
    let months = span.components(separatedBy: " to ")
    guard months.count == 2, caption.hasSuffix("(" + unit + ")"),
      caption.lowercased().contains(span + " "), lines[change - 2].lowercased() == months[0] + " to",
      let percent = boxes(change, #".+"#).first else { return nil }
    let header = (h + 2)..<(change - 2)
    var columns = [(String, CGRect)]()
    for i in header where groups(#"^[12]\d{3}$"#, lines[i]) != nil {
      guard let box = boxes(i, #".+"#).first else { return nil }
      columns.append((lines[i], box))
    }
    columns.sort { $0.1.midX < $1.1.midX }
    let years = columns.map(\.0)
    let n = years.count
    guard (2...9).contains(n), header.count == 3 * n + 1, years.sorted() == years,
      Set(years).count == n, let col = years.firstIndex(of: year),
      lines[change - 1].lowercased() == months[1] + " " + years[n - 1],
      lines[change + 1].lowercased() == "from " + years[n - 2],
      (change - 2...change + 1).allSatisfy({ i in
        guard let box = boxes(i, #".+"#).first else { return false }
        return abs(box.midX - percent.midX) < 4
      })
    else { return nil }
    for (_, box) in columns {
      var stack = [(String, CGFloat)]()
      for i in header {
        guard let part = boxes(i, #".+"#).first else { return nil }
        if abs(part.midX - box.midX) < 4 { stack.append((lines[i].lowercased(), part.midY)) }
      }
      stack.sort { $0.1 > $1.1 }
      guard stack.count == 3, stack[0].0 == months[0] + " to", stack[1].0 == months[1],
        (5...25).contains(stack[0].1 - stack[1].1), (5...25).contains(stack[1].1 - box.midY),
        abs(box.midY - columns[0].1.midY) < 3, box.maxX < percent.minX
      else { return nil }
    }
    let body = (change + 2)..<notes
    let matches = body.filter { lines[$0].lowercased().hasPrefix(row + " ") }
    guard matches.count == 1, let i = matches.first,
      let label = boxes(i, #"^[a-zA-Z -]+"#).first, label.midY < columns[0].1.midY,
      label.maxX < columns[0].1.minX else { return nil }
    let tokens = lines[i].components(separatedBy: " ")
    let cells = boxes(i, number + "%?")
    let centers = columns.map { $0.1.midX } + [percent.midX]
    guard tokens.dropLast(n + 1).joined(separator: " ").lowercased() == row,
      cells.count == n + 1, cells.indices.allSatisfy({ k in
        let v = tokens[tokens.count - n - 1 + k]
        let radius = min(k == 0 ? CGFloat.infinity : centers[k] - centers[k - 1],
                         k == n ? CGFloat.infinity : centers[k + 1] - centers[k]) / 2
        return groups("^" + number + (k == n ? "%$" : "$"), v) != nil
          && abs(cells[k].midY - label.midY) < 3
          && abs(cells[k].midX - centers[k]) + cells[k].width / 2 < radius
      })
    else { return nil }
    let provisional = lines[notes...].contains {
      $0.lowercased().contains(span + " " + year + " figures are provisional")
    }
    return caption + " / " + row + " / " + span + " " + year
      + (provisional ? " (provisional)" : "") + " → " + tokens[tokens.count - n - 1 + col] + " " + unit
  }

  // Reassemble repeated two-line periods by their physical columns. The
  // change column repeats two years and is never a quantity candidate.
  static func periodValue(
    _ lines: [String], _ boxes: (Int, String) -> [CGRect],
    table: String, row: String, span: String, year: String, unit: String
  ) -> String? {
    let titles = lines.indices.filter { lines[$0].lowercased().hasPrefix("table " + table + ": ") }
    guard titles.count == 1, let h = titles.first, h + 3 < lines.count,
      lines[h + 1].hasSuffix("(" + unit + ")"),
      lines[h + 1].lowercased().contains(span + " "),
      lines[h + 2].lowercased() == "% change",
      let change = boxes(h + 2, #".+"#).first,
      let scale = boxes(h + 1, #".+"#).first, (5...35).contains(scale.midY - change.midY)
    else { return nil }
    let months = span.components(separatedBy: " to ")
    guard months.count == 2 else { return nil }
    let first = months[0] + " to"
    let last = months[1]
    let n = lines.dropFirst(h + 4).prefix(10).prefix { $0.lowercased() == first }.count
    let axis = h + 7 + 2 * n
    guard (2...9).contains(n), axis + n + 2 < lines.count,
      lines[h + 3].lowercased() == span, lines[axis - 2].lowercased() == span,
      lines[axis - 1].range(of: #"^[A-Za-z ]+$"#, options: .regularExpression) != nil
    else { return nil }
    let years = Array(lines[axis..<(axis + n)])
    guard years.allSatisfy({ groups(#"^[12]\d{3}$"#, $0) != nil }),
      years == years.sorted(), Set(years).count == n, let col = years.firstIndex(of: year),
      lines[axis + n] == years[n - 2], lines[h + 4 + n].lowercased() == years[n - 1] + " over",
      let base = boxes(axis + n, #".+"#).first, abs(base.midX - change.midX) < 4,
      [h + 3, h + 4 + n, axis - 2].allSatisfy({ i in
        guard let box = boxes(i, #".+"#).first else { return false }
        return abs(box.midX - base.midX) < 4 && box.midY > base.midY && box.midY < change.midY
      })
    else { return nil }
    var centers = [CGFloat]()
    for k in 0..<n {
      let top = h + 4 + k
      let bottom = top + n + 1
      guard lines[bottom].lowercased() == last,
        let a = boxes(top, #".+"#).first, let b = boxes(bottom, #".+"#).first,
        let c = boxes(axis + k, #".+"#).first,
        abs(a.midX - c.midX) < 4, abs(b.midX - c.midX) < 4, abs(c.midY - base.midY) < 3,
        (5...25).contains(a.midY - b.midY), (5...25).contains(b.midY - c.midY),
        a.midY < change.midY, a.maxX < change.minX,
        centers.last.map({ c.midX - $0 > 35 }) ?? true
      else { return nil }
      centers.append(c.midX)
    }
    centers.append(base.midX)
    var previous = base.midY
    var found: String?
    var labels = Set<String>()
    let start = axis + n + 1
    for i in lines.indices.dropFirst(start) {
      let tokens = lines[i].components(separatedBy: " ")
      let label = tokens.dropLast(n + 1).joined(separator: " ").lowercased()
      let name = label.hasSuffix(" of which:") ? String(label.dropLast(10)) : label
      guard lines[i].hasSuffix("%"), !name.isEmpty else {
        // Never skip a malformed or repeated target to reach another row.
        if lines[i...].contains(where: { $0.lowercased().hasPrefix(row + " ") }) { return nil }
        break
      }
      let values = Array(tokens.suffix(n + 1))
      let cells = boxes(i, number + "%?")
      guard labels.insert(name).inserted, groups(#"^[a-z][a-z -]+$"#, name) != nil,
        cells.count == n + 1, let text = boxes(i, #"^[a-zA-Z :\-]+"#).first,
        (5...42).contains(previous - text.midY), text.maxX <= cells[0].minX + 1,
        cells.indices.allSatisfy({ k in
          let left = k == 0 ? centers[0] - (centers[1] - centers[0]) / 2
            : (centers[k - 1] + centers[k]) / 2
          let right = k == n ? centers[n] + (centers[n] - centers[n - 1]) / 2
            : (centers[k] + centers[k + 1]) / 2
          return cells[k].minX > left && cells[k].maxX < right && abs(cells[k].midY - text.midY) < 3
            && groups("^" + number + (k == n ? "%$" : "$"), values[k]) != nil
        })
      else { return nil }
      previous = text.midY
      if name == row { found = values[col] }
    }
    // A separate rate row may define its own excluded denominator. Retain
    // exclusions in the quantity caption, data and source notes as vetoes.
    let context = lines.indices.dropFirst(h).filter { i in
      guard i >= start + labels.count, groups(#"^[a-z -]+ rate \(excluding "#, lines[i]) != nil,
        let label = boxes(i, #".+"#).first, label.maxX < centers[0]
      else { return true }
      return false
    }.map { lines[$0] }
    guard let found, labels.count >= 2,
      groups(#"[*†‡]|\b(?:excluding|except|unless)\b"#, context.joined(separator: " ")) == nil
    else { return nil }
    let note = lines[h...].first { $0.lowercased().contains(span + " " + year + " figures are provisional") }
    let qualifier = note == nil ? "" : " (provisional)"
    return lines[h] + " " + lines[h + 1] + " / " + row + " / " + span + " " + year
      + qualifier + " → " + found + " " + unit
  }

  // The last column has a stacked percent-change header. Never treat its
  // comparison years as quantity columns or reconstruct a rounded prose value.
  private static func annualValue(
    _ lines: [String], _ boxes: (Int, String) -> [CGRect],
    table: String, target: String, year: String, unit: String
  ) -> String? {
    let prefix = "table " + table + ": "
    let titles = lines.indices.filter { lines[$0].lowercased().hasPrefix(prefix) }
    guard titles.count == 1, let h = titles.first, h + 6 < lines.count,
      lines[h + 1].lowercased() == unit,
      lines[h + 1].split(separator: " ").last == unit.split(separator: " ").last,
      lines[h + 3].lowercased() == "%change",
      let title = groups(#"^([a-z -]+) of ([a-z -]+) ([12]\d{3})-([12]\d{3})$"#,
        String(lines[h].lowercased().dropFirst(prefix.count)))
    else { return nil }
    let years = lines[h + 2].components(separatedBy: " ")
    let columns = boxes(h + 2, #"\d{4}"#)
    guard (2...12).contains(years.count), years.count == columns.count,
      years.allSatisfy({ groups(#"^[12]\d{3}$"#, $0) != nil }),
      years == years.sorted(), Set(years).count == years.count,
      years.first == title[3], years.last == title[4], let index = years.firstIndex(of: year),
      lines[h + 4] == title[4] + "/" + years[years.count - 2],
      let caption = boxes(h, #".+"#).first, let scale = boxes(h + 1, #".+"#).first,
      let change = boxes(h + 3, #".+"#).first, let pair = boxes(h + 4, #".+"#).first,
      (5...35).contains(caption.midY - scale.midY), (5...35).contains(scale.midY - change.midY),
      (5...30).contains(change.midY - pair.midY), abs(change.maxX - pair.maxX) < 3,
      pair.minX > columns[years.count - 1].maxX,
      columns.allSatisfy({ abs($0.midY - pair.midY) < 3 })
    else { return nil }
    var names = Set<String>()
    var previous = pair.midY
    var result: String?
    for i in lines.indices.dropFirst(h + 5) {
      let words = lines[i].components(separatedBy: " ")
      if !lines[i].hasSuffix("%") {
        guard groups(#"^[•\x{F0B7}]|^Source:"#, lines[i]) != nil else { return nil }
        break
      }
      let name = words.dropLast(years.count + 1).joined(separator: " ").lowercased()
      let values = Array(words.suffix(years.count + 1))
      let cells = boxes(i, number + "%?")
      guard groups(#"^[a-z][a-z -]+$"#, name) != nil, names.insert(name).inserted,
        (" " + title[2] + " ").contains(" " + name + " "),
        cells.count == years.count + 1, values.count == cells.count,
        let label = boxes(i, #"^[a-zA-Z -]+"#).first,
        (5...35).contains(previous - label.midY), label.maxX <= cells[0].minX + 1,
        cells.indices.allSatisfy({ k in
          let percent = k == years.count
          let header = percent ? pair : columns[k]
          return groups("^" + number + (percent ? "%$" : "$"), values[k]) != nil
            && abs(cells[k].maxX - header.maxX) < 3 && abs(cells[k].midY - label.midY) < 3
            && (k == 0 || cells[k].minX > cells[k - 1].maxX)
        })
      else { return nil }
      previous = label.midY
      if name + " " + title[1] == target {
        result = lines[h] + " / " + name + " / " + year + " → " + values[index] + " " + lines[h + 1]
      }
    }
    return names.count >= 2 ? result : nil
  }
}
