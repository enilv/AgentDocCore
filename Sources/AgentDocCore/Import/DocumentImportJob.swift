import Foundation

nonisolated struct ImportErrorNotice: Sendable {
    let message: String
    let jobID: UUID?

    func removing(jobID removedID: UUID) -> ImportErrorNotice? {
        jobID == removedID ? nil : self
    }
}

nonisolated enum ImportPhase: String, Codable, Sendable {
    case copying, extracting, paused, publishing, indexing, completed, reviewNeeded, failed

    var isFinished: Bool { self == .completed || self == .reviewNeeded }
    var label: String {
        switch self {
        case .copying: "문서를 보관하고 있어요"
        case .extracting: "검색을 준비하고 있어요"
        case .paused: "준비를 잠시 멈췄어요"
        case .publishing, .indexing: "검색 준비를 마무리하고 있어요"
        case .completed: "질문할 준비가 됐어요"
        case .reviewNeeded: "텍스트 확인이 필요해요"
        case .failed: "문서 준비를 확인해 주세요"
        }
    }
}

nonisolated struct DocumentImportJob: Codable, Identifiable, Sendable {
    let id: UUID
    let documentID: UUID
    // Mutable so resume can display-normalize a title checkpointed
    // before that rule existed, instead of republishing it raw.
    var title: String
    let storedFilename: String
    let replacesDocument: Bool
    var sourceHash: String = ""
    var phase: ImportPhase = .copying
    var pageCount: Int = 0
    var processedPages: Int = 0
    var textPages: Int = 0
    var chunkCount: Int = 0
    var errorCode: ImportFailure?
    var updatedAt: Date = .now
    var pipelineVersion: Int = 1
    var publicationStarted: Bool = false
    var publicationCommitted: Bool = false
    var sourceCopied: Bool = false
    var indexedTextBytes: Int = 0

    var isPlainText: Bool { storedFilename.hasSuffix(".txt") }

    var fraction: Double {
        if isPlainText {
            switch phase {
            case .completed, .reviewNeeded: return 1
            case .indexing: return 0.9
            case .publishing: return 0.75
            default: return chunkCount > 0 ? 0.5 : 0
            }
        }
        guard pageCount > 0 else { return 0 }
        return min(1, Double(processedPages) / Double(pageCount))
    }

    var canResume: Bool {
        guard sourceCopied, !phase.isFinished else { return false }
        switch errorCode {
        case nil, .interrupted, .thermal, .storage, .insufficientSpace, .duplicate: return true
        default: return false
        }
    }
}

nonisolated enum ImportFailure: String, Codable, Error, LocalizedError, Sendable {
    case busy, unsupported, locked, empty, insufficientSpace, oversized, sourceChanged
    case missingSource, damagedCheckpoint, storage, duplicate, interrupted, thermal, contentLimit
    case invalidTextEncoding, invalidTextContent

    var errorDescription: String? {
        switch self {
        case .busy: "진행 중인 문서 준비가 끝난 후 다시 시도해 주세요."
        case .unsupported: "열 수 있는 PDF 또는 UTF-8 TXT 파일을 선택해 주세요."
        case .locked: "암호를 해제한 PDF로 다시 가져와 주세요."
        case .empty: "문서가 비어 있습니다. 원본을 확인해 주세요."
        case .insufficientSpace: "기기 저장 공간이 부족합니다. 공간을 확보한 뒤 다시 시도해 주세요."
        case .oversized: "PDF는 200MB·5,000페이지, TXT는 UTF-8 16MB 이내로 나눠서 추가해 주세요."
        case .contentLimit: "텍스트가 너무 많거나 한 페이지 또는 한 줄이 너무 깁니다. 문서를 나눠서 추가해 주세요."
        case .sourceChanged: "보관된 원본이 달라졌습니다. 문서를 다시 가져와 주세요."
        case .missingSource: "보관할 원본을 찾지 못했습니다. 문서를 다시 선택해 주세요."
        case .damagedCheckpoint: "저장된 작업을 읽지 못했습니다. 이 작업을 제거한 뒤 다시 가져와 주세요."
        case .storage: "작업을 저장하지 못했습니다. 저장 공간을 확인한 뒤 다시 시도해 주세요."
        case .duplicate: "이미 보관함에 있는 문서입니다. 기존 문서를 이용해 주세요."
        case .interrupted: "진행 상황을 보관했습니다. 이어서 준비할 수 있어요."
        case .thermal: "기기가 뜨거워 준비를 멈췄어요. 식은 뒤 이어서 준비해 주세요."
        case .invalidTextEncoding: "TXT 파일을 UTF-8 형식으로 저장한 뒤 다시 가져와 주세요."
        case .invalidTextContent: "TXT에 지원하지 않는 NUL 문자가 있습니다. 해당 문자를 제거한 뒤 다시 가져와 주세요."
        }
    }
}

nonisolated struct ImportPageCheckpoint: Codable, Sendable {
    let pageNumber: Int
    let hasText: Bool
    let chunks: [ImportedDocumentChunkPayload]
}

nonisolated struct ImportDeletion: Codable, Sendable {
    let documentID: UUID
    let storedFilename: String
}

nonisolated enum ImportEventCode: String, Codable, Sendable {
    case started, progress, stopped, completed
}

nonisolated struct ImportDiagnosticEvent: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let event: ImportEventCode
    let phase: ImportPhase
    let processedPages: Int
    let totalPages: Int
    let chunkCount: Int
    let durationMilliseconds: Int
    let failure: ImportFailure?
}
