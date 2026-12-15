import Foundation
import XCTest
@testable import AgentDocCore

/// The engine bounds a stored original before reading it whole.
/// `copySource` measured the source before copying, so a source that
/// grew during the copy landed past the limit; the replacement path
/// copies nothing, and `resume` fingerprinted the stored file before
/// any size check, so an oversized original was read in full (and a
/// PDF original then handed to PDFKit) with no ceiling applied.
final class EngineStoredOriginalLimitTests: XCTestCase {
    private actor RecordingPublisher: ImportPublishing {
        private(set) var publishCount = 0
        func publish(_ job: DocumentImportJob, store: ImportJobStore) throws {
            publishCount += 1
        }
        func index(_ job: DocumentImportJob, store: ImportJobStore) throws {}
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoc-engine-limit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A sparse file of `bytes` without writing them.
    private func makeSparseFile(at url: URL, bytes: Int64) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(bytes - 1))
        try handle.write(contentsOf: Data([0x25]))
        try handle.close()
    }

    private func assertImportFailure(
        _ expected: ImportFailure,
        _ operation: () async throws -> DocumentImportJob
    ) async {
        do {
            _ = try await operation()
            XCTFail("expected \(expected)")
        } catch let failure as ImportFailure {
            XCTAssertEqual(failure, expected)
        } catch {
            XCTFail("expected \(expected), got \(error)")
        }
    }

    func testResumeRejectsOversizedStoredPDFBeforeFingerprinting() async throws {
        let root = try makeRoot()
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let originals = root.appendingPathComponent("originals")
        let filename = UUID().uuidString + ".pdf"
        try makeSparseFile(
            at: originals.appendingPathComponent(filename),
            bytes: Int64(DocumentImportEngine.maxPDFBytes) + 1)
        var job = DocumentImportJob(
            id: UUID(), documentID: UUID(), title: "Oversized",
            storedFilename: filename, replacesDocument: false)
        job.phase = .paused
        job.sourceCopied = true
        // A well-formed but wrong hash: without the size gate, resume
        // reads the whole file and fails as sourceChanged instead.
        job.sourceHash = String(repeating: "0", count: 64)
        try store.save(job)
        let engine = DocumentImportEngine(store: store, originals: originals)
        let publisher = RecordingPublisher()

        await assertImportFailure(.oversized) {
            try await engine.resume(id: job.id, publisher: publisher, progress: { _ in })
        }
        let publishCount = await publisher.publishCount
        XCTAssertEqual(publishCount, 0)
    }

    func testResumeRejectsEmptyStoredOriginal() async throws {
        let root = try makeRoot()
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let originals = root.appendingPathComponent("originals")
        let filename = UUID().uuidString + ".pdf"
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: originals.appendingPathComponent(filename).path, contents: Data())
        var job = DocumentImportJob(
            id: UUID(), documentID: UUID(), title: "Empty",
            storedFilename: filename, replacesDocument: false)
        job.phase = .paused
        job.sourceCopied = true
        job.sourceHash = String(repeating: "0", count: 64)
        try store.save(job)
        let engine = DocumentImportEngine(store: store, originals: originals)

        await assertImportFailure(.empty) {
            try await engine.resume(
                id: job.id, publisher: RecordingPublisher(), progress: { _ in })
        }
    }

    func testReplacementRejectsOversizedExistingOriginal() async throws {
        let root = try makeRoot()
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let originals = root.appendingPathComponent("originals")
        let filename = UUID().uuidString + ".pdf"
        try makeSparseFile(
            at: originals.appendingPathComponent(filename),
            bytes: Int64(DocumentImportEngine.maxPDFBytes) + 1)
        let source = root.appendingPathComponent("replacement.pdf")
        try Data("%PDF-".utf8).write(to: source)
        let engine = DocumentImportEngine(store: store, originals: originals)
        let publisher = RecordingPublisher()

        // The replacement path copies nothing, so the existing stored
        // original must be bounded before it is fingerprinted.
        await assertImportFailure(.oversized) {
            try await engine.start(
                source: source,
                replacing: (id: UUID(), title: "Replacement", filename: filename),
                publisher: publisher, progress: { _ in })
        }
        let publishCount = await publisher.publishCount
        XCTAssertEqual(publishCount, 0)
    }

    func testOversizedTextSourceLeavesNoStagingFile() async throws {
        let root = try makeRoot()
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let originals = root.appendingPathComponent("originals")
        let source = root.appendingPathComponent("oversized.txt")
        try makeSparseFile(
            at: source, bytes: Int64(PlainTextImportAdapter.maxSourceBytes) + 1)
        let engine = DocumentImportEngine(store: store, originals: originals)

        await assertImportFailure(.oversized) {
            try await engine.start(
                source: source, publisher: RecordingPublisher(), progress: { _ in })
        }
        let stored = (try? FileManager.default.contentsOfDirectory(
            atPath: originals.path)) ?? []
        XCTAssertEqual(stored, [], "no stored or staging file may remain")
    }
}
