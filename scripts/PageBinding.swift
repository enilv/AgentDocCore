// Synthetic home only. No user PDFs or external fixtures.
@testable import AgentDocCore
import SQLite3
import CoreText
import Foundation
import PDFKit
import CryptoKit
import Synchronization

@main struct PageBinding {
    enum Failure: Error { case home, pdf, identity, changed, phase }

    static func makePDF(_ folder: URL, value: String, long: Bool = false, tables: Int = 1, cover: String = "Archive cover") throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Ledger.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(file as CFURL, mediaBox: &box, nil) else { throw Failure.pdf }
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        func row(_ fields: [String], y: CGFloat) {
            for (field, x) in zip(fields, [102.0, 246, 381, 493]) {
                let string = NSAttributedString(string: field, attributes: [.init(kCTFontAttributeName as String): font])
                let line = CTLineCreateWithAttributedString(string)
                pdf.textPosition = CGPoint(x: x - CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: y)
                CTLineDraw(line, pdf)
            }
        }
        if long {
            for _ in 1...221 {
                pdf.beginPDFPage(nil)
                row(["Rainfall gauge observation report for the district"], y: 700)
                pdf.endPDFPage()
            }
        }
        pdf.beginPDFPage(nil)
        row([cover], y: 700)
        pdf.endPDFPage()
        for _ in 0..<tables {
            pdf.beginPDFPage(nil)
            row(["District", "Issued", "Expired", "Renewed"], y: 640)
            row(["East", "135", "21", "8"], y: 607)
            row(["North", value, "13", "4"], y: 579)
            row(["South", "324", "11", "9"], y: 551)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return file
    }

