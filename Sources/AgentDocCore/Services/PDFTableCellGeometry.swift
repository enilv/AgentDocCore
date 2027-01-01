import Foundation
import PDFKit

/// Exact caller-declared schema for one right-aligned numeric PDF column.
public struct PDFRightAlignedNumericColumn: Sendable {
    public enum Format: Sendable { case integer, decimal }
    public let header: String
    public let unit: String
    public let format: Format

    public init(header: String, unit: String, format: Format) {
        self.header = header
        self.unit = unit
        self.format = format
    }
}

/// Explicit selection in the normal, unrotated PDFKit page coordinate space.
/// Column labels must describe one complete, single-row header, left to right.
public struct PDFTableCellRequest: Sendable {
    public let region: CGRect
    public let headers: [String]
    public let rowLabel: String
    public let columnLabel: String
    public let unit: String
    public let unitlessRowLabelBand: CGRect?
    let rightAlignedColumns: [PDFRightAlignedNumericColumn]?
    let copiedUnitLegend: String?

    /// For a right-aligned annual grid with an unheaded label column,
    /// pass all printed four-digit years in physical order. The selection
    /// must include the standalone unit line immediately above those years.
    /// Unit spelling and case are significant, including in inline headers.
    public init(region: CGRect, headers: [String], rowLabel: String, columnLabel: String, unit: String) {
        self.region = region
        self.headers = headers
        self.rowLabel = rowLabel
        self.columnLabel = columnLabel
        self.unit = unit
        self.unitlessRowLabelBand = nil
        self.rightAlignedColumns = nil
        self.copiedUnitLegend = nil
    }

    /// Explicitly selects an integer-count table whose left row-label
    /// column has no printed header and whose data columns print no unit.
    /// Supply every data header in physical left-to-right order. The label
    /// band is a narrow strip from the crop's left edge, not an inferred column.
    public init(unitlessCountIn region: CGRect, rowLabelBand: CGRect, headers: [String],
                rowLabel: String, columnLabel: String) {
        self.region = region
        self.headers = headers
        self.rowLabel = rowLabel
        self.columnLabel = columnLabel
        self.unit = ""
        self.unitlessRowLabelBand = rowLabelBand
        self.rightAlignedColumns = nil
        self.copiedUnitLegend = nil
    }

    /// Caller supplies the complete header and unit mapping. The original
    /// crop must show the ordered printed unit legend, one header tier and
    /// a complete right-aligned numeric table with unique monotonic integer
    /// row labels. Units are never inferred from free text or values.
    /// A user-entered legend can additionally be required to match the
    /// actual printed legend's wording and ordered units.
    public init(rightAlignedIn region: CGRect, rowHeader: String, columns: [PDFRightAlignedNumericColumn],
                rowLabel: String, columnLabel: String, unit: String, copiedUnitLegend: String? = nil) {
        self.region = region
        self.headers = [rowHeader] + columns.map(\.header)
        self.rowLabel = rowLabel
        self.columnLabel = columnLabel
        self.unit = unit
        self.unitlessRowLabelBand = nil
        self.rightAlignedColumns = columns
        self.copiedUnitLegend = copiedUnitLegend
    }
}

/// Coordinates in the original physical PDF page, not in a rendered view.
public struct PDFTableCellEvidence: Sendable {
    public let documentID: UUID
    public let pageNumber: Int
    public let tableRegion: CGRect
    public let rowLabel: String
    public let columnLabel: String
    public let literalCell: String
    public let unit: String
    public var unitlessCount: Bool { unit.isEmpty }
    public let rowLabelBounds: CGRect
    public let columnHeaderBounds: CGRect
    public let cellBounds: CGRect
    /// Printed source legend supporting the caller's ordered typed mapping.
    /// Nil on the legacy inline-unit and explicit unitless-count paths.
    public internal(set) var unitLegendBounds: CGRect? = nil
}

@MainActor enum PDFTableCellGeometry {
    private struct Fragment {
        let text: String
        let box: CGRect
    }

