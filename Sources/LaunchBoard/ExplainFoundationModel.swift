import Foundation
import FoundationModels
import LaunchBoardCore

// The Apple Intelligence (Foundation Models) side of "이 서비스 설명". Everything the model sees comes from `ExplainRequest`
// in LaunchBoardCore; this file only turns that request into guided generation and the answer back into drafts.
// On-device only: the framework runs the system model locally and this app makes no network call for it.

@Generable(description: "launchd 서비스 한 개에 대한 쉬운 설명")
struct GeneratedServiceExplanation {
    @Guide(description: "이 서비스가 무엇인지 1~2문장, 존댓말. 이름·출처·설치한 앱 같은 사실만 근거로 쓰고, 하는 일을 모르면 '하는 일은 알 수 없습니다'라고 쓴다.")
    var identity: String
    @Guide(description: "현재 실행 상태와 최근 종료가 무엇을 뜻하는지 1문장, 존댓말. 이유나 의도는 추정하지 않는다.")
    var stateMeaning: String
    @Guide(description: "끄거나 지울 때의 일반적인 주의 1문장, 존댓말. '~할 수 있습니다'로 쓰고 단정하지 않는다.")
    var caution: String
    @Guide(description: "사실만으로는 알 수 없는 점을 짧은 명사구로 최대 3개. 예: '종료 이유', '하는 일'. 문장으로 쓰지 않는다.", .maximumCount(3))
    var unknowns: [String]
    @Guide(description: "설명이 주어진 사실에 얼마나 근거했는지")
    var confidence: GeneratedConfidence
}

@Generable
enum GeneratedConfidence {
    case low, medium, high
}

@Generable(description: "주의가 필요한 launchd 서비스 목록의 요약")
struct GeneratedAttentionSummary {
    @Guide(description: "전체 상황 요약 3문장 이내, 존댓말. 숫자·개수·서비스 이름·번호 코드는 쓰지 않고 묶음의 뜻만 쓴다.")
    var overview: String
    @Guide(description: "먼저 볼 서비스. 목록의 번호 코드(S1, S2 …)로 최대 3개.", .maximumCount(3))
    var priorities: [GeneratedPriority]
}

@Generable(description: "먼저 볼 서비스 하나")
struct GeneratedPriority {
    @Guide(description: "목록 맨 앞의 번호 코드 하나. 예: S1")
    var code: String
    @Guide(description: "먼저 봐야 하는 이유 한 문장, 존댓말. 목록에 적힌 사실만 쓴다.")
    var reason: String
}

struct SystemExplainModel: ExplainModel {
    /// Output is Korean; the board's own text is Korean only, so the language follows the app, not the system locale.
    static let outputLocale = Locale(identifier: "ko_KR")

    func availability() -> ExplainAvailability {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return model.supportsLocale(Self.outputLocale) ? .available : .languageUnsupported
        case let .unavailable(reason):
            switch reason {
            case .appleIntelligenceNotEnabled: return .appleIntelligenceOff
            case .modelNotReady: return .preparing
            case .deviceNotEligible: return .deviceUnsupported
            @unknown default: return .unavailable
            }
        @unknown default:
            return .unavailable
        }
    }

    func explanation(for request: ExplainRequest) -> AsyncThrowingStream<ServiceExplanationDraft, Error> {
        stream(request, generating: GeneratedServiceExplanation.self) { partial in
            ServiceExplanationDraft(identity: partial.identity, stateMeaning: partial.stateMeaning, caution: partial.caution, unknowns: partial.unknowns ?? [],
                                    confidence: partial.confidence.map(Self.confidence))
        }
    }

    func attentionSummary(for request: ExplainRequest) -> AsyncThrowingStream<AttentionSummaryDraft, Error> {
        stream(request, generating: GeneratedAttentionSummary.self) { partial in
            AttentionSummaryDraft(overview: partial.overview, priorities: (partial.priorities ?? []).map { AttentionPriorityDraft(code: $0.code, reason: $0.reason) })
        }
    }

    static func confidence(_ value: GeneratedConfidence) -> ExplainConfidence {
        switch value {
        case .low: .low
        case .medium: .medium
        case .high: .high
        }
    }

    /// One fresh session per request, so no earlier service's facts ride along in the transcript and requests never collide.
    private func stream<Content: Generable, Draft: Sendable>(_ request: ExplainRequest, generating type: Content.Type,
                                                             draft: @escaping @Sendable (Content.PartiallyGenerated) -> Draft) -> AsyncThrowingStream<Draft, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let session = LanguageModelSession(instructions: request.instructions)
                    // Low temperature: the answer restates given facts, so variety only adds room for invention.
                    let responses = session.streamResponse(to: request.prompt, generating: type, options: GenerationOptions(temperature: 0.2))
                    for try await snapshot in responses {
                        try Task.checkCancellation()
                        continuation.yield(draft(snapshot.content))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.failure(from: error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Maps framework errors to `ExplainFailure`. macOS 27 introduced `LanguageModelError` and deprecated `GenerationError`;
    /// both are handled because the minimum is macOS 26 and the thrown type depends on the system the app runs on.
    static func failure(from error: Error) -> Error {
        if error is CancellationError { return error }
        if let failure = error as? ExplainFailure { return failure }
        if #available(macOS 27.0, *), let modelError = error as? LanguageModelError {
            switch modelError {
            case .contextSizeExceeded: return ExplainFailure.contextTooLong
            case .rateLimited: return ExplainFailure.rateLimited
            case .guardrailViolation, .refusal: return ExplainFailure.refused
            case .unsupportedLanguageOrLocale: return ExplainFailure.unsupportedLanguage
            case .timeout: return ExplainFailure.timedOut
            default: return ExplainFailure.other
            }
        }
        if let generation = error as? LanguageModelSession.GenerationError {
            switch generation {
            case .exceededContextWindowSize: return ExplainFailure.contextTooLong
            case .guardrailViolation, .refusal: return ExplainFailure.refused
            case .unsupportedLanguageOrLocale: return ExplainFailure.unsupportedLanguage
            case .rateLimited: return ExplainFailure.rateLimited
            case .decodingFailure: return ExplainFailure.decoding
            case .assetsUnavailable: return ExplainFailure.unavailable(.preparing)
            default: return ExplainFailure.other
            }
        }
        return ExplainFailure.other
    }
}
