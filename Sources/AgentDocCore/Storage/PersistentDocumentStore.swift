import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Storage checks can also propagate underlying file or SQLite errors.
/// Switch on cases for recovery. Descriptions omit paths and source text.
public enum AgentDocPersistenceError: LocalizedError, Sendable {
    case alreadyOpen, damagedRecord, originalMismatch, unsafeStorage

    public var errorDescription: String? {
        switch self {
        case .alreadyOpen:
            "문서 보관함이 이미 열려 있습니다. 열려 있는 보관함을 사용하거나 닫은 뒤 다시 시도하세요."
        case .damagedRecord:
            "문서 기록을 읽을 수 없습니다. 저장된 파일을 보존하고 백업을 확인하세요."
        case .originalMismatch:
            "저장된 원본과 문서 기록이 일치하지 않습니다. 원본을 확인한 뒤 보관함을 다시 여세요."
        case .unsafeStorage:
            "저장 위치를 확인할 수 없습니다. 보관함 사용을 중지하고 저장 경로를 확인하세요."
        }
    }
}

/// One private catalog per application. Originals stay in the SDK's validated
/// directory so all existing PDF and TXT inspection paths use the same bytes.
final class PersistentDocumentStore: Sendable {
    private struct Record: Codable {
        let version: Int
        let id: UUID
        let title: String
        let addedAt: Date
        let isText: Bool
        let digest: Data
        let chunkIDs: [UUID]
        let passages: Data

        var name: String { PersistentDocumentStore.filename(id, text: isText) }
    }

    static func filename(_ id: UUID, text: Bool) -> String {
        "adc-v1-" + id.uuidString + (text ? ".txt" : ".pdf")
    }

    // Pin only the record checksum, never the source text. A self-consistent
    // replacement record can still belong to another index generation.
    private let activeRecords = Mutex<[UUID: Data]>([:])
    private let root: URL
    private let descriptor: Int32
    private let originals: URL
    private let originalDescriptor: Int32
    private let indexDevice: dev_t
    private let indexInode: ino_t
    private let limit = 8_000_000
    var indexURL: URL { root.appendingPathComponent("search.sqlite") }

    // Unsandboxed Mac apps can share Application Support. Keep catalogs
    // separate even there. Command-line hosts must keep a stable binary path.
    static func directory(in parent: URL) throws -> URL {
        guard let identity = Bundle.main.bundleIdentifier ?? Bundle.main.executableURL?.standardizedFileURL.path,
              !identity.isEmpty else { throw AgentDocPersistenceError.unsafeStorage }
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        // SQLite NOFOLLOW rejects even Apple's /var and /tmp aliases.
        // Foundation can also enumerate receipts under their /private paths.
        // Use one catalog spelling without resolving links below the system prefix.
        let path = parent.path
        let base = path.hasPrefix("/var/") || path.hasPrefix("/tmp/")
            ? URL(fileURLWithPath: "/private" + path, isDirectory: true) : parent
        return base.appendingPathComponent("AgentDocCoreLibrary-" + key, isDirectory: true)
    }

    private static let sidecarSuffixes = ["-wal", "-shm", "-journal"]

    // A partial restore can leave committed data only in a sidecar.
    // Opening SQLite on a replacement empty file may discard that data.
    private static func prepareIndex(in fd: Int32) throws -> stat {
        var info = stat()
        let present = fstatat(fd, "search.sqlite", &info, AT_SYMLINK_NOFOLLOW) == 0
        guard present || errno == ENOENT else { throw AgentDocPersistenceError.unsafeStorage }
        if !present || info.st_size == 0 {
            var sidecar = stat()
            for suffix in sidecarSuffixes {
                guard fstatat(fd, "search.sqlite" + suffix, &sidecar, AT_SYMLINK_NOFOLLOW) != 0,
                      errno == ENOENT else { throw AgentDocPersistenceError.unsafeStorage }
            }
        }
        if !present {
            let created = openat(fd, "search.sqlite", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard created >= 0 else { throw AgentDocPersistenceError.unsafeStorage }
            defer { close(created) }
            guard fstat(created, &info) == 0 else { throw AgentDocPersistenceError.unsafeStorage }
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw AgentDocPersistenceError.unsafeStorage
        }
        return info
    }

    // Internal fault injection for replacement while the original is open.
    private let originalReadObserver: (@Sendable (URL) throws -> Void)?

    convenience init() throws { try self.init(originalReadObserver: nil) }

    init(originalReadObserver: (@Sendable (URL) throws -> Void)?) throws {
        self.originalReadObserver = originalReadObserver
        let fm = FileManager.default
        originals = try DocumentImportService.importedDocumentsDirectory()
        let parent = originals.deletingLastPathComponent()
        root = try Self.directory(in: parent)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AgentDocPersistenceError.unsafeStorage }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw AgentDocPersistenceError.alreadyOpen
        }
        let source = open(originals.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else {
            close(fd)
            throw AgentDocPersistenceError.unsafeStorage
        }
        let info: stat
        do { info = try Self.prepareIndex(in: fd) }
        catch {
            close(source)
            close(fd)
            throw error
        }
        indexDevice = info.st_dev
        indexInode = info.st_ino
        originalDescriptor = source
        descriptor = fd
    }