    private static let tokens = try! NSRegularExpression(pattern: #"\S+"#)

    private static let unitlessInteger = try! NSRegularExpression(
        pattern: #"^(?:0|[1-9][0-9]{0,11}|[1-9][0-9]{0,2}(?:,[0-9]{3}){1,3})$"#
    )

    static func inspect(page: PDFPage, source: OriginalPDFRequest, request: PDFTableCellRequest) throws -> PDFTableCellEvidence? {
        guard let evidence = try textCell(page: page, source: source, request: request),
              hasIsolatedInk(page, evidence.cellBounds) else { return nil }
        try Task.checkCancellation()
        return evidence
    }

    /// Veto only. PDFKit can omit an outlined sign or trailing digit while
    /// returning a plausible numeric string. Inspect a bounded grayscale
    /// crop for adjacent marks without recognizing or storing any pixels.
    static func hasIsolatedInk(_ page: PDFPage, _ cell: CGRect, nextGlyph: CGRect? = nil) -> Bool {
        guard !Task.isCancelled, page.rotation == 0, let original = page.pageRef,
              original.rotationAngle == 0, finite(cell), (4...72).contains(cell.height),
              cell.width <= 512 else { return false }
        let crop = original.getBoxRect(.cropBox)
        let margin = cell.height * 0.5
        var strip = cell.insetBy(dx: -margin, dy: cell.height * 0.18)
        // Do not scan into a separately verified change marker.
        if let nextGlyph {
            guard finite(nextGlyph), nextGlyph.minX - cell.maxX >= cell.height * 0.15 else { return false }
            strip.size.width = min(strip.width, nextGlyph.minX - strip.minX)
        }
        guard finite(crop), crop == page.bounds(for: .cropBox), crop.contains(strip) else { return false }
        let scale = 32 / cell.height
        let width = Int(floor(strip.width * scale))
        let height = Int(floor(strip.height * scale))
        guard (1...4096).contains(width), height > 0,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.translateBy(x: -strip.minX, y: -strip.minY)
        bitmap.drawPDFPage(original)
        bitmap.flush()
        // Leave a two-pixel tolerance for glyph overhang and antialiasing.
        let left = Int(margin * scale)
        let right = Int(ceil((margin + cell.width) * scale))
        var inside = 0
        var outside = 0
        for y in 0..<height {
            for x in 0..<width where pixels[y * bitmap.bytesPerRow + x] < 180 {
                if x < left - 2 || x >= right + 2 { outside += 1 }
                else if x >= left && x < right { inside += 1 }
            }
        }
        return inside >= 4 && outside < 4
    }

    private static func textCell(page: PDFPage, source: OriginalPDFRequest,
                                 request: PDFTableCellRequest) throws -> PDFTableCellEvidence? {
        let area = request.region
        guard page.rotation == 0, finite(area), page.bounds(for: .cropBox).contains(area),
              (2...12).contains(request.headers.count), request.headers.allSatisfy(safeLabel),
              safeLabel(request.rowLabel), safeLabel(request.columnLabel) else { return nil }
        let countBand = request.unitlessRowLabelBand
        let typed = request.rightAlignedColumns
        if let typed {
            guard (2...7).contains(typed.count), typed.allSatisfy({ safeUnit($0.unit) }),
                  safeUnit(request.unit), Set(typed.map { normalized($0.unit) }).count == typed.count else { return nil }
        } else if let band = countBand {
            guard finite(band), area.contains(band), band.minX == area.minX,
                  band.minY == area.minY, band.maxY == area.maxY,
                  request.headers.allSatisfy({
                      $0.trimmingCharacters(in: .whitespaces)
                        .range(of: #"^[\p{L}][\p{L}\p{M}\p{N}-]{0,31}$"#, options: .regularExpression) != nil
                  }) else { return nil }
        } else {
            guard request.unit.range(of: #"^[A-Za-z%°℃µμ·/]{1,12}$"#, options: .regularExpression) != nil else { return nil }
        }
        let headers = request.headers.map(normalized)
        let annual = typed == nil && countBand == nil && headers.allSatisfy {
            $0.range(of: #"^[12][0-9]{3}$"#, options: .regularExpression) != nil
        }
        guard Set(headers).count == headers.count,
              let target = headers.firstIndex(of: normalized(request.columnLabel)), annual || countBand != nil || target > 0,
              let fragments = try fragments(on: page, in: area, generous: annual || typed != nil),
              let lines = rows(fragments, maxRows: typed == nil ? 36 : 90) else { return nil }
        let pieces = lines.map(joinAdjacent)

        let headerRows = pieces.indices.filter { pieces[$0].map { normalized($0.text) } == headers }
        guard headerRows.count == 1, let headerIndex = headerRows.first else { return nil }
        let header = pieces[headerIndex]
        guard header.indices.dropFirst().allSatisfy({ header[$0].box.minX - header[$0 - 1].box.maxX >= 16 }) else { return nil }
        if annual {
            guard headerIndex == 1 else { return nil }
            return inspectAnnualGrid(pieces, target: target, request: request, source: source)
        }
        if let typed {
            guard headerIndex == 1 else { return nil }
            return inspectRightAlignedRows(lines, pieces: pieces, header: header, codes: typed,
                                           target: target, request: request, source: source)
        }
        if let band = countBand {
            guard headerIndex == 0 else { return nil }
            return inspectCountRows(Array(pieces.dropFirst()), header: header, target: target, band: band,
                                    request: request, source: source)
        }
        // Label matching folds case. A printed unit suffix must survive that
        // comparison unchanged, including the caller's separate column selector.
        guard inlineUnit(request.columnLabel) == inlineUnit(header[target].text),
              header.indices.dropFirst().allSatisfy({
                  inlineUnit(request.headers[$0]) == inlineUnit(header[$0].text)
              }) else { return nil }
        let targetRows = pieces.indices.filter {
            $0 > headerIndex && pieces[$0].first.map { normalized($0.text) } == normalized(request.rowLabel)
        }
        guard targetRows.count == 1, let index = targetRows.first else { return nil }
        let middle = header.indices.dropFirst().map { (header[$0 - 1].box.midX + header[$0].box.midX) / 2 }
        let boundaries = [area.minX] + middle + [area.maxX]
        var selected: Fragment?
        // Intervening lines must be analyzable rows with a first-column
        // label, not a second-level header or an unrelated prose block.
        var rowNames = Set<String>()
        for row in pieces[(headerIndex + 1)...] {
            guard let input = align(row, to: boundaries), let rowName = input[0],
                  rowNames.insert(normalized(rowName.text)).inserted,
                  input.keys.contains(where: { $0 > 0 }) else { return nil }
            if normalized(rowName.text) == normalized(request.rowLabel) { selected = input[target] }
        }
        guard let cell = selected, let row = pieces[index].first,
              validatesValue(cell.text, header: request.headers[target], unit: request.unit),
              validatesValue(cell.text, header: header[target].text, unit: request.unit) else { return nil }
        return PDFTableCellEvidence(documentID: source.documentID, pageNumber: source.pageNumber,
            tableRegion: area, rowLabel: row.text, columnLabel: header[target].text, literalCell: cell.text,
            unit: request.unit, rowLabelBounds: row.box, columnHeaderBounds: header[target].box, cellBounds: cell.box)
    }

    /// Candidate only. It deliberately does not inspect a selected value,
    /// confirm a unit, or transfer authority across document revisions.
    static func isTablePageCandidate(_ page: PDFPage, request: IndexedTablePageShortlist.Request) throws -> Bool {
        let area = page.bounds(for: .cropBox)
        guard page.rotation == 0, finite(area), let fragments = try fragments(on: page, in: area, generous: true),
              let physicalRows = rows(fragments, maxRows: 90) else { return false }
        let pieces = physicalRows.map(joinAdjacent)
        let headers = pieces.indices.filter { pieces[$0].map { normalized($0.text) } == request.headers }
        guard headers.count == 1, let index = headers.first, index + 2 < pieces.count else { return false }
        let schema = pieces[index]
        guard schema.indices.dropFirst().allSatisfy({ schema[$0].box.minX - schema[$0 - 1].box.maxX >= 16 }) else { return false }
        let centers = schema.indices.dropFirst().map { (schema[$0 - 1].box.midX + schema[$0].box.midX) / 2 }
        let boundaries = [area.minX] + (request.hasRowHeader ? [] : [schema[0].box.minX - 8]) + centers + [area.maxX]
        guard zip(boundaries, boundaries.dropFirst()).allSatisfy({ $0 < $1 }) else { return false }
        let columns = request.headers.count + (request.hasRowHeader ? 0 : 1)
        // A nearby superior line that already names two separate column
        // strips is treated as another header tier, except a printed unit
        // note. Captions and isolated title fragments are not a tier.
        if index > 0, let above = pieces[index - 1].first, let first = schema.first,
           above.box.midY - first.box.midY <= max(30, first.box.height * 1.6),
           parsedLegend(physicalRows[index - 1].map(\.text).joined(separator: " ")) == nil {
            let upperStrips = Set(pieces[index - 1].compactMap { word in
                (0..<(boundaries.count - 1)).first {
                    word.box.minX >= boundaries[$0] && word.box.maxX <= boundaries[$0 + 1]
                }
            })
            if upperStrips.count >= 2 { return false }
        }
        var targetCount = 0
        var seen = Set<String>()
        for line in pieces.dropFirst(index + 1) {
            guard let row = align(line, to: boundaries), row.count == columns, let label = row[0],
                  (1..<columns).allSatisfy({ i in row[i].map({ candidateNumber($0.text) }) == true }) else {
                // Printed footer/next prose ends the contiguous body.
                // A malformed line that still looks like a table row is
                // ambiguous and must not truncate competing rows away.
                let trailing = line.map(\.text).joined(separator: " ")
                if trailing.range(of: #"^[-–—]\s*[0-9]{1,4}\s*[-–—]$"#, options: .regularExpression) != nil { break }
                if line.count >= 2, line.dropFirst().contains(where: { candidateNumber($0.text) }) { return false }
                break
            }
            let key = normalized(label.text)
            guard !key.isEmpty, seen.insert(key).inserted else { return false }
            if key == request.row { targetCount += 1 }
        }
        return seen.count >= 2 && targetCount == 1
    }

    private static func fragments(on page: PDFPage, in area: CGRect, generous: Bool) throws -> [Fragment]? {
        guard let string = page.string, !string.isEmpty else { return nil }
        let sourceText = string as NSString
        guard sourceText.length <= 12_000 else { return nil }
        let ranges = tokens.matches(in: string, range: NSRange(location: 0, length: sourceText.length))
        guard ranges.count <= (generous ? 1_000 : 700) else { return nil }
        let fragmentLimit = generous ? 660 : 260
        var fragments = [Fragment]()
        var glyphBudget = generous ? 5_200 : 1_800
        for (ix, match) in ranges.enumerated() {
            if ix.isMultiple(of: 32) { try Task.checkCancellation() }
            guard let selection = page.selection(for: match.range) else { return nil }
            let bounds = selection.bounds(for: page)
            guard finite(bounds) else { return nil }
            guard bounds.intersects(area) else { continue }
            glyphBudget -= match.range.length
            guard glyphBudget >= 0, match.range.length <= 100,
                  let parts = glyphParts(in: page, text: sourceText, range: match.range) else { return nil }
            for part in parts where part.box.intersects(area) {
                guard area.contains(part.box) else { return nil }
                fragments.append(part)
                if fragments.count > fragmentLimit { return nil }
            }
        }
        return (3...fragmentLimit).contains(fragments.count) ? fragments : nil
    }

    private static let orderedLegend = try! NSRegularExpression(pattern: #"^\s*\(\s*(units?|단위)\s*:\s*([^()]{1,260})\s*\)\s*$"#,
                                                               options: .caseInsensitive)
    private static let integerCell = #"[+−-]?(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})"#
    private static let indexedCandidateNumber = try! NSRegularExpression(pattern: #"^\#(integerCell)(?:\.[0-9]{1,10})?%?$"#)
    private static func candidateNumber(_ text: String) -> Bool {
        indexedCandidateNumber.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func safeUnit(_ unit: String) -> Bool {
        unit.count <= 36 && unit.range(of: #"^[\p{L}%°µμ℃][\p{L}\p{M}\p{N}%°µμ℃·/ ]{0,35}$"#,
                                       options: .regularExpression) != nil
    }

    private static func inspectRightAlignedRows(_ lines: [[Fragment]], pieces: [[Fragment]], header: [Fragment],
                                                codes: [PDFRightAlignedNumericColumn], target: Int,
                                                request: PDFTableCellRequest,
                                                source: OriginalPDFRequest) -> PDFTableCellEvidence? {
        guard target > 0, codes[target - 1].unit == request.unit, lines.count >= 6 else { return nil }
        let note = lines[0].map(\.text).joined(separator: " ")
        guard let legend = parsedLegend(note), legend.units == codes.map({ unitSpelling($0.unit) }) else { return nil }
        if let copied = request.copiedUnitLegend {
            guard let input = parsedLegend(copied), input.title == legend.title, input.units == legend.units else { return nil }
        }
        let noteBounds = lines[0].map(\.box).reduce(CGRect.null) { $0.union($1) }
        let body = Array(pieces.dropFirst(2))
        guard body.allSatisfy({ $0.count == header.count }) else { return nil }

        let expressions = codes.map { code in
            try! NSRegularExpression(pattern: "^" + integerCell + (code.format == .integer ? "" : #"\.[0-9]{1,10}"#) + "$")
        }
        var labels: [Int] = []
        var chosen: [Fragment]?
        for row in body {
            let key = row[0].text
            guard key.range(of: #"^(?:0|[1-9][0-9]{0,8})$"#, options: .regularExpression) != nil,
                  let number = Int(key) else { return nil }
            labels.append(number)
            for (index, code) in expressions.enumerated() {
                let text = row[index + 1].text
                guard code.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return nil }
            }
            if normalized(key) == normalized(request.rowLabel) { chosen = row }
        }
        let pairs = zip(labels, labels.dropFirst())
        guard let chosen, pairs.allSatisfy({ $0 < $1 }) || pairs.allSatisfy({ $0 > $1 }) else { return nil }

        // Learn independent per-column right edges from all complete rows.
        // Physical envelopes must stay in their own header-associated strip
        // even for the widest value. A cluster fitted to two adjacent columns,
        // a merged row, or unstable right alignment cannot pass.
        let pitch = zip(body, body.dropFirst()).map { $0[0].box.midY - $1[0].box.midY }
        let spacing = median(pitch)
        let firstHeader = header[0].box
        guard (8...60).contains(spacing), pitch.allSatisfy({ abs($0 - spacing) <= max(2, spacing * 0.18) }),
              noteBounds.minY > firstHeader.maxY, noteBounds.midY - firstHeader.midY <= max(30, spacing * 3),
              firstHeader.midY - body[0][0].box.midY <= max(30, spacing * 3) else { return nil }
        let centers = header.indices.dropFirst().map { (header[$0 - 1].box.midX + header[$0].box.midX) / 2 }
        let edges = [request.region.minX] + centers + [request.region.maxX]
        var previousColumnMax: CGFloat?
        for index in header.indices {
            let boxes = body.map { $0[index].box }
            let right = median(boxes.map(\.maxX))
            let height = median(boxes.map(\.height))
            let tolerance = min(4, max(1.5, height * 0.27))
            guard let leftmost = boxes.map(\.minX).min(), let rightmost = boxes.map(\.maxX).max(),
                  boxes.allSatisfy({ abs($0.maxX - right) <= tolerance }),
                  leftmost >= edges[index] + 2, rightmost <= edges[index + 1] - 2,
                  previousColumnMax.map({ leftmost - $0 >= 10 }) ?? true else { return nil }
            previousColumnMax = rightmost
        }
        return .init(documentID: source.documentID, pageNumber: source.pageNumber, tableRegion: request.region,
                     rowLabel: chosen[0].text, columnLabel: header[target].text, literalCell: chosen[target].text,
                     unit: request.unit, rowLabelBounds: chosen[0].box, columnHeaderBounds: header[target].box,
                     cellBounds: chosen[target].box, unitLegendBounds: noteBounds)
    }

    private static func unitSpelling(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Locate a single visible axis in the verified text layer. A flattened
    /// sequence of labels is never paired with values by extraction order.
    static func annualSummary(_ grid: AnnualUsageEvidence.Grid, on page: PDFPage,
                              source: OriginalPDFRequest) throws -> (String, [DocumentChunk])? {
        let area = page.bounds(for: .cropBox)
        guard page.rotation == 0, finite(area), let raw = page.string,
              raw.utf8.count <= 48_000,
              grid.parts.allSatisfy({ $0.documentID == source.documentID && $0.pageNumber == source.pageNumber }),
              DocumentImportService.chunks(onPage:raw,pageNumber:source.pageNumber,startingOrdinal:0).map(\.body)
                == grid.parts.map(\.body) else { return nil }
        let text = raw as NSString
        let heading = grid.heading.split(separator:" ").map { NSRegularExpression.escapedPattern(for:String($0)) }
            .joined(separator:#"[ \t]+"#)
        let match = try NSRegularExpression(pattern:"(?m)^[ \\t]*" + heading + "[ \\t]*$")
        let found = match.matches(in:raw,range:NSRange(location:0,length:text.length))
        guard found.count == 1, let range = found.first?.range,
              let title = page.selection(for:range)?.bounds(for:page), finite(title) else { return nil }
        let pattern = "(?m)^[ \\t]*(" + NSRegularExpression.escapedPattern(for:grid.unit)
            + ")[ \\t]*\\r?\\n[ \\t]*" + grid.header.joined(separator:#"[ \t]+"#) + "[ \\t]*$"
        let axes = try NSRegularExpression(pattern:pattern).matches(in:raw,range:NSRange(location:0,length:text.length))
        guard axes.count == 1, let axis = axes.first, axis.range.location > NSMaxRange(range),
              let legend = page.selection(for:axis.range(at:1))?.bounds(for:page),
              finite(legend), legend.maxY < title.minY else { return nil }
        let bottom = CGRect(x:area.minX, y:area.minY, width:area.width, height:legend.maxY-area.minY+0.5)
        guard area.contains(bottom), let fragments = try fragments(on:page,in:bottom,generous:true),
              let lines = rows(fragments,maxRows:90), lines.count >= 4 else { return nil }
        let all = lines.map(joinAdjacent)
        let header = all[1]
        guard header.map(\.text) == grid.header,
              header.indices.dropFirst().allSatisfy({ header[$0].box.minX-header[$0-1].box.maxX >= 16 }) else { return nil }
        var table = Array(all.prefix(2))
        for row in all.dropFirst(2) {
            guard let first = row.first else { return nil }
            if row.count == 1 && (first.text.count > 40 || first.text.allSatisfy(\.isNumber)) { break }
            table.append(row)
        }
        let labels = table.dropFirst(2).compactMap { $0.first?.text }.filter { grid.labels.contains(normalized($0)) }
        guard labels.count == 1, let label = labels.first else { return nil }
        var pairs = [String]()
        for year in grid.years {
            guard let index = grid.header.firstIndex(of:year) else { return nil }
            let request = PDFTableCellRequest(region:bottom,headers:grid.header,rowLabel:label,columnLabel:year,unit:grid.unit)
            guard let proof = inspectAnnualGrid(table,target:index,request:request,source:source),
                  hasIsolatedInk(page, proof.cellBounds) else { return nil }
            pairs.append(year + " → " + proof.literalCell + " " + proof.unit)
        }
        // Match all printed grid tokens, independent of PDF drawing order.
        // Only chunks intersecting the heading or table belong in citations.
        let printed = table.flatMap { $0 }.flatMap { $0.text.split(whereSeparator: \.isWhitespace) }
        let offset = text.substring(to: axis.range.location).split(whereSeparator: \.isWhitespace).count
        let sourceTokens = raw.split(whereSeparator: \.isWhitespace)
        guard sourceTokens.dropFirst(offset).prefix(printed.count).sorted() == printed.sorted() else { return nil }
        let headingOffset = text.substring(to: range.location).split(whereSeparator: \.isWhitespace).count
        var index = 0
        let evidence = grid.parts.filter { part in
            let start = index
            index += part.body.split(whereSeparator: \.isWhitespace).count
            return (start <= headingOffset && headingOffset < index) ||
                (start < offset + printed.count && index > offset)
        }
        guard !evidence.isEmpty, index == sourceTokens.count else { return nil }
        return (grid.title + " / " + label + " / " + pairs.joined(separator:", "), evidence)
    }

    // Bind each number to the right edge of exactly one printed year.
    // Empty and suppressed cells take no value from the next column.
    private static func inspectAnnualGrid(_ rows: [[Fragment]], target: Int,
                                          request: PDFTableCellRequest,
                                          source: OriginalPDFRequest) -> PDFTableCellEvidence? {
        guard rows.count >= 4, rows[0].count == 1, let legend = rows[0].first,
              legend.text == request.unit else { return nil }
        let header = rows[1]
        let years = header.map(\.text)
        guard years == years.sorted() || years == years.sorted(by: >),
              let first = header.first,
              legend.box.midY - first.box.midY >= max(8, max(legend.box.height, first.box.height) * 0.8),
              legend.box.midY - first.box.midY <= 50 else { return nil }
        var names = Set<String>()
        var observed = Set<Int>()
        var result: PDFTableCellEvidence?
        var previous = first.box.midY
        for row in rows.dropFirst(2) {
            guard row.count >= 2, let name = row.first,
                  name.box.maxX + 4 < first.box.minX,
                  name.text.rangeOfCharacter(from: .letters) != nil,
                  names.insert(normalized(name.text)).inserted,
                  (8...65).contains(previous - name.box.midY) else { return nil }
            previous = name.box.midY
            var occupied = Set<Int>()
            for cell in row.dropFirst() {
                let tolerance = min(3, max(1, cell.box.height * 0.2))
                let matches = header.indices.filter { abs(header[$0].box.maxX - cell.box.maxX) <= tolerance }
                guard matches.count == 1, let column = matches.first,
                      occupied.insert(column).inserted,
                      cell.box.minX > (column == 0 ? name.box.maxX : header[column-1].box.maxX) + 3,
                      abs(cell.box.midY - name.box.midY) <= tolerance else { return nil }
                observed.insert(column)
                if ["..", "-", "—", "*"].contains(cell.text) { continue }
                guard candidateNumber(cell.text), !cell.text.hasSuffix("%") else { return nil }
                guard column == target, normalized(name.text) == normalized(request.rowLabel) else { continue }
                result = PDFTableCellEvidence(documentID: source.documentID, pageNumber: source.pageNumber,
                    tableRegion: request.region, rowLabel: name.text, columnLabel: header[column].text,
                    literalCell: cell.text, unit: legend.text, rowLabelBounds: name.box,
                    columnHeaderBounds: header[column].box, cellBounds: cell.box, unitLegendBounds: legend.box)
            }
        }
        return observed.count == header.count ? result : nil
    }

    private static func parsedLegend(_ text: String) -> (title: String, units: [String])? {
        guard text.utf8.count <= 900,
              let match = orderedLegend.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let title = Range(match.range(at: 1), in: text),
              let fields = Range(match.range(at: 2), in: text) else { return nil }
        return (normalized(String(text[title])),
                text[fields].split(separator: ",", omittingEmptySubsequences: false).map { unitSpelling(String($0)) })
    }

    private static func median(_ values: [CGFloat]) -> CGFloat {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func inspectCountRows(_ rows: [[Fragment]], header: [Fragment], target: Int, band: CGRect,
                                         request: PDFTableCellRequest,
                                         source: OriginalPDFRequest) -> PDFTableCellEvidence? {
        guard rows.count >= 2, header[0].box.minX - band.maxX >= 10 else { return nil }
        let midpoints = header.indices.dropFirst().map { (header[$0 - 1].box.midX + header[$0].box.midX) / 2 }
        let boundaries = [band.minX, band.maxX] + midpoints + [request.region.maxX]
        var names = Set<String>()
        var chosen: (Fragment, Fragment)?
        for row in rows {
            guard let aligned = align(row, to: boundaries), aligned.count == header.count + 1,
                  let label = aligned[0], band.contains(label.box),
                  names.insert(normalized(label.text)).inserted else { return nil }
            for i in header.indices {
                guard let value = aligned[i + 1], unitlessInteger.firstMatch(
                    in: value.text, range: NSRange(value.text.startIndex..., in: value.text)) != nil,
                    abs(value.box.midX - header[i].box.midX) <= min(16, max(8, header[i].box.height * 0.42))
                else { return nil }
            }
            if normalized(label.text) == normalized(request.rowLabel), let value = aligned[target + 1] {
                chosen = (label, value)
            }
        }
        guard let (label, value) = chosen else { return nil }
        return .init(documentID: source.documentID, pageNumber: source.pageNumber, tableRegion: request.region,
                     rowLabel: label.text, columnLabel: header[target].text, literalCell: value.text, unit: "",
                     rowLabelBounds: label.box, columnHeaderBounds: header[target].box, cellBounds: value.box)
    }

    // PDFKit's text reading order may concatenate separate cells ("4637")
    // with no space, or even a numeric cell and a repeated row label.
    // Split at glyph runs before trusting a token's rectangular union.
    private static func glyphParts(in page: PDFPage, text: NSString, range: NSRange) -> [Fragment]? {
        let end = NSMaxRange(range)
        var start = range.location
        var index = start
        var pieces = [Fragment]()
        var previous: CGRect?
        var combined = CGRect.null
        while index < end {
            let characters = text.rangeOfComposedCharacterSequence(at: index)
            guard characters.location >= start, NSMaxRange(characters) <= end else { return nil }
            guard let glyph = page.selection(for: characters) else { return nil }
            let box = glyph.bounds(for: page)
            guard finite(box), (4...72).contains(box.height) else { return nil }
            if let previous {
                let horizontal = box.minX - previous.maxX
                if abs(box.midY - previous.midY) > min(4, previous.height * 0.30)
                    || box.midX < previous.midX - 2
                    || horizontal > min(8, previous.height * 0.55) {
                    pieces.append(.init(text: text.substring(with: .init(location: start, length: index - start)),
                                        box: combined))
                    start = index
                    combined = .null
                }
            }
            combined = combined.union(box)
            previous = box
            index = NSMaxRange(characters)
        }
        if index > start {
            pieces.append(.init(text: text.substring(with: .init(location: start, length: index - start)), box: combined))
        }
        return pieces
    }
    private static func safeLabel(_ label: String) -> Bool {
        !label.trimmingCharacters(in: .whitespaces).isEmpty && label.count <= 64 && !label.contains(where: \.isNewline)
    }
    private static func finite(_ box: CGRect) -> Bool {
        [box.origin.x, box.origin.y, box.width, box.height].allSatisfy(\.isFinite) &&
        box.width > 0 && box.height > 0 && !box.isNull
    }
    private static func normalized(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func rows(_ fragments: [Fragment], maxRows: Int) -> [[Fragment]]? {
        let sorted = fragments.sorted { $0.box.midY == $1.box.midY ? $0.box.minX < $1.box.minX : $0.box.midY > $1.box.midY }
        var groups = [[Fragment]]()
        for part in sorted {
            if let last = groups.last?.first {
                let delta = last.box.midY - part.box.midY
                let threshold = min(4, min(last.box.height, part.box.height) * 0.27)
                if delta <= threshold {
                    groups[groups.count - 1].append(part)
                    continue
                }
                if delta < max(6, min(last.box.height, part.box.height) * 0.55) { return nil }
            }
            groups.append([part])
        }
        guard groups.count <= maxRows else { return nil }
        return groups.map { $0.sorted { $0.box.minX < $1.box.minX } }
    }
    private static func joinAdjacent(_ row: [Fragment]) -> [Fragment] {
        var output = [Fragment]()
        for part in row {
            if let last = output.last, part.box.minX - last.box.maxX <= min(10, last.box.height * 0.65) {
                output[output.count - 1] = .init(text: last.text + " " + part.text, box: last.box.union(part.box))
            } else { output.append(part) }
        }
        return output
    }
    private static func align(_ fragments: [Fragment], to boundaries: [CGFloat]) -> [Int: Fragment]? {
        var cells = [Int: Fragment]()
        for fragment in fragments {
            let options = (0..<(boundaries.count - 1)).filter { i in
                let left = boundaries[i] + (i == 0 ? 0 : 2)
                let right = boundaries[i + 1] - (i + 2 == boundaries.count ? 0 : 2)
                return left <= fragment.box.minX && fragment.box.maxX <= right
            }
            guard options.count == 1, let i = options.first, cells[i] == nil else { return nil }
            cells[i] = fragment
        }
        return cells
    }
    private static func inlineUnit(_ header: String) -> String? {
        guard let declared = header.range(of: #"\(([^()]+)\)\s*$"#, options: .regularExpression) else { return nil }
        return header[declared].trimmingCharacters(in: CharacterSet(charactersIn: "() "))
    }

    private static func validatesValue(_ literal: String, header: String, unit: String) -> Bool {
        let unitToken = NSRegularExpression.escapedPattern(for: unit)
        let numeric = #"[+−-]?(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})(?:\.[0-9]{1,10})?"#
        let text = literal.trimmingCharacters(in: .whitespaces)
        let inCell = text.range(of: #"^\#(numeric)\s*\#(unitToken)$"#, options: .regularExpression) != nil
        if let declared = inlineUnit(header) {
            guard declared == unit else { return false }
            return inCell || text.range(of: #"^\#(numeric)$"#, options: .regularExpression) != nil
        }
        return inCell
    }
}

/// A caller-selected original PDF crop containing one header and its rows.
public struct PDFEventDateRowRequest: Sendable {
    public let region: CGRect
    public let eventLabel: String

    public init(region: CGRect, eventLabel: String) {
        self.region = region
        self.eventLabel = eventLabel
    }
}

public struct PDFEventDateRowEvidence: Sendable {
    public let documentID: UUID
    public let pageNumber: Int
    public let eventLabel: String
    public let eventDate: String
    public let applicationDeadline: String
    public let eventLabelBounds: CGRect
    public let eventDateBounds: CGRect
    public let applicationDeadlineBounds: CGRect
}

extension PDFTableCellGeometry {
    private enum DateColumn: CaseIterable {
        case event, eventDate, applicationDeadline

        init?(header: String) {
            switch header {
            case "event", "행사명", "전시회명": self = .event
            case "event date", "event dates", "개최 일정", "개최일": self = .eventDate
            case "application deadline", "신청 마감", "신청 마감일": self = .applicationDeadline
            default: return nil
            }
        }
    }

    static func inspectEventDateRow(page: PDFPage, source: OriginalPDFRequest,
                                    request: PDFEventDateRowRequest) throws -> PDFEventDateRowEvidence? {
        let area = request.region
        guard page.rotation == 0, finite(area), page.bounds(for: .cropBox).contains(area),
              safeLabel(request.eventLabel), let text = try fragments(on: page, in: area, generous: false),
              let top = text.map(\.box.midY).max() else { return nil }
        let firstLine = joinAdjacent(text.filter { top - $0.box.midY <= min(4, $0.box.height * 0.27) }
            .sorted { $0.box.minX < $1.box.minX })
        if firstLine.contains(where: { eventNoteHeaders.contains(normalized($0.text)) }) {
            return inspectEventDateNotes(text, area: area, header: firstLine, source: source, request: request)
        }
        guard let visualRows = rows(text, maxRows: 36), visualRows.count >= 2 else { return nil }
        let pieces = visualRows.map(joinAdjacent)
        guard let header = pieces.first, header.count == 3 else { return nil }
        let roles = header.compactMap { DateColumn(header: normalized($0.text)) }
        guard roles.count == 3, Set(roles).count == 3,
              let labelIndex = roles.firstIndex(of: .event),
              let dateIndex = roles.firstIndex(of: .eventDate),
              let deadlineIndex = roles.firstIndex(of: .applicationDeadline),
              header.indices.dropFirst().allSatisfy({ header[$0].box.minX - header[$0 - 1].box.maxX >= 16 }) else { return nil }
        let divisions = header.indices.dropFirst().map { (header[$0 - 1].box.midX + header[$0].box.midX) / 2 }
        let bands = [area.minX] + divisions + [area.maxX]
        var selected: [Int: Fragment]?
        var seen = Set<String>()
        for line in pieces.dropFirst() {
            // Blank, split, overlapping, duplicate or ambiguous rows cannot
            // lend either date to a neighboring event.
            guard let row = align(line, to: bands), row.count == 3,
                  let label = row[labelIndex], safeLabel(label.text),
                  seen.insert(normalized(label.text)).inserted,
                  let event = row[dateIndex], let deadline = row[deadlineIndex],
                  let range = fullISODateRange(event.text), !range.isEmpty,
                  fullISODateRange(deadline.text)?.count == 1 else { return nil }
            if normalized(label.text) == normalized(request.eventLabel) { selected = row }
        }
        guard let label = selected?[labelIndex], let event = selected?[dateIndex],
              let deadline = selected?[deadlineIndex] else { return nil }
        return PDFEventDateRowEvidence(documentID: source.documentID, pageNumber: source.pageNumber,
            eventLabel: label.text, eventDate: event.text, applicationDeadline: deadline.text,
            eventLabelBounds: label.box, eventDateBounds: event.box, applicationDeadlineBounds: deadline.box)
    }

    private static let eventNoteHeaders: Set<String> = ["website", "notes", "홈페이지", "비고"]
    private static let explicitApplicationDeadline = try! NSRegularExpression(
        pattern: #"^(?:※\s*)?(?:신청\s*마감(?:일)?|application deadline)\s*[:：]\s*([12][0-9]{3}-[0-9]{2}-[0-9]{2})$"#,
        options: [.caseInsensitive]
    )

    // A notes column is not a date role. Only an explicit, date-bearing
    // application deadline annotation in a geometrically witnessed row qualifies.
    private static func inspectEventDateNotes(
        _ fragments: [Fragment], area: CGRect, header: [Fragment],
        source: OriginalPDFRequest, request: PDFEventDateRowRequest
    ) -> PDFEventDateRowEvidence? {
        guard (3...10).contains(header.count),
              header.indices.dropFirst().allSatisfy({ header[$0].box.minX - header[$0 - 1].box.maxX >= 16 }) else { return nil }
        let labels = header.map { normalized($0.text) }
        let eventColumns = labels.indices.filter { DateColumn(header: labels[$0]) == .event }
        let dateColumns = labels.indices.filter { DateColumn(header: labels[$0]) == .eventDate }
        let noteColumns = labels.indices.filter { eventNoteHeaders.contains(labels[$0]) }
        guard eventColumns.count == 1, dateColumns.count == 1, noteColumns.count == 1,
              !labels.contains(where: { DateColumn(header: $0) == .applicationDeadline }),
              let labelIndex = eventColumns.first, let dateIndex = dateColumns.first, let notesIndex = noteColumns.first else { return nil }
        let lines = header.indices.dropFirst().map { (header[$0 - 1].box.midX + header[$0].box.midX) / 2 }
        let bands = [area.minX] + lines + [area.maxX]
        guard let bottomHeader = header.map(\.box.minY).min() else { return nil }
        let belowHeader = fragments.filter { $0.box.maxY < bottomHeader }
        var columns: [Int: [Fragment]] = [:]
        for part in belowHeader {
            let overlaps = [labelIndex, dateIndex, notesIndex].filter { part.box.maxX > bands[$0] && part.box.minX < bands[$0 + 1] }
            if overlaps.isEmpty { continue }
            guard overlaps.count == 1, let index = overlaps.first,
                  part.box.minX >= bands[index] + 2, part.box.maxX <= bands[index + 1] - 2 else { return nil }
            columns[index, default: []].append(part)
        }
        func cellLines(_ index: Int) -> [Fragment]? {
            guard let content = columns[index], let groups = rows(content, maxRows: 36) else { return nil }
            return groups.map { group in
                .init(text: group.map(\.text).joined(separator: " "), box: group.reduce(CGRect.null) { $0.union($1.box) })
            }
        }
        guard let dates = cellLines(dateIndex), dates.count >= 2,
              let eventLabels = cellLines(labelIndex), let notes = cellLines(notesIndex) else { return nil }
        // Adjacent event-date anchors must leave unambiguous whitespace
        // between windows. Never assign a note to the nearest arbitrary line.
        let exactBaselines = dates.map(\.box.midY)
        let gaps = zip(exactBaselines, exactBaselines.dropFirst()).map { $0 - $1 }
        guard let minimumGap = gaps.min(), minimumGap >= 44,
              gaps.allSatisfy({ $0 <= minimumGap * 1.25 }) else { return nil }
        let radius = min(25, minimumGap * 0.33)
        func belongs(_ fragment: Fragment, at index: Int) -> Bool {
            abs(fragment.box.midY - exactBaselines[index]) <= radius
        }
        guard (eventLabels + notes).allSatisfy({ fragment in
            dates.indices.filter { belongs(fragment, at: $0) }.count == 1
        }) else { return nil }
        var seen = Set<String>()
        var proof: PDFEventDateRowEvidence?
        for index in dates.indices {
            let date = dates[index]
            let nameLines = eventLabels.filter { belongs($0, at: index) }
            guard (1...2).contains(nameLines.count), let first = nameLines.first,
                  abs(first.box.midY - date.box.midY) <= 3 else { return nil }
            if let second = nameLines.dropFirst().first {
                let delta = first.box.midY - second.box.midY
                guard (8...25).contains(delta),
                      second.box.minX < first.box.maxX, second.box.maxX > first.box.minX else { return nil }
            }
            let name = nameLines.map(\.text).joined(separator: " ")
            let key = normalized(name)
            guard safeLabel(name), seen.insert(key).inserted else { return nil }
            guard key == normalized(request.eventLabel) else { continue }
            let rowNotes = notes.filter { belongs($0, at: index) }
            let datesInNotes = rowNotes.filter { $0.text.range(of: #"[0-9]{1,4}[./-][0-9]{1,2}|[0-9]{1,2}월|신청\s*마감|application deadline"#, options: [.regularExpression, .caseInsensitive]) != nil }
            guard datesInNotes.count == 1, let note = datesInNotes.first,
                  fullISODateRange(date.text) != nil else { return nil }
            let literal = note.text.trimmingCharacters(in: .whitespaces)
            guard let match = explicitApplicationDeadline.firstMatch(in: literal, range: NSRange(literal.startIndex..., in: literal)),
                  let dateRange = Range(match.range(at: 1), in: literal) else { return nil }
            let deadline = String(literal[dateRange])
            guard fullISODateRange(deadline)?.count == 1 else { return nil }
            proof = .init(documentID: source.documentID, pageNumber: source.pageNumber,
                eventLabel: name, eventDate: date.text, applicationDeadline: deadline,
                eventLabelBounds: nameLines.reduce(CGRect.null) { $0.union($1.box) },
                eventDateBounds: date.box, applicationDeadlineBounds: note.box)
        }
        return proof
    }

    private static func fullISODateRange(_ text: String) -> [String]? {
        let parts = text.replacingOccurrences(of: "–", with: "~")
            .split(separator: "~", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...2).contains(parts.count) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        for part in parts {
            guard part.range(of: #"^[12][0-9]{3}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
            let numbers = part.split(separator: "-").compactMap { Int($0) }
            guard numbers.count == 3,
                  DateComponents(year: numbers[0], month: numbers[1], day: numbers[2]).isValidDate(in: calendar) else { return nil }
        }
        guard parts.count == 1 || parts[0] <= parts[1] else { return nil }
        return parts
    }
}
