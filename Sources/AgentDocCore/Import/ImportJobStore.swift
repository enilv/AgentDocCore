import CryptoKit
import Foundation
import OSLog

// Each store instance is confined to the import actor. Durable checkpoints precede UI progress.
nonisolated struct ImportJobStore: Sendable {
    let root: URL
    private let logger = Logger(subsystem: "AgentDoc", category: "DocumentImport")

    // Checkpoint files are read back after a kill, so they are untrusted
    // input: every read is size-bounded and never follows a symlink out of
    // the store. The caps sit well above what the engine can write (job
    // metadata is a few hundred bytes; a plain-text page checkpoint carries
    // a whole 16 MB document plus its normalized text; a PDF page is
    // capped at 4 MB of text) so existing checkpoints stay readable.
    static let maxJobMetadataBytes = 64_000
    static let maxPageCheckpointBytes = 64_000_000
    static let maxDeletionsBytes = 4_000_000
    static let maxDiagnosticsBytes = 512_000
    // Chunk titles are 42-character prefixes at both producers (PDF
    // page chunks and the plain-text adapter). The cap leaves ample
    // headroom while bounding what a checkpoint can make publish
    // retain in memory and the FTS title column hold: body bytes are
    // already capped, titles were not.
    static let maxCheckpointTitleBytes = 512

    private func readBounded(_ url: URL, maxBytes: Int,
                             failure: ImportFailure = .damagedCheckpoint) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= maxBytes else { throw failure }
        let data = try Data(contentsOf: url)
        // The file may have grown between the size check and the read.
        guard data.count <= maxBytes else { throw failure }
        return data
    }

    static func applicationStore() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true)
        return Self(root: support.appendingPathComponent("ImportJobs", isDirectory: true))
    }

    func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var location = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }

    func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func save(_ job: DocumentImportJob) throws {
        try prepare()
        let folder = directory(for: job.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(job)
        try data.write(to: folder.appendingPathComponent("job.json"), options: .atomic)
    }

    func loadJobs() throws -> [DocumentImportJob] {
        try prepare()
        var jobs: [DocumentImportJob] = []
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            guard let folderID = UUID(uuidString: folder.lastPathComponent) else { continue }
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw ImportFailure.damagedCheckpoint
            }
            let metadata = folder.appendingPathComponent("job.json")
            do {
                let data = try readBounded(metadata, maxBytes: Self.maxJobMetadataBytes)
                let job = try JSONDecoder().decode(DocumentImportJob.self, from: data)
                guard folderID == job.id, job.pipelineVersion == 1,
                      job.processedPages >= 0, job.processedPages <= job.pageCount,
                      job.pageCount >= 0, job.pageCount <= 5_000,
                      job.chunkCount >= 0, job.chunkCount <= 20_000,
                      job.indexedTextBytes >= 0, job.indexedTextBytes <= 16_000_000,
                      job.sourceHash.isEmpty
                        || (job.sourceHash.count == 64 && job.sourceHash.allSatisfy(\.isHexDigit)),
                      job.textPages >= 0, job.textPages <= job.processedPages,
                      UUID(uuidString: String(job.storedFilename.dropLast(4))) != nil,
                      (job.storedFilename.hasSuffix(".pdf") || job.storedFilename.hasSuffix(".txt")),
                      !job.isPlainText || (job.pageCount == 0 && job.processedPages == 0 && job.textPages == 0),
                      !job.publicationCommitted || job.publicationStarted else { throw ImportFailure.damagedCheckpoint }
                jobs.append(job)
            } catch {
                // A corrupt receipt must not hide healthy work or the existing library.
                if FileManager.default.fileExists(atPath: metadata.path) {
                    let backup = folder.appendingPathComponent("damaged-" + UUID().uuidString + ".json")
                    try FileManager.default.moveItem(at: metadata, to: backup)
                }
                var placeholder = DocumentImportJob(id: folderID, documentID: UUID(),
                    title: "확인이 필요한 작업 기록", storedFilename: UUID().uuidString + ".pdf", replacesDocument: false)
                placeholder.phase = .failed
                placeholder.errorCode = .damagedCheckpoint
                try save(placeholder)
                jobs.append(placeholder)
            }
        }
        return jobs.sorted { $0.updatedAt > $1.updatedAt }
    }

    func savePage(_ page: ImportPageCheckpoint, jobID: UUID) throws {
        try JSONEncoder().encode(page).write(to: pageURL(page.pageNumber, jobID: jobID), options: .atomic)
    }

    func hasPage(_ pageNumber: Int, jobID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: pageURL(pageNumber, jobID: jobID).path)
    }

    func loadPage(_ pageNumber: Int, jobID: UUID) throws -> ImportPageCheckpoint {
        let page = try JSONDecoder().decode(ImportPageCheckpoint.self,
            from: readBounded(pageURL(pageNumber, jobID: jobID),
                              maxBytes: Self.maxPageCheckpointBytes))
        // Chunk self-consistency, beyond the size caps: both producers
        // store `normalize(body)` as the normalized text and search
        // trusts that stored form, so a checkpoint whose normalized
        // text disagrees with its body could match terms the cited
        // body does not contain (an empty body could inject a term
        // outright). Chunks only come from pages with text, and only
        // the plain-text page (0) carries source line ranges; a PDF
        // chunk claiming one is not a shape the engine writes.
        guard page.pageNumber == pageNumber,
              page.hasText || page.chunks.isEmpty,
              page.chunks.count <= 20_000,
              page.chunks.reduce(0, { $0 + $1.body.utf8.count }) <= 16_000_000,
              page.chunks.allSatisfy({ chunk in
                  chunk.pageNumber == pageNumber
                      && chunk.title.utf8.count <= Self.maxCheckpointTitleBytes
                      && chunk.normalizedText.utf8.elementsEqual(
                          SearchTextNormalizer.normalize(chunk.body).utf8)
              }),
              pageNumber == 0
                ? page.chunks.allSatisfy({ chunk in
                      guard let start = chunk.sourceLineStart, let end = chunk.sourceLineEnd else { return false }
                      return start >= 1 && end >= start && end <= PlainTextImportAdapter.maxLineCount
                          && Self.bodyLineCountMatches(chunk.body, start: start, end: end)
                  })
                : page.chunks.allSatisfy({
                      $0.sourceLineStart == nil && $0.sourceLineEnd == nil
                  }) else { throw ImportFailure.damagedCheckpoint }
        return page
    }

    func remove(_ id: UUID) throws { try FileManager.default.removeItem(at: directory(for: id)) }

    func prunePages(for job: DocumentImportJob) throws {
        let pages = job.isPlainText ? [0] : Array(1...max(job.pageCount, 1))
        for page in pages {
            let url = pageURL(page, jobID: job.id)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    func record(_ event: ImportEventCode, job: DocumentImportJob, elapsed: TimeInterval = 0) {
        let entry = ImportDiagnosticEvent(id: UUID(), date: .now, event: event,
            phase: job.phase, processedPages: job.processedPages, totalPages: job.pageCount,
            chunkCount: job.chunkCount, durationMilliseconds: Int(max(0, elapsed) * 1_000), failure: job.errorCode)
        // No dynamic errors, paths, names, document identifiers or content enter diagnostics.
        logger.info("import phase=\(job.phase.rawValue, privacy: .public) pages=\(job.processedPages) chunks=\(job.chunkCount)")
        do {
            var events = (try? diagnostics()) ?? []
            events.append(entry)
            events = Array(events.suffix(300))
            let data = try JSONEncoder().encode(events)
            guard data.count <= Self.maxDiagnosticsBytes else { return }
            try data.write(to: root.appendingPathComponent("diagnostics.json"), options: .atomic)
        } catch {
            logger.error("import diagnostics write failed")
        }
    }

    func diagnostics() throws -> [ImportDiagnosticEvent] {
        let url = root.appendingPathComponent("diagnostics.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try readBounded(url, maxBytes: Self.maxDiagnosticsBytes, failure: .storage)
        return try JSONDecoder().decode([ImportDiagnosticEvent].self, from: data)
    }

    func deletions() throws -> [ImportDeletion] {
        let url = root.appendingPathComponent("deletions.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try readBounded(url, maxBytes: Self.maxDeletionsBytes, failure: .storage)
        let deletions = try JSONDecoder().decode([ImportDeletion].self, from: data)
        guard deletions.allSatisfy({
            UUID(uuidString: String($0.storedFilename.dropLast(4))) != nil
                && ($0.storedFilename.hasSuffix(".pdf") || $0.storedFilename.hasSuffix(".txt"))
        }) else { throw ImportFailure.damagedCheckpoint }
        return deletions
    }

    func saveDeletions(_ deletions: [ImportDeletion]) throws {
        try prepare()
        let data = try JSONEncoder().encode(deletions)
        // Never write a file the bounded reader would refuse on next launch.
        guard data.count <= Self.maxDeletionsBytes else { throw ImportFailure.storage }
        try data.write(to: root.appendingPathComponent("deletions.json"), options: .atomic)
    }

    // `body.components(separatedBy: "\n").count` is the LF count plus
    // one, so the line-range check needs only the LF bytes — counting
    // them avoids materializing an array of line copies for a body
    // that can run to the 16 MB ceiling, and the scan stops as soon
    // as the count passes the claimed range.
    private static func bodyLineCountMatches(_ body: String, start: Int, end: Int) -> Bool {
        let expectedNewlines = end - start
        var newlines = 0
        for byte in body.utf8 where byte == 0x0A {
            newlines += 1
            if newlines > expectedNewlines { return false }
        }
        return newlines == expectedNewlines
    }

    private func pageURL(_ page: Int, jobID: UUID) -> URL {
        directory(for: jobID).appendingPathComponent("page-\(page).json")
    }

    static func fingerprint(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