    deinit {
        close(originalDescriptor)
        close(descriptor)
    }

    private func validateRoot() throws {
        for (directory, fd) in [(root, descriptor), (originals, originalDescriptor)] {
            var actual = stat(), locked = stat()
            guard lstat(directory.path, &actual) == 0, fstat(fd, &locked) == 0,
                  actual.st_dev == locked.st_dev, actual.st_ino == locked.st_ino
            else { throw AgentDocPersistenceError.unsafeStorage }
        }
    }

    func validateIndex() throws {
        try validateRoot()
        var info = stat()
        guard lstat(indexURL.path, &info) == 0, info.st_dev == indexDevice,
              info.st_ino == indexInode, info.st_nlink == 1 else { throw AgentDocPersistenceError.unsafeStorage }
        // Sidecars can arrive after the directory was opened, including
        // while catalog validation runs before the first SQLite connection.
        let emptyMain = info.st_size == 0
        for suffix in Self.sidecarSuffixes {
            if lstat(indexURL.path + suffix, &info) != 0 {
                guard errno == ENOENT else { throw AgentDocPersistenceError.unsafeStorage }
            } else if emptyMain || info.st_mode & S_IFMT != S_IFREG || info.st_nlink != 1 {
                throw AgentDocPersistenceError.unsafeStorage
            }
        }
    }

    private func url(_ id: UUID, deleting: Bool = false) -> URL {
        root.appendingPathComponent(id.uuidString + (deleting ? ".deleting" : ".record"))
    }

    private func withValidatedFile<T>(_ url: URL, limit: Int,
                                      read: (FileHandle, Int, stat) throws -> T) throws -> T {
        let parent = url.deletingLastPathComponent().path == root.path ? descriptor : originalDescriptor
        let fd = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw AgentDocPersistenceError.unsafeStorage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size >= 0, info.st_size <= limit else { throw AgentDocPersistenceError.unsafeStorage }
        if parent == originalDescriptor { try originalReadObserver?(url) }
        let result = try read(handle, Int(info.st_size), info)
        // An open descriptor still reads the old edition after a rename.
        // Check the directory binding and the named file after consuming it.
        try validateRoot()
        guard matchesFile(parent: parent, name: url.lastPathComponent, info: info) else {
            throw parent == originalDescriptor ? AgentDocPersistenceError.originalMismatch : .damagedRecord
        }
        return result
    }

    private func matchesFile(parent: Int32, name: String, info: stat) -> Bool {
        var current = stat()
        return fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            current.st_dev == info.st_dev && current.st_ino == info.st_ino &&
            current.st_nlink == 1 && current.st_size == info.st_size &&
            current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec &&
            current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec &&
            current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec &&
            current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
    }

    private func bytes(_ url: URL, limit: Int) throws -> (data: Data, info: stat) {
        try withValidatedFile(url, limit: limit) { handle, count, info in
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count == count else { throw AgentDocPersistenceError.damagedRecord }
            return (data, info)
        }
    }

    private func original(_ name: String) throws -> Data {
        try originalSnapshot(name).data
    }

    private func originalSnapshot(_ name: String) throws -> (data: Data, info: stat) {
        try bytes(DocumentImportService.storedDocumentURL(named: name),
                  limit: name.hasSuffix(".txt") ? AgentDocLibraryLimits.maxTextBytes : AgentDocLibraryLimits.maxPDFBytes)
    }