    // Reject the second receipt after both PDFs have been validated.
    @MainActor static func checkRollback(_ support: URL, ignore: Bool) async throws {
        let path = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw Failure.home }
        func snapshot() throws -> [String] {
            let query = """
            SELECT f.document_id, chunk_id, page_number, body, source_digest, indexed_digest
            FROM document_chunks_fts f JOIN indexed_source_receipts r ON f.document_id = r.document_id
            ORDER BY f.document_id, chunk_id
            """
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { throw Failure.identity }
            var rows = [String]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return rows
                case SQLITE_ROW:
                    rows.append((0..<6).map { String(cString: sqlite3_column_text(statement, Int32($0))) }.joined(separator: "|"))
                default: throw Failure.identity
                }
            }
        }
        let before = try snapshot()
        let action = ignore ? "IGNORE" : "ABORT, 'synthetic receipt failure'"
        let trigger = """
        CREATE TRIGGER fail_second BEFORE INSERT ON indexed_source_receipts
        WHEN (SELECT count(*) FROM indexed_source_receipts) = 1
        BEGIN SELECT RAISE(\(action)); END
        """
        guard !before.isEmpty, sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK else { throw Failure.identity }
        do {
            _ = try await AgentDocLibrary.openPersistent()
            print("unexpected restore success", ignore, "joined rows", before.count, try snapshot().count)
            exit(1)
        } catch let error as NSError where error.domain == "AgentDoc.SQLiteDocumentSearchIndex"
            && error.localizedDescription.contains(ignore ? "원문 색인 식별자" : "synthetic receipt failure") {}
        let after = try snapshot()
        print("joined rows before and after interrupted restore", before.count, after.count)
        guard sqlite3_exec(db, "DROP TRIGGER fail_second", nil, nil, nil) == SQLITE_OK,
              before == after else { exit(1) }
    }

    // Keep the literal evidence unchanged. Only move the PDF table and TXT paragraph.
    @MainActor static func layout(_ phase: String, home: URL) async throws {
        let fm = FileManager.default
        let proof = home.appendingPathComponent("layout.json")
        let table = home.appendingPathComponent("Reordered.pdf")
        let fact = "Quartz R2 standard warranty is 7 years from purchase."
        let padding = "Archive notice\n\n\n"
        let movedText = padding + padding + fact
        let newEdition = phase == "layoutNew" || phase == "layoutReopen"
        let ids = phase == "layoutSeed" ? [] : try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))
        if phase == "layoutReject" || phase == "layoutRejectText" {
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.changed }
            catch AgentDocPersistenceError.originalMismatch {}
            let pdf = phase == "layoutReject"
            let name = PersistentDocumentStore.filename(ids[pdf ? 0 : 1], text: !pdf)
            let path = try DocumentImportService.storedDocumentURL(named: name)
            try fm.moveItem(at: path, to: home.appendingPathComponent("revision-" + name))
            try fm.moveItem(at: home.appendingPathComponent(name), to: path)
            if pdf {
                // Isolate the next failure: only the text file will differ.
                let textName = PersistentDocumentStore.filename(ids[1], text: true)
                let textPath = try DocumentImportService.storedDocumentURL(named: textName)
                try fm.moveItem(at: textPath, to: home.appendingPathComponent(textName))
                try Data(movedText.utf8).write(to: textPath, options: .withoutOverwriting)
            }
            print(phase, "refused mismatched original")
            return
        }
        let library = try await AgentDocLibrary.openPersistent()
        if phase == "layoutSeed" {
            let original = try makePDF(home, value: "287 count")
            guard let pdf = PDFDocument(url: original), pdf.pageCount == 2 else { throw Failure.pdf }
            pdf.exchangePage(at: 0, withPageAt: 1)
            guard pdf.write(to: table) else { throw Failure.pdf }
            _ = try await library.importPDF(at: original)
            _ = try await library.importText(title: "Bulletin", text: padding + fact)
        } else if phase == "layoutNew" {
            _ = try await library.importPDF(at: table)
            _ = try await library.importText(title: "Revised", text: movedText)
        }
        let pdfTitle = newEdition ? "Reordered.pdf" : "Ledger.pdf"
        let textTitle = newEdition ? "Revised.txt" : "Bulletin.txt"
        let page = newEdition ? 1 : 2
        let line = newEdition ? 7 : 4
        let query = "According to \"\(pdfTitle)\", which North district permits expired or were renewed?"
        let question = "According to \"\(textTitle)\", what is the Quartz R2 standard warranty period?"
        let pdfHit = try await library.askVerified(query)
        let textHit = try await library.askVerified(question)
        guard let candidate = pdfHit.relatedCandidates.first,
              let opened = try await library.inspectRelatedCandidate(candidate),
              opened.location == .pdfPage(page), opened.passage.contains("287"),
              let chunk = textHit.results.first?.chunk, chunk.sourceLineRange == line...line,
              textHit.answer.factualCitations.first?.sourceChunkID == chunk.id,
              textHit.answer.factualCitations.first?.body == fact else { throw Failure.identity }
        let request = PDFTableCellRequest(region: CGRect(x: 55, y: 525, width: 510, height: 150),
            headers: ["District", "Issued", "Expired", "Renewed"],
            rowLabel: "North", columnLabel: "Issued", unit: "count")
        guard let cell = try await library.inspectPDFTableCell(documentID: opened.documentID,
                                                               pageNumber: page, request: request),
              cell.literalCell == "287 count", cell.pageNumber == page,
              try await library.inspectPDFTableCell(documentID: opened.documentID,
                                                    pageNumber: 3 - page, request: request) == nil
        else { throw Failure.identity }
        let keys = [opened.documentID, chunk.documentID, candidate.result.chunk.id, chunk.id]
        print(phase, "PDF table page", page, "TXT factual line", line)
        if phase == "layoutSeed" {
            try JSONEncoder().encode(keys).write(to: proof, options: .withoutOverwriting)
            let name = PersistentDocumentStore.filename(opened.documentID, text: false)
            let path = try DocumentImportService.storedDocumentURL(named: name)
            try fm.moveItem(at: path, to: home.appendingPathComponent(name))
            try fm.copyItem(at: table, to: path)
            guard try await library.inspectRelatedCandidate(candidate) == nil,
                  try await library.askVerified(question).answer.factualCitations.first?.sourceChunkID == chunk.id
            else { throw Failure.changed }
        } else if phase == "layoutNew" {
            guard Set(keys).isDisjoint(with: ids) else { throw Failure.identity }
            try JSONEncoder().encode(keys).write(to: home.appendingPathComponent("new.json"), options: .withoutOverwriting)
        } else {
            let expected = newEdition ? try JSONDecoder().decode([UUID].self, from: Data(contentsOf: home.appendingPathComponent("new.json"))) : ids
            guard keys == expected else { throw Failure.identity }
        }
    }

    @MainActor static func links(_ phase: String, home: URL) async throws {
        let fm = FileManager.default
        let proof = home.appendingPathComponent("sources.json")
        let paths = ["original", "linked", "other"].map { home.appendingPathComponent($0 + "/Ledger.pdf") }
        struct Source: Codable {
            let id: UUID
            let chunk: UUID
            let digest: Data
            let filename: String
        }
        func inode(_ file: URL) throws -> ino_t {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.home }
            return info.st_ino
        }
        func hash(_ url: URL) throws -> Data { Data(SHA256.hash(data: try Data(contentsOf: url))) }
        let query = "Which North district permits expired or were renewed?"
        if phase == "linksRefuse" {
            let source = try JSONDecoder().decode([Source].self, from: Data(contentsOf: proof))[0]
            let path = try DocumentImportService.storedDocumentURL(named: source.filename)
            let alias = home.appendingPathComponent("private-alias.pdf")
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.changed }
            catch AgentDocPersistenceError.unsafeStorage {}
            guard try inode(path) == inode(alias), try hash(alias) == source.digest else { throw Failure.changed }
            print("reopen refused shared private copy, both paths preserved")
            return
        }
        let library = try await AgentDocLibrary.openPersistent()
        if phase == "linksSeed" {
            _ = try makePDF(paths[0].deletingLastPathComponent(), value: "287")
            try fm.createDirectory(at: paths[1].deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.linkItem(at: paths[0], to: paths[1])
            _ = try makePDF(paths[2].deletingLastPathComponent(), value: "728")
            var saved = [Source]()
            for path in paths {
                let digest = try hash(path)
                let doc = try await library.importPDF(at: path)
                let hits = try await library.askVerified(query).relatedCandidates
                guard let hit = hits.first(where: { $0.result.chunk.documentID == doc.id }) else { throw Failure.identity }
                saved.append(Source(id: doc.id, chunk: hit.result.chunk.id, digest: digest, filename: doc.storedFilename))
            }
            let copies = try saved.map { try DocumentImportService.storedDocumentURL(named: $0.filename) }
            guard Set(saved.map(\.id)).count == 3, Set(saved.map(\.chunk)).count == 3,
                  try Set((paths + copies).map(inode)).count == 5
            else { throw Failure.identity }
            try JSONEncoder().encode(saved).write(to: proof, options: .withoutOverwriting)
        }
        let sources = try JSONDecoder().decode([Source].self, from: Data(contentsOf: proof))
        if phase == "linksRemove" {
            let path = try DocumentImportService.storedDocumentURL(named: sources[1].filename)
            try await library.removeDocument(id: sources[1].id)
            guard !fm.fileExists(atPath: path.path) else { throw Failure.changed }
        }
        if phase == "linksGuard" {
            // An external hard link to the private copy invalidates its exclusive ownership.
            let path = try DocumentImportService.storedDocumentURL(named: sources[0].filename)
            let alias = home.appendingPathComponent("private-alias.pdf")
            try fm.linkItem(at: path, to: alias)
            do { try await library.removeDocument(id: sources[0].id); throw Failure.changed }
            catch AgentDocPersistenceError.unsafeStorage {}
            guard try inode(path) == inode(alias), try hash(path) == sources[0].digest else { throw Failure.changed }
        }
        guard try inode(paths[0]) == inode(paths[1]), try inode(paths[0]) != inode(paths[2]) else { throw Failure.changed }
        for (path, source) in zip(paths, sources) {
            guard try hash(path) == source.digest else { throw Failure.changed }
        }
        let active: [Int]
        switch phase {
        case "linksSeed": active = [0, 1, 2]
        case "linksRemove", "linksReopen": active = [0, 2]
        case "linksGuard": active = [2]
        default: throw Failure.phase
        }
        let docs = await library.documents
        guard Set(docs.filter(\.hasSearchableText).map(\.id)) == Set(active.map { sources[$0].id })
        else { throw Failure.identity }
        let hits = try await library.askVerified(query).relatedCandidates
        guard Set(hits.map(\.result.chunk.id)) == Set(active.map { sources[$0].chunk }) else { throw Failure.identity }
        for i in active {
            let source = sources[i]
            guard let hit = hits.first(where: { $0.result.chunk.id == source.chunk }),
                  let opened = try await library.inspectRelatedCandidate(hit), opened.documentID == source.id,
                  opened.location == .pdfPage(2), opened.passage.contains(i == 2 ? "728" : "287"),
                  try hash(DocumentImportService.storedDocumentURL(named: source.filename)) == source.digest
            else { throw Failure.identity }
        }
        print(phase, "external paths intact", paths.count, "verified source IDs", hits.count)
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        // Foundation can ignore TMPDIR on macOS. Keep the isolated support-root check below.
        guard let scratch = ProcessInfo.processInfo.environment["TMPDIR"] else { throw Failure.home }
        let home = URL(fileURLWithPath: scratch, isDirectory: true).resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let phase = CommandLine.arguments.last
        if phase == "tableIntent" {
            let root = try PersistentDocumentStore.directory(in: support)
            let reads = Mutex<[String]?>(nil)
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                try reads.withLock { names in
                    guard names != nil else { return }
                    names?.append(url.lastPathComponent)
                    if names?.count == 2, let first = names?.first {
                        let marker = Data([2]) + Data(repeating: 0, count: 32) + Data(first.utf8)
                        try marker.write(to: root.appendingPathComponent(first + ".pending"), options: .withoutOverwriting)
                    }
                }
            })
            let library = AgentDocLibrary(indexURL: store.indexURL, backend: RuleBasedIntelligenceBackend(),
                deleteStoredFile: DocumentImportService.deleteStoredFile, persistentStore: store)
            let a = try await library.importPDF(at: makePDF(home.appendingPathComponent("a"), value: "287"))
            let b = try await library.importPDF(at: makePDF(home.appendingPathComponent("b"), value: "728"))
            func search() async throws -> PDFTablePageCandidateReport {
                try await library.findOriginalPDFTablePages(documentIDs: [a.id, b.id], rowHeader: "District",
                    columnHeaders: ["Issued", "Expired", "Renewed"], rowLabel: "North")
            }
            let before = try await search()
            guard before.candidates.map(\.documentID) == [a.id, b.id],
                  before.candidates.map(\.pageNumber) == [2, 2], !before.wasLimited else { throw Failure.identity }
            reads.withLock { $0 = [] }
            let report = try await search()
            guard reads.withLock({ $0 }) == [a.storedFilename, b.storedFilename] else { throw Failure.phase }
            print("tableIntent checked", report.originalPagesChecked, "kept",
                  report.candidates.map { $0.documentID == a.id ? "A" : "B" }, "limited", report.wasLimited)
            guard report.candidates.map(\.documentID) == [b.id], report.candidates.map(\.pageNumber) == [2],
                  report.originalPagesChecked == 2, report.indexedHintPages == 2, report.wasLimited else { exit(1) }
            return
        }
        if let phase, phase.hasPrefix("links") { try await links(phase, home: home); return }
        if let phase, phase.hasPrefix("layout") { try await layout(phase, home: home); return }
        if phase == "cancelOpen" {
            let index = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            let before = try Data(contentsOf: index)
            let (started, signal) = AsyncStream<Void>.makeStream()
            let task = Task { @MainActor in
                signal.yield(())
                _ = try await AgentDocLibrary.openPersistent()
            }
            let observer = Task.detached {
                for await _ in started {
                    try await Task.sleep(for: .milliseconds(3))
                    task.cancel()
                    break
                }
            }
            try await observer.value
            do { try await task.value; throw Failure.changed } catch is CancellationError {}
            guard !before.isEmpty, try Data(contentsOf: index) == before else { throw Failure.identity }
            print("cancelled reopen retained exact SQLite bytes")
            return
        }
        if phase == "fault" {
            try await checkRollback(support, ignore: false)
            try await checkRollback(support, ignore: true)
            return
        }
        if phase == "interrupted" {
            let store = try PersistentDocumentStore()
            let name = PersistentDocumentStore.filename(UUID(), text: false)
            try store.beginPDFCopy(name, source: home.appendingPathComponent("a/Ledger.pdf"))
            let replacement = home.appendingPathComponent("b/Ledger.pdf")
            let path = support.appendingPathComponent("ImportedDocuments").appendingPathComponent(name)
            try fm.copyItem(at: replacement, to: path)
            do {
                try await Task.detached {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try store.discardIncompleteCopy(name)
                }.value
                throw Failure.changed
            } catch AgentDocPersistenceError.originalMismatch {}
            guard try Data(contentsOf: path) == Data(contentsOf: replacement) else { throw Failure.changed }
            print("other PDF edition preserved on rollback")
            return
        }
        if phase == "memory" {
            let session = AgentDocLibrary()
            let doc = try await session.importPDF(at: home.appendingPathComponent("a/Ledger.pdf"))
            let result = try await session.findOriginalPDFTablePages(documentIDs: [doc.id], rowHeader: "District",
                columnHeaders: ["Issued", "Expired", "Renewed"], rowLabel: "North")
            guard result.candidates.map(\.documentID) == [doc.id], result.candidates.first?.pageNumber == 2,
                  !result.wasLimited else { throw Failure.identity }
            print("session-only page verified")
            return
        }
        let library = try await AgentDocLibrary.openPersistent()
        let proof = home.appendingPathComponent("ids.json")
        if let phase, phase.hasPrefix("permission") {
            let dir = support.appendingPathComponent("ImportedDocuments")
            let root = try PersistentDocumentStore.directory(in: support)
            let question = "What is the Quartz R2 standard warranty period?"
            if phase == "permissionCancel" || phase == "permissionLive" {
                for i in 0..<64 {
                    _ = try await library.importText(title: "Manual \(i)", text: i == 0
                        ? "Quartz R2 standard warranty is 7 years from purchase." : "Pump \(i) rated capacity is 48 liters.")
                }
                let answer = try await library.askVerified(question)
                guard let id = answer.answer.factualCitations.first?.sourceChunkID else { throw Failure.identity }
                let allIDs = await library.documents.map(\.id)
                try JSONEncoder().encode([id] + allIDs).write(to: proof, options: .withoutOverwriting)
                let file = try makePDF(home, value: "287", long: true)
                guard let mode = try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber else { throw Failure.home }
                defer { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dir.path) }
                let task = Task { @MainActor in try await library.importPDF(at: file) }
                try await Task.detached {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while ContinuousClock.now < deadline {
                        if try FileManager.default.contentsOfDirectory(atPath: dir.path).contains(where: { $0.hasSuffix(".pdf") }) {
                            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
                            task.cancel()
                            return
                        }
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    throw Failure.phase
                }.value
                do { _ = try await task.value; throw Failure.changed } catch is CancellationError {}
            }
            let docs = await library.documents
            let pending = docs.filter { !$0.hasSearchableText }
            let markers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".pending") }
            let pdfs = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".pdf") }
            let expected = phase == "permissionReopen" ? 0 : 1
            let hits = try await library.askVerified("Which North district permits expired or were renewed?")
            let cache = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("search.sqlite"))
            let original = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))
            let active = Set(docs.filter(\.hasSearchableText).map(\.id))
            let rows = cache.status().indexedChunkCount
            print(phase, "files", pdfs.count, "markers", markers.count, "visible retries", pending.count,
                  "rows", rows, "related hits", hits.results.count)
            guard pending.count == expected, pdfs.count == expected, markers.count == expected,
                  docs.count == 64 + expected, pdfs == pending.map(\.storedFilename),
                  rows == 64, active.count == 64, active == Set(original.dropFirst()), hits.answer.factualCitations.isEmpty,
                  hits.results.allSatisfy({ active.contains($0.chunk.documentID) }),
                  try await library.askVerified(question).answer.factualCitations.first?.sourceChunkID == original.first
            else { exit(1) }
            if phase == "permissionRetry" || phase == "permissionLive" { try await library.removeDocument(id: pending[0].id) }
            return
        }
        if phase == "twins" || phase == "twinReopen" {
            let source = home.appendingPathComponent("Ledger.pdf")
            let dir = support.appendingPathComponent("ImportedDocuments")
            let root = try PersistentDocumentStore.directory(in: support)
            if phase == "twins" {
                _ = try makePDF(home, value: "287")
                for _ in 0..<2 { _ = try await library.importPDF(at: source) }
            }
            struct SavedSource: Decodable {
                let id: UUID
                let digest: Data
                let chunkIDs: [UUID]
            }
            let digest = SHA256.hash(data: try Data(contentsOf: source))
            func identities() async throws -> [UUID: UUID] {
                let docs = await library.documents
                let answer = try await library.askVerified("Which North district permits expired or were renewed?")
                var ids = [UUID: UUID]()
                guard docs.count == 2, Set(docs.map(\.storedFilename)).count == 2 else { throw Failure.identity }
                for doc in docs {
                    let url = dir.appendingPathComponent(doc.storedFilename)
                    let record = try Data(contentsOf: root.appendingPathComponent(doc.id.uuidString + ".record"))
                    let saved = try JSONDecoder().decode(SavedSource.self, from: record.dropFirst(32))
                    guard saved.id == doc.id, saved.digest.elementsEqual(digest),
                          SHA256.hash(data: try Data(contentsOf: url)) == digest,
                          let hit = answer.relatedCandidates.first(where: { $0.result.chunk.documentID == doc.id }),
                          let opened = try await library.inspectRelatedCandidate(hit),
                          saved.chunkIDs.contains(hit.result.chunk.id),
                          opened.documentID == doc.id, opened.location == .pdfPage(2),
                          opened.passage.contains("287") else { throw Failure.identity }
                    ids[doc.id] = hit.result.chunk.id
                }
                guard Set(ids.values).count == 2 else { throw Failure.identity }
                return ids
            }
            let initial = try await identities()
            if phase == "twins" {
                try JSONEncoder().encode(initial).write(to: proof, options: .withoutOverwriting)
                let link = home.appendingPathComponent("Alias.pdf")
                try fm.createSymbolicLink(at: link, withDestinationURL: source)
                for target in [library, AgentDocLibrary()] {
                    do { _ = try await target.importPDF(at: link); throw Failure.changed }
                    catch DocumentImportError.inaccessibleFile {}
                }
                let names = try fm.contentsOfDirectory(atPath: dir.path)
                let markers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".pending") }
                print("link rejected, copies", names.count, "markers", markers.count, "documents", await library.documents.count)
                guard names.count == 2, markers.isEmpty, try await identities() == initial,
                      try fm.destinationOfSymbolicLink(atPath: link.path) == source.path,
                      SHA256.hash(data: try Data(contentsOf: source)) == digest else { throw Failure.changed }
            } else {
                guard try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: proof)) == initial else { throw Failure.identity }
                print("same PDF hash, two stable document and page-2 passage IDs")
            }
            return
        }
        if phase == "repeatTables" {
            var selected = [UUID]()
            for (number, count) in [8, 8, 1].enumerated() {
                let url = try makePDF(home.appendingPathComponent("edition-\(number)"),
                                      value: String(721 + number), tables: count)
                let doc = try await library.importPDF(at: url)
                selected.append(doc.id)
            }
            let report = try await library.findOriginalPDFTablePages(documentIDs: selected, rowHeader: "District",
                columnHeaders: ["Issued", "Expired", "Renewed"], rowLabel: "North")
            let owners = report.candidates.map(\.documentID)
            print("17 equal hints, examined", report.originalPagesChecked, "distinct owners", Set(owners).count)
            guard report.indexedHintPages == 17, report.originalPagesChecked == 16, report.wasLimited,
                  owners == selected + selected.prefix(2), report.candidates.map(\.pageNumber) == [2, 2, 2, 3, 3]
            else { throw Failure.identity }
            let docs = await library.documents
            for hit in report.candidates {
                guard let index = selected.firstIndex(of: hit.documentID),
                      let doc = docs.first(where: { $0.id == hit.documentID }),
                      let pdf = PDFDocument(url: try DocumentImportService.storedDocumentURL(named: doc.storedFilename)),
                      pdf.page(at: hit.pageNumber - 1)?.string?.contains(String(721 + index)) == true
                else { throw Failure.identity }
            }
            return
        }
        if phase == "cancel" {
            let file = try makePDF(home, value: "287", long: true)
            let dir = support.appendingPathComponent("ImportedDocuments")
            let root = try PersistentDocumentStore.directory(in: support)
            let task = Task { @MainActor in _ = try await library.importPDF(at: file) }
            let observer = Task.detached {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while ContinuousClock.now < deadline {
                    if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
                       files.contains(where: { $0.hasSuffix(".pdf") }) {
                        task.cancel()
                        return true
                    }
                    try await Task.sleep(for: .milliseconds(1))
                }
                return false
            }
            guard try await observer.value else { throw Failure.phase }
            do { try await task.value; throw Failure.changed } catch is CancellationError {}
            let files = try fm.contentsOfDirectory(atPath: dir.path)
            let markers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".pending") }
            let docs = await library.documents
            print("cancel after private copy: originals", files.count, "markers", markers.count, "documents", docs.count)
            guard files.isEmpty, markers.isEmpty, docs.isEmpty, fm.fileExists(atPath: file.path) else { exit(1) }
            return
        }
        if phase == "retryLong" || phase == "verifyLong" {
            if phase == "retryLong" {
                let doc = try await library.importPDF(at: home.appendingPathComponent("Ledger.pdf"))
                try JSONEncoder().encode(doc.id).write(to: proof, options: .withoutOverwriting)
            }
            let id = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: proof))
            let result = try await library.askVerified("Which North district permits expired or were renewed?")
            guard await library.documents.count == 1, let candidate = result.relatedCandidates.first,
                  candidate.result.chunk.documentID == id, candidate.result.chunk.pageNumber == 223,
                  let original = try await library.inspectRelatedCandidate(candidate),
                  original.documentID == id, original.passage.contains("287") else { throw Failure.identity }
            print("long PDF matched page 223 and passage", phase ?? "")
            return
        }
        if phase == "seed" {
            let a = try await library.importPDF(at: makePDF(home.appendingPathComponent("a"), value: "287"))
            let b = try await library.importPDF(at: makePDF(home.appendingPathComponent("b"), value: "728"))
            guard a.title == b.title, a.id != b.id else { throw Failure.identity }
            try JSONEncoder().encode([a.id, b.id]).write(to: proof, options: .withoutOverwriting)
        }
        let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))
        func shortlist() async throws -> PDFTablePageCandidateReport {
            try await library.findOriginalPDFTablePages(documentIDs: ids, rowHeader: "District",
                columnHeaders: ["Issued", "Expired", "Renewed"], rowLabel: "North")
        }
        if phase == "context" {
            let query = "Which North district permits expired or were renewed?"
            let candidates = try await library.askVerified(query).relatedCandidates
            guard let chosen = candidates.first(where: { $0.result.chunk.documentID == ids[0] }),
                  let other = candidates.first(where: { $0.result.chunk.documentID == ids[1] }),
                  let doc = await library.documents.first(where: { $0.id == ids[0] }),
                  let original = try await library.inspectRelatedCandidate(chosen),
                  original.location == .pdfPage(2), original.passage.contains("287") else { throw Failure.identity }
            let path = try DocumentImportService.storedDocumentURL(named: doc.storedFilename)
            let saved = home.appendingPathComponent("context-held.pdf")
            let replacement = try makePDF(home.appendingPathComponent("revision"), value: "287",
                                          cover: "Withdrawn. Do not use the next table.")
            try fm.moveItem(at: path, to: saved)
            try fm.copyItem(at: replacement, to: path)
            let stale = try await library.inspectRelatedCandidate(chosen)
            let sibling = try await library.inspectRelatedCandidate(other)
            let fresh = try await library.askVerified(query)
            print("same page, changed cover: stale inspection", stale != nil, "fresh hits", fresh.results.count)
            try fm.moveItem(at: path, to: home.appendingPathComponent("context-revision.pdf"))
            try fm.moveItem(at: saved, to: path)
            guard stale == nil, sibling?.passage.contains("728") == true,
                  fresh.results.map(\.chunk.documentID) == [ids[1]],
                  try await library.inspectRelatedCandidate(chosen)?.passage == original.passage else { exit(1) }
            return
        }
        if phase == "failedRemoval" || phase == "retire" || phase == "stale" {
            let originals = support.appendingPathComponent("ImportedDocuments")
            let saved = home.appendingPathComponent("held-for-retry.pdf")
            if phase == "failedRemoval" {
                guard let first = await library.documents.first(where: { $0.id == ids[0] }) else { throw Failure.identity }
                let path = originals.appendingPathComponent(first.storedFilename)
                try fm.moveItem(at: path, to: saved)
                try fm.copyItem(at: home.appendingPathComponent("b/Ledger.pdf"), to: path)
                do {
                    try await library.removeDocument(id: first.id)
                    throw Failure.changed
                } catch AgentDocPersistenceError.originalMismatch {}
                guard try Data(contentsOf: path) == Data(contentsOf: home.appendingPathComponent("b/Ledger.pdf"))
                else { throw Failure.changed }
                try fm.moveItem(at: path, to: home.appendingPathComponent("held-replacement.pdf"))
                try fm.moveItem(at: saved, to: path)
            } else if phase == "retire" {
                try await library.removeDocument(id: ids[0])
            }
            let partial = try await shortlist()
            print(phase ?? "", "checked", partial.originalPagesChecked, "pages", partial.candidates.map(\.pageNumber),
                  "limited", partial.wasLimited)
            guard partial.wasLimited, partial.indexedHintPages == 1, partial.originalPagesChecked == 1,
                  partial.candidates.map(\.documentID) == [ids[1]], partial.candidates.first?.pageNumber == 2
            else { exit(1) }
            let missing = try await library.findOriginalPDFTablePages(documentIDs: [ids[0]], rowHeader: "District",
                columnHeaders: ["Issued", "Expired", "Renewed"], rowLabel: "North")
            guard missing.candidates.isEmpty, missing.wasLimited, missing.originalPagesChecked == 0
            else { throw Failure.changed }
            return
        }
        let report = try await shortlist()
        print("clean", report.indexedHintPages, report.candidates.map(\.pageNumber))
        guard report.candidates.map(\.documentID) == ids, report.candidates.map(\.pageNumber) == [2, 2]
        else { throw Failure.identity }
        let docs = await library.documents
        for (id, value) in zip(ids, ["287", "728"]) {
            guard let doc = docs.first(where: { $0.id == id }),
                  let pdf = PDFDocument(url: support.appendingPathComponent("ImportedDocuments").appendingPathComponent(doc.storedFilename)),
                  pdf.page(at: 1)?.string?.contains(value) == true else { throw Failure.identity }
        }
        if phase == "seed" || phase == "reopen" { return }
        guard phase == "change", let a = await library.documents.first(where: { $0.id == ids[0] })
        else { throw Failure.phase }
        let question = "Which North district permits expired or were renewed?"
        let baseline = try await library.askVerified(question)
        guard Set(baseline.results.map(\.chunk.documentID)) == Set(ids) else { throw Failure.identity }
        let stored = support.appendingPathComponent("ImportedDocuments").appendingPathComponent(a.storedFilename)
        let backup = home.appendingPathComponent("held.pdf")
        // An absent cell in a verified document is an ordinary nil result.
        // A substituted persistent edition must instead be rejected before PDFKit
        // inspects even a query that has no matching cell (previously nil skipped
        // the post-inspection digest check).
        let missingCell = PDFTableCellRequest(region: CGRect(x: 55, y: 525, width: 510, height: 150),
            headers: ["District", "Issued", "Expired", "Renewed"],
            rowLabel: "Nonexistent district", columnLabel: "Issued", unit: "count")
        guard try await library.inspectPDFTableCell(documentID: a.id, pageNumber: 2,
            request: missingCell) == nil else { throw Failure.identity }
        try fm.moveItem(at: stored, to: backup)
        try fm.copyItem(at: home.appendingPathComponent("b/Ledger.pdf"), to: stored)
        do {
            _ = try await library.inspectPDFTableCell(documentID: a.id, pageNumber: 2, request: missingCell)
            throw Failure.changed
        } catch AgentDocPersistenceError.originalMismatch {}
        print("changed PDF absent-cell request rejected before inspection")
        do {
            _ = try await library.previewPDFPage(documentID: a.id, pageNumber: 2)
            throw Failure.changed
        } catch AgentDocPersistenceError.originalMismatch {}
        let filtered = try await library.askVerified(question)
        guard filtered.results.map(\.chunk.documentID) == [ids[1]],
              filtered.results.first?.chunk.pageNumber == 2, filtered.answer.factualCitations.isEmpty
        else { throw Failure.changed }
        let result = try await shortlist()
        print("changed PDF admitted", result.candidates.contains { $0.documentID == a.id }, "limited", result.wasLimited)
        try fm.moveItem(at: stored, to: home.appendingPathComponent("substituted.pdf"))
        try fm.moveItem(at: backup, to: stored)
        let restored = try await library.askVerified(question)
        guard restored.results.map(\.chunk.id) == baseline.results.map(\.chunk.id),
              try await library.inspectPDFTableCell(documentID: a.id, pageNumber: 2, request: missingCell) == nil
        else { throw Failure.identity }
        print("same-title PDF query retained only verified page 2, restored both chunk IDs")
        guard result.candidates.map(\.documentID) == [ids[1]], result.candidates.first?.pageNumber == 2,
              result.wasLimited else { throw Failure.changed }
    }
}
