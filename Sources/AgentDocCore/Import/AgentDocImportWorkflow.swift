import Foundation

struct AgentDocImportWorkflow: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let icon: String
    let isActive: Bool

    static func preparing(fileName: String) -> AgentDocImportWorkflow {
        AgentDocImportWorkflow(
            title: "PDF 접근 준비",
            message: "\(fileName)을(를) 앱 내부 저장소로 가져올 준비를 합니다.",
            icon: "folder.badge.plus",
            isActive: true
        )
    }

    static func analyzing(fileName: String) -> AgentDocImportWorkflow {
        AgentDocImportWorkflow(
            title: "문서 구조화 중",
            message: "\(fileName)의 텍스트 레이어를 확인하고 검색 청크를 만들고 있습니다. 큰 PDF는 시간이 걸릴 수 있습니다.",
            icon: "doc.text.magnifyingglass",
            isActive: true
        )
    }

    static func indexing(title: String) -> AgentDocImportWorkflow {
        AgentDocImportWorkflow(
            title: "검색 색인 동기화",
            message: "\(title)의 청크를 SQLite FTS 검색 색인에 반영하고 있습니다.",
            icon: "internaldrive",
            isActive: true
        )
    }

    static func completed(title: String, chunkCount: Int) -> AgentDocImportWorkflow {
        AgentDocImportWorkflow(
            title: "가져오기 완료",
            message: "\(title)을(를) 보관했고 \(chunkCount)개 청크를 기준으로 검색 상태를 점검했습니다.",
            icon: "checkmark.seal.fill",
            isActive: false
        )
    }

    static func failed(message: String) -> AgentDocImportWorkflow {
        AgentDocImportWorkflow(
            title: "가져오기 확인 필요",
            message: message,
            icon: "exclamationmark.triangle.fill",
            isActive: false
        )
    }
}