    private func read(_ path: URL) throws -> (record: Record, checksum: Data, info: stat) {
        let (data, info) = try bytes(path, limit: limit)
        guard data.count > 32, data.prefix(32).elementsEqual(SHA256.hash(data: data.dropFirst(32))),
              let record = try? JSONDecoder().decode(Record.self, from: data.dropFirst(32)),
              record.version == 1, record.id.uuidString == path.deletingPathExtension().lastPathComponent,
              Set(record.chunkIDs).count == record.chunkIDs.count else { throw AgentDocPersistenceError.damagedRecord }
        return (record, Data(data.prefix(32)), info)
    }

    // Bind stable chunk IDs to the extracted bytes and physical locations.
    private func fingerprint(_ chunks: [DocumentChunk]) throws -> Data {
        try fingerprint(chunks.map { chunk in
            ImportedDocumentChunkPayload(pageNumber: chunk.pageNumber, ordinal: chunk.ordinal,
                title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText,
                sourceLineStart: chunk.sourceLineStart, sourceLineEnd: chunk.sourceLineEnd)
        })
    }

    private func fingerprint(_ rows: [ImportedDocumentChunkPayload]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var hash = SHA256()
        for payload in rows {
            try Task.checkCancellation()
            hash.update(data: try encoder.encode(payload))
        }
        return Data(hash.finalize())
    }

    private func intent(_ name: String) -> URL {
        root.appendingPathComponent(name + ".pending")
    }

    // Reserve ownership before the first copy. A filename alone never grants
    // removal authority, even if it resembles a previously generated UUID.
    func beginCopy(_ name: String, contents: Data) throws {
        try reserve(name, digest: Data(SHA256.hash(data: contents)))
    }

    // Hash inside the importer's security scope, before the destination
    // exists. Bound the read even if the selected PDF grows while importing.
    func beginPDFCopy(_ name: String, source: URL) throws {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        try reserve(name, digest: checksum(file, limit: AgentDocLibraryLimits.maxPDFBytes))
    }

    private func checksum(_ file: FileHandle, limit: Int, cancellable: Bool = true) throws -> Data {
        var hash = SHA256()
        var remaining = limit
        while let part = try file.read(upToCount: min(remaining + 1, 256 * 1024)), !part.isEmpty {
            if cancellable { try Task.checkCancellation() }
            guard part.count <= remaining else { throw DocumentImportError.fileTooLarge }
            remaining -= part.count
            hash.update(data: part)
        }
        return Data(hash.finalize())
    }

    // A replacement copy and its marker can agree with each other while
    // belonging to a different revision than the selected retry.
    private struct CopyIdentity: Sendable {
        let marker: Data?
        let contents: Data
    }
    private let activeCopies = Mutex<[String: CopyIdentity]>([:])

    private func copyChecksum(_ name: String, cancellable: Bool = true) throws -> Data {
        try fingerprint(name, cancellable: cancellable).digest
    }

    private func fingerprint(_ name: String, cancellable: Bool = true) throws -> VerifiedOriginal {
        let url = try DocumentImportService.storedDocumentURL(named: name)
        let limit = name.hasSuffix(".txt") ? AgentDocLibraryLimits.maxTextBytes : AgentDocLibraryLimits.maxPDFBytes
        return try withValidatedFile(url, limit: limit) { file, count, info in
            VerifiedOriginal(name: name, info: info, digest: try checksum(file, limit: count, cancellable: cancellable))
        }
    }

    private func reserve(_ name: String, digest: Data) throws {
        try validateRoot()
        let marker = Data([2]) + digest + Data(name.utf8)
        try marker.write(to: intent(name), options: .withoutOverwriting)
        activeCopies.withLock { $0[name] = CopyIdentity(marker: digest, contents: digest) }
    }

