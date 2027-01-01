import Foundation

/// Small groups of equivalent labels shared by admission and rephrasing.
nonisolated enum EvidenceVocabulary {
    // Require the price qualifier to modify the repair itself. A repair
    // mentioned in the background of a warranty expiry question is unrelated.
    static let freeRepair = #"(?:공짜|무료|무상)(?:으로|로)?\s*수리|수리(?:할\s*때|받으면|는|가|도)?\s*(?:공짜|무료|무상)"#

    // Keep the service purpose when a user alternates between 비, 비용 and 요금.
    static let serviceFees = ["출장", "배송", "설치", "수리", "점검", "방문", "배달", "운송", "철거", "교체"].map { purpose in
        [purpose + "비", purpose + " 비용", purpose + " 요금", purpose + "요금"]
    }

    static let feeNames = serviceFees + [
        ["응시료", "응시 수수료", "exam fee", "examination fee"],
        ["수업료", "수강료"], ["재료값", "재료비", "재료 값"], ["연체료", "연체 요금"],
        ["청소비", "청소 요금", "청소료"], ["주차비", "주차 요금", "주차요금", "주차료"]
    ]

    // A matching number alone cannot tell a fee from a deposit or a
    // deadline for one action from a deadline for another.
    private static let labels = feeNames + [
        ["무상", "무료", "공짜"], ["유상", "유료"], ["수리"],
        ["보증금", "deposit"], ["보증", "warranty"], ["연장", "renewal"],
        ["신청"], ["취소", "cancel"], ["변경"], ["환불", "refund"], ["대출"]
    ]

    static func concepts(in statement: String) -> [Int] {
        let text = statement.lowercased().replacingOccurrences(of: "보증금", with: "deposit")
        return labels.indices.filter { index in labels[index].contains { text.contains($0) } }
    }
}
