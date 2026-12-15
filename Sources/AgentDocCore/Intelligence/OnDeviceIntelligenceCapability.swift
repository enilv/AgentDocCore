import Foundation

/// Reports which intelligence backend can run in this build.
///
/// The rule-based backend is always available. The Foundation Models
/// backend additionally requires the framework at build time and Apple
/// Intelligence availability at runtime, checked per use through
/// `IntelligenceBackend.isAvailable`.
enum OnDeviceIntelligenceCapability {
    nonisolated static var rewriteProviderLabel: String {
        #if canImport(FoundationModels)
        "Local rules · Foundation Models available"
        #else
        "Local rules"
        #endif
    }

    nonisolated static var capabilitySummary: String {
        #if canImport(FoundationModels)
        "로컬 규칙 기반 재작성과 근거 판정을 기본으로 사용하고, Apple Intelligence가 사용 가능하면 Foundation Models가 확정된 답변 요약을 다듬습니다."
        #else
        "현재 빌드 환경에서는 Foundation Models 프레임워크를 감지하지 못했습니다. 로컬 규칙 기반 경로를 사용합니다."
        #endif
    }
}