    func finishFailedCopyIfAbsent(_ name: String) {
        guard FileManager.default.fileExists(atPath: intent(name).path),
              let directory = try? DocumentImportService.importedDocumentsDirectory(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              !names.contains(name) else { return }
        finishCopy(name)
    }

    private func finishCopy(_ name: String) {
        guard (try? validateRoot()) != nil else { return }
        activeCopies.withLock { $0[name] = nil }
        _ = unlinkat(descriptor, intent(name).lastPathComponent, 0)
    }

    @discardableResult
    private func verifyIntent(_ name: String) throws -> Data? {
        let marker = try bytes(intent(name), limit: 128).data
        let filename = Data(name.utf8)
        if marker == filename { return nil } // Legacy interrupted import.
        guard marker.first == 2, marker.count == 33 + filename.count,
              marker.dropFirst(33) == filename else { throw AgentDocPersistenceError.damagedRecord }
        return Data(marker.dropFirst().prefix(32))
    }

    private func verifyCopy(_ name: String, digest: Data? = nil, cancellable: Bool = true) throws {
        let marker = try verifyIntent(name)
        guard let identity = activeCopies.withLock({ $0[name] }), marker == identity.marker,
              try (digest ?? copyChecksum(name, cancellable: cancellable)) == identity.contents else { throw AgentDocPersistenceError.originalMismatch }
        // A retry can spend the entire streaming read on an unpublished
        // copy. A different intent no longer authorizes its cleanup.
        if digest == nil, try verifyIntent(name) != marker {
            throw AgentDocPersistenceError.originalMismatch
        }
    }

    struct VerifiedOriginal: Sendable {
        fileprivate let name: String
        fileprivate let info: stat
        fileprivate let digest: Data
    }

    func stillCurrent(_ original: VerifiedOriginal) -> Bool {
        // A pending import can appear while a later source is being hashed.
        // Compare the small marker with the digest already computed for this query.
        do {
            try validateRoot()
            if try exists(intent(original.name)), let expected = try verifyIntent(original.name),
               expected != original.digest { return false }
        } catch { return false }
        return matchesFile(parent: originalDescriptor, name: original.name, info: original.info)
    }

    @discardableResult
    @concurrent func verifyCitation(_ document: UserDocument) async throws -> VerifiedOriginal {
        try Task.checkCancellation()
        let record = try currentRecord(document)
        let original = try verifyOriginal(name: record.name, digest: record.digest)
        try revalidateRecord(document)
        return original
    }

    private func verifyOriginal(name: String, digest: Data) throws -> VerifiedOriginal {
        let snapshot = try fingerprint(name)
        guard snapshot.digest == digest else { throw AgentDocPersistenceError.originalMismatch }
        return snapshot
    }

    private func exists(_ path: URL) throws -> Bool {
        var info = stat()
        if fstatat(descriptor, path.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw AgentDocPersistenceError.unsafeStorage }
        return false
    }

    private func currentRecord(_ document: UserDocument) throws -> Record {
        try validateRoot()
        let saved = url(document.id)
        let pending = url(document.id, deleting: true)
        let deleting = try exists(pending)
        guard try exists(saved) != deleting else { throw AgentDocPersistenceError.damagedRecord }
        let (record, checksum, _) = try read(deleting ? pending : saved)
        guard activeRecords.withLock({ $0[document.id] }) == checksum,
              record.name == document.storedFilename else { throw AgentDocPersistenceError.damagedRecord }
        if try exists(intent(record.name)), let expected = try verifyIntent(record.name),
           expected != record.digest { throw AgentDocPersistenceError.damagedRecord }
        return record
    }

    // A backup can introduce a conflicting intent while an unchanged
    // original is being read. Check the active receipt and intent again.
    private func revalidateRecord(_ document: UserDocument) throws {
        try Task.checkCancellation()
        _ = try currentRecord(document)
    }

    func verifiedOriginal(_ document: UserDocument, chunkID: UUID? = nil) throws -> Data {
        try verifiedSnapshot(document, chunkID: chunkID).data
    }

    func verifiedSnapshot(_ document: UserDocument, chunkID: UUID? = nil) throws -> (data: Data, original: VerifiedOriginal) {
        try Task.checkCancellation()
        let record = try currentRecord(document)
        if let chunkID, !record.chunkIDs.contains(chunkID) { throw AgentDocPersistenceError.damagedRecord }
        let (data, info) = try originalSnapshot(record.name)
        guard Data(SHA256.hash(data: data)) == record.digest else { throw AgentDocPersistenceError.originalMismatch }
        try revalidateRecord(document)
        return (data, VerifiedOriginal(name: record.name, info: info, digest: record.digest))
    }

    // Prepare extraction and encoding before taking the SQLite writer lock.
    struct PreparedRecord {
        fileprivate let id: UUID
        fileprivate let name: String
        fileprivate let digest: Data
        fileprivate let bytes: Data
    }

    func prepare(_ document: UserDocument, chunks: [DocumentChunk]) throws -> PreparedRecord {
        try validateRoot()
        let data = try original(document.storedFilename)
        let digest = Data(SHA256.hash(data: data))
        try verifyCopy(document.storedFilename, digest: digest)
        let record = Record(version: 1, id: document.id, title: document.title, addedAt: document.addedAt,
                            isText: document.isPlainText, digest: digest,
                            chunkIDs: chunks.map(\.id), passages: try fingerprint(chunks))
        let rows = try record.isText ? PlainTextImportAdapter.chunks(data)
            : DocumentImportService.reprocessStoredPDF(bytes: data, storedFilename: record.name, title: record.title).chunks
        guard record.name == document.storedFilename, try fingerprint(rows) == record.passages
        else { throw AgentDocPersistenceError.originalMismatch }
        let body = try JSONEncoder().encode(record)
        guard body.count + 32 <= limit else { throw AgentDocPersistenceError.damagedRecord }
        try Task.checkCancellation()
        return PreparedRecord(id: document.id, name: record.name, digest: digest,
                              bytes: Data(SHA256.hash(data: body)) + body)
    }

    // New imports always have a fresh ID. Neither an existing record nor a
    // pending deletion is an authorized destination, including broken links.
    private func checkDestination(_ id: UUID) throws {
        for deleting in [false, true] {
            if try exists(url(id, deleting: deleting)) { throw CocoaError(.fileWriteFileExists) }
        }
    }

    func validateForIndex(_ record: PreparedRecord) throws {
        try validateIndex()
        try checkDestination(record.id)
        try verifyCopy(record.name, digest: record.digest)
        guard Data(SHA256.hash(data: try original(record.name))) == record.digest
        else { throw AgentDocPersistenceError.originalMismatch }
    }

    func publish(_ record: PreparedRecord) throws {
        try validateIndex()
        try checkDestination(record.id)
        try record.bytes.write(to: url(record.id), options: .atomic)
        activeRecords.withLock { $0[record.id] = Data(record.bytes.prefix(32)) }
        finishCopy(record.name)
    }

    func discardIncompleteCopy(_ name: String) throws {
        try validateRoot()
        // Cancellation may have initiated rollback. Finish this bounded read
        // before unlinking, still requiring both marker and content identity.
        try verifyCopy(name, cancellable: false)
        guard unlinkat(originalDescriptor, name, 0) == 0 else { throw DocumentImportError.inaccessibleFile }
        finishCopy(name)
    }

    // A crash during deletion leaves either an intact original (restore)
    // or a tombstone without its original (finish metadata cleanup).
    func delete(_ document: UserDocument) throws {
        try validateRoot()
        let id = document.id
        let fm = FileManager.default
        let pending = url(id, deleting: true)
        let path = try exists(pending) ? pending : url(id)
        if try exists(path) {
            let record = try currentRecord(document)
            let original = try verifyOriginal(name: record.name, digest: record.digest)
            // A conflicting recovery marker can arrive during the checksum.
            // Leave both the receipt and the original intact on conflict.
            try revalidateRecord(document)
            if path != pending { try fm.moveItem(at: path, to: pending) }
            guard stillCurrent(original) else { throw AgentDocPersistenceError.originalMismatch }
        } else {
            guard activeRecords.withLock({ $0[id] == nil }) else { throw AgentDocPersistenceError.damagedRecord }
            try verifyCopy(document.storedFilename)
            guard !document.hasSearchableText, document.processingStateRaw == DocumentProcessingState.reviewNeeded.rawValue
            else { throw AgentDocPersistenceError.damagedRecord }
        }
        try validateRoot()
        guard unlinkat(originalDescriptor, document.storedFilename, 0) == 0 else {
            throw DocumentImportError.inaccessibleFile
        }
        activeRecords.withLock { $0[id] = nil }
        finishCopy(document.storedFilename)
        // Past the commit point a metadata cleanup failure cannot restore bytes.
        _ = unlinkat(descriptor, pending.lastPathComponent, 0)
    }

    private static func catalogNames(_ entries: [URL]) -> Set<String> {
        Set(entries.filter { ["record", "deleting", "pending"].contains($0.pathExtension) }.map(\.lastPathComponent))
    }

    // An access failure is not proof of absence. Only skip the retry when
    // the reserved copy is known to be gone from the pinned directory.
    func incompletePDF(id: UUID) -> UserDocument? {
        let name = Self.filename(id, text: false)
        var info = stat()
        if fstatat(originalDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return nil }
        return Self.interruptedDocument(id: id, name: name)
    }

    private static func interruptedDocument(id: UUID, name: String) -> UserDocument {
        UserDocument(id: id, title: "Interrupted import", categoryRaw: AgentDocDocumentCategory.other.rawValue,
            pageCount: 0, sourceFormat: name.hasSuffix(".txt") ? "TXT" : "PDF",
            processingStateRaw: DocumentProcessingState.reviewNeeded.rawValue, storedFilename: name, hasSearchableText: false)
    }

    func restore(into library: InMemoryDocumentLibrary) async throws -> [UserDocument] {
        try validateRoot()
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for entry in entries {
            guard try fm.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType == .typeRegular
            else { throw AgentDocPersistenceError.unsafeStorage }
        }
        let originals = try DocumentImportService.importedDocumentsDirectory()
        let originalNames = Set(try fm.contentsOfDirectory(atPath: originals.path))
        var records = [UUID: (name: String, digest: Data)]()
        var checksums: [UUID: Data] = [:]
        var chunkIDs = Set<UUID>()
        // Validate the entire catalog before replacing index rows or consuming
        // recovery markers. Directory enumeration order is not a commit order.
        var completedDeletes: [(URL, String, Data)] = []
        var completedCopies: [(name: String, digest: Data?)] = []
        var copies: [String: CopyIdentity] = [:]
        var live: [(path: URL, checksum: Data, name: String, digest: Data)] = []
        var intents: [(name: String, digest: Data?)] = []
        var pendingIDs = Set<UUID>()
        var restored: [(UserDocument, [DocumentChunk])] = []
        for path in entries where ["record", "deleting"].contains(path.pathExtension) {
            try Task.checkCancellation()
            let (record, checksum, _) = try read(path)
            guard records[record.id] == nil else { throw AgentDocPersistenceError.damagedRecord }
            records[record.id] = (record.name, record.digest)
            if path.pathExtension == "deleting", !originalNames.contains(record.name) {
                completedDeletes.append((path, record.name, checksum))
                continue
            }
            guard originalNames.contains(record.name) else { throw AgentDocPersistenceError.originalMismatch }
            let data = try original(record.name)
            guard Data(SHA256.hash(data: data)) == record.digest else { throw AgentDocPersistenceError.originalMismatch }
            let pdf = record.isText ? nil : try DocumentImportService.reprocessStoredPDF(bytes: data, storedFilename: record.name, title: record.title)
            let rows = try pdf?.chunks ?? PlainTextImportAdapter.chunks(data)
            guard rows.count == record.chunkIDs.count, chunkIDs.isDisjoint(with: record.chunkIDs)
            else { throw AgentDocPersistenceError.damagedRecord }
            chunkIDs.formUnion(record.chunkIDs)
            let document = UserDocument(id: record.id, title: record.title,
                categoryRaw: (pdf?.category ?? .inferred(from: record.title)).rawValue,
                pageCount: pdf?.pageCount ?? 0, sourceFormat: record.isText ? "TXT" : "PDF",
                processingStateRaw: (pdf?.processingState ?? .ready).rawValue, addedAt: record.addedAt,
                note: pdf?.note, storedFilename: record.name, hasSearchableText: pdf?.hasSearchableText ?? !rows.isEmpty)
            let chunks = zip(record.chunkIDs, rows).map { id, row in
                DocumentChunk(id: id, documentID: record.id, documentTitle: record.title, pageNumber: row.pageNumber,
                    ordinal: row.ordinal, title: row.title, body: row.body, normalizedText: row.normalizedText,
                    sourceLineStart: row.sourceLineStart, sourceLineEnd: row.sourceLineEnd, createdAt: record.addedAt)
            }
            guard try fingerprint(rows) == record.passages else { throw AgentDocPersistenceError.originalMismatch }
            live.append((path, checksum, record.name, record.digest))
            checksums[document.id] = checksum
            restored.append((document, chunks))
        }
        // A process can die between creating a private copy and committing
        // its record. Never infer searchable content from a filename.
        let retries: [UserDocument] = try entries.filter { $0.pathExtension == "pending" }.compactMap { path in
            try Task.checkCancellation()
            let name = path.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("adc-v1-"), let id = UUID(uuidString: String(name.dropFirst(7).dropLast(4))),
                  name == Self.filename(id, text: name.hasSuffix(".txt")) else { throw AgentDocPersistenceError.damagedRecord }
            guard pendingIDs.insert(id).inserted else { throw AgentDocPersistenceError.damagedRecord }
            let digest = try verifyIntent(name)
            intents.append((name, digest))
            // A crash after publication can leave a matching intent. A mixed
            // backup can also pair the same ID with a different revision.
            if let record = records[id] {
                guard record.name == name, digest == nil || digest == record.digest
                else { throw AgentDocPersistenceError.damagedRecord }
            }
            if records[id] != nil || !originalNames.contains(name) {
                completedCopies.append((name, digest))
                return nil
            }
            // Legacy markers lack an import digest. Bind the bytes seen on open.
            copies[name] = CopyIdentity(marker: digest, contents: try digest ?? copyChecksum(name))
            return Self.interruptedDocument(id: id, name: name)
        }

        try Task.checkCancellation()
        try validateIndex()
        // Extraction and rebuilding can span many files. Check the same
        // catalog generation while the FTS transaction can still roll back.
        let catalog = Self.catalogNames(entries)
        try await library.restoreValidated(restored) { [self, live, intents, completedDeletes] in
            let fm = FileManager.default
            try validateIndex()
            var checked: [(original: VerifiedOriginal, receipt: String, info: stat)] = []
            checked.reserveCapacity(live.count)
            for entry in live {
                try Task.checkCancellation()
                let original = try verifyOriginal(name: entry.name, digest: entry.digest)
                let receipt = try read(entry.path)
                guard receipt.checksum == entry.checksum else { throw AgentDocPersistenceError.damagedRecord }
                checked.append((original, entry.path.lastPathComponent, receipt.info))
            }
            let current = Set(try fm.contentsOfDirectory(atPath: originals.path))
            for (path, name, checksum) in completedDeletes {
                guard !current.contains(name), try read(path).checksum == checksum else {
                    throw AgentDocPersistenceError.damagedRecord
                }
            }
            for (name, digest) in intents {
                guard originalNames.contains(name) == current.contains(name),
                      try verifyIntent(name) == digest else { throw AgentDocPersistenceError.damagedRecord }
            }
            let paths = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            guard Self.catalogNames(paths) == catalog else { throw AgentDocPersistenceError.damagedRecord }
            try validateIndex()
            // A removal can leave its .deleting marker behind, and a
            // same-name replacement leaves the directory listing unchanged.
            // Preserve the receipt binding too: identical bytes can belong
            // to different documents with distinct citation IDs.
            for (original, receipt, info) in checked {
                try Task.checkCancellation()
                guard matchesFile(parent: descriptor, name: receipt, info: info) else {
                    throw AgentDocPersistenceError.damagedRecord
                }
                guard matchesFile(parent: originalDescriptor, name: original.name, info: original.info) else {
                    throw AgentDocPersistenceError.originalMismatch
                }
            }
        }
        activeRecords.withLock { $0 = checksums }
        activeCopies.withLock { $0 = copies }

        // Recheck cleanup targets after suspension. A failed rebuild should
        // leave the recovery markers available for the next open.
        guard !completedDeletes.isEmpty || !completedCopies.isEmpty else { return retries }
        try validateRoot()
        let currentNames = Set(try fm.contentsOfDirectory(atPath: originals.path))
        for (path, name, checksum) in completedDeletes {
            guard try read(path).checksum == checksum,
                  !currentNames.contains(name),
                  unlinkat(descriptor, path.lastPathComponent, 0) == 0
            else { throw AgentDocPersistenceError.unsafeStorage }
        }
        for (name, digest) in completedCopies {
            guard currentNames.contains(name) == originalNames.contains(name),
                  try verifyIntent(name) == digest else { throw AgentDocPersistenceError.unsafeStorage }
            finishCopy(name)
        }
        return retries
    }
}
