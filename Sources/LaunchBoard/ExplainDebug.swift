import Foundation
import LaunchBoardCore

#if DEBUG
/// Verification-only: `--demo --ui-test-explain off|preparing|unsupported|language|unavailable` makes the board behave as if the system
/// model were in that state, so each unavailable look can be checked on a Mac where Apple Intelligence is on.
/// Without the option the real system model is used. Like the other `--ui-test-*` options it needs `--demo`, and it changes nothing on disk
/// and nothing in the system settings.
enum ExplainDebug {
    static func model() -> (any ExplainModel)? {
        let states: [String: ExplainAvailability] = ["off": .appleIntelligenceOff, "preparing": .preparing, "unsupported": .deviceUnsupported,
                                                     "language": .languageUnsupported, "unavailable": .unavailable]
        guard let raw = UITestOptions.value("--ui-test-explain"), let state = states[raw] else { return nil }
        return FixedAvailabilityModel(state: state)
    }
}

/// Reports one availability and refuses to generate, as the real model would in that state.
struct FixedAvailabilityModel: ExplainModel {
    let state: ExplainAvailability
    func availability() -> ExplainAvailability { state }
    func explanation(for request: ExplainRequest) -> AsyncThrowingStream<ServiceExplanationDraft, Error> {
        AsyncThrowingStream { $0.finish(throwing: ExplainFailure.unavailable(state)) }
    }
    func attentionSummary(for request: ExplainRequest) -> AsyncThrowingStream<AttentionSummaryDraft, Error> {
        AsyncThrowingStream { $0.finish(throwing: ExplainFailure.unavailable(state)) }
    }
}
#endif
