import Foundation
import FoundationModels
import LaunchBoardCore

// The Apple Intelligence (Foundation Models) side of the setup assistant. Everything the model sees comes from `SetupBatchRequest` in
// LaunchBoardCore; this file turns that request into guided generation and the answer back into drafts. On-device only: the framework runs the
// system model locally and this app makes no network call for it. The model has no tools and no way to reach a list: it answers with text.

@Generable(description: "launchd 서비스 묶음에 대한 설명과 제안")
struct GeneratedSetupBatch {
    @Guide(description: "목록의 서비스마다 하나씩, 목록 순서대로", .maximumCount(10))
    var items: [GeneratedSetupItem]
}

@Generable(description: "launchd 서비스 한 개에 대한 설명과 제안")
struct GeneratedSetupItem {
    @Guide(description: "목록 맨 앞의 번호 코드 하나. 예: C1")
    var serviceID: String
    @Guide(description: "이 서비스가 무엇으로 보이는지 한 문장, 존댓말, 40자 안팎. 목록의 사실만 근거로 쓰고 모르면 '하는 일은 알 수 없습니다'라고 쓴다.")
    var explanation: String
    @Guide(description: "mine: 사용자가 직접 올린 것으로 보임. appHelper: 설치한 앱이 등록한 도우미로 보임. unsure: 사실만으로는 알 수 없음.")
    var suggestion: GeneratedSetupSuggestion
    @Guide(description: "제안의 근거를 20자 안팎의 짧은 구절로. 목록에 적힌 사실만 쓴다.")
    var reason: String
}

@Generable
enum GeneratedSetupSuggestion {
    case mine, appHelper, unsure
}

struct SystemSetupAssistantModel: SetupAssistantModel {
    /// Low temperature: the answer restates given facts, so variety only adds room for invention. The output limit is the budget's.
    static let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: SetupBudget.outputTokens)

    func availability() -> ExplainAvailability { SystemExplainModel().availability() }

    static func suggestion(_ value: GeneratedSetupSuggestion) -> SetupSuggestion {
        switch value {
        case .mine: .mine
        case .appHelper: .appHelper
        case .unsure: .unsure
        }
    }

    static func drafts(from batch: GeneratedSetupBatch) -> [SetupSuggestionDraft] {
        batch.items.map { SetupSuggestionDraft(serviceID: $0.serviceID, explanation: $0.explanation, suggestion: suggestion($0.suggestion), reason: $0.reason) }
    }

    /// Whether the whole request (the instructions, the list, the schema of the answer and the longest answer) fits the window, checked before
    /// anything is generated. Where the system can count tokens (macOS 26.4 and later) it counts; where it cannot, or the count fails, the
    /// conservative bound of `SetupBudget` (a token for every UTF-8 byte of the list) decides. A request that does not fit throws
    /// `ExplainFailure.contextTooLong`, which makes the controller ask for the batch in two halves instead.
    static func fitsWindow(_ request: SetupBatchRequest) async -> Bool {
        if #available(macOS 26.4, *) {
            let model = SystemLanguageModel.default
            if let instructions = try? await model.tokenCount(for: Instructions(request.instructions)),
               let prompt = try? await model.tokenCount(for: request.prompt),
               let schema = try? await model.tokenCount(for: GeneratedSetupBatch.generationSchema) {
                return SetupBudget.fits(instructions: instructions, prompt: prompt, schema: schema, window: model.contextSize)
            }
        }
        return SetupBudget.conservativelyFits(request)
    }

    /// One fresh session per batch, so no earlier batch's services ride along in the transcript. The session is returned for a check that
    /// counts the tokens of what was said; the app only uses the content.
    func generate(for request: SetupBatchRequest) async throws -> (content: GeneratedSetupBatch, session: LanguageModelSession) {
        guard await Self.fitsWindow(request) else { throw ExplainFailure.contextTooLong }
        let session = LanguageModelSession(instructions: request.instructions)
        let response = try await session.respond(to: request.prompt, generating: GeneratedSetupBatch.self, options: Self.options)
        return (response.content, session)
    }

    func suggestions(for request: SetupBatchRequest) async throws -> [SetupSuggestionDraft] {
        do {
            let generated = try await generate(for: request)
            try Task.checkCancellation()
            return Self.drafts(from: generated.content)
        } catch {
            throw SystemExplainModel.failure(from: error)
        }
    }
}
