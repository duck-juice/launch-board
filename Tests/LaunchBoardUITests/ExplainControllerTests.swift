import XCTest
@testable import LaunchBoard
import LaunchBoardCore

/// A model that answers when the test says so, so loading, streaming, cancelling and failing can be observed step by step.
/// No Apple Intelligence call is made anywhere in this file.
final class ScriptedExplainModel: ExplainModel, @unchecked Sendable {
    private let lock = NSLock()
    private var _availability: ExplainAvailability
    private(set) var serviceRequests: [ExplainRequest] = []
    private(set) var attentionRequests: [ExplainRequest] = []
    private(set) var terminations = 0
    private var serviceContinuations: [AsyncThrowingStream<ServiceExplanationDraft, Error>.Continuation] = []
    private var attentionContinuations: [AsyncThrowingStream<AttentionSummaryDraft, Error>.Continuation] = []

    init(_ availability: ExplainAvailability = .available) { _availability = availability }
    var state: ExplainAvailability {
        get { lock.withLock { _availability } }
        set { lock.withLock { _availability = newValue } }
    }
    func availability() -> ExplainAvailability { state }
    func explanation(for request: ExplainRequest) -> AsyncThrowingStream<ServiceExplanationDraft, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { serviceRequests.append(request); serviceContinuations.append(continuation) }
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { self?.lock.withLock { self?.terminations += 1 } } }
        }
    }
    func attentionSummary(for request: ExplainRequest) -> AsyncThrowingStream<AttentionSummaryDraft, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { attentionRequests.append(request); attentionContinuations.append(continuation) }
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { self?.lock.withLock { self?.terminations += 1 } } }
        }
    }
    var serviceCount: Int { lock.withLock { serviceRequests.count } }
    var attentionCount: Int { lock.withLock { attentionRequests.count } }
    func yield(_ draft: ServiceExplanationDraft, at index: Int = 0) { _ = lock.withLock { serviceContinuations[index] }.yield(draft) }
    func finish(at index: Int = 0, throwing error: Error? = nil) { lock.withLock { serviceContinuations[index] }.finish(throwing: error) }
    func yield(_ draft: AttentionSummaryDraft, at index: Int = 0) { _ = lock.withLock { attentionContinuations[index] }.yield(draft) }
    func finishAttention(at index: Int = 0, throwing error: Error? = nil) { lock.withLock { attentionContinuations[index] }.finish(throwing: error) }
}

@MainActor
final class ExplainControllerTests: XCTestCase {
    func facts(_ label: String = "dev.example.sync", state: RunState = .failed) -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: .appInstalled, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio",
                     state: state, termination: .exitCode(78), hasPID: false)
    }
    let draft = ServiceExplanationDraft(identity: "Sync Studio 앱의 동기화 도우미로 보입니다", stateMeaning: "마지막 종료 코드가 78이라 실패로 표시됩니다.",
                                        caution: "지우면 앱의 동기화가 멈출 수 있습니다.", unknowns: ["왜 종료됐는지"], confidence: .medium)

    /// Polls the main actor until `condition` holds, so a test never sleeps a fixed time.
    func wait(_ message: String = "", timeout: TimeInterval = 5, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        var satisfied = condition()
        while !satisfied && Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            satisfied = condition()
        }
        XCTAssertTrue(satisfied, message)
    }

    func makeController(_ model: ScriptedExplainModel, timeout: Duration = .seconds(30), capacity: Int = 64) -> ExplainController {
        ExplainController(model: model, observesSystem: false, timeout: timeout, cacheCapacity: capacity)
    }

    // MARK: Availability

    func testButtonStateFollowsEveryUnavailableReason() {
        let model = ScriptedExplainModel(.appleIntelligenceOff)
        let controller = makeController(model)
        for (state, text) in [(ExplainAvailability.appleIntelligenceOff, "Apple Intelligence가 꺼져 있습니다 — 시스템 설정에서 켜세요"), (.preparing, "모델을 준비하는 중입니다"),
                              (.deviceUnsupported, "이 Mac에서는 지원되지 않습니다")] {
            model.state = state
            controller.refreshAvailability()
            XCTAssertFalse(controller.availability.isAvailable)
            XCTAssertEqual(controller.availability.statusText, text)
            controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
            XCTAssertFalse(controller.isRunning("r"), "an unavailable model never starts a request")
            XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .failed(text))
        }
        XCTAssertEqual(model.serviceCount, 0, "the model is not asked while unavailable")
        model.state = .available
        controller.refreshAvailability()
        XCTAssertTrue(controller.availability.isAvailable)
        XCTAssertNil(controller.availability.statusText)
    }

    func testAvailabilityIsReadAgainWhenTheSystemChanges() async {
        let model = ScriptedExplainModel(.preparing)
        let controller = ExplainController(model: model, observesSystem: true)
        XCTAssertEqual(controller.availability, .preparing)
        model.state = .available
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await wait("availability refreshes on app activation") { controller.availability == .available }
        model.state = .appleIntelligenceOff
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        await wait("availability refreshes when a window (the settings window, say) becomes key") { controller.availability == .appleIntelligenceOff }
    }

    // MARK: Loading, streaming, result

    func testStreamingShowsPartialTextThenKeepsTheFinalResult() async throws {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let fingerprint = facts().stateFingerprint
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        XCTAssertEqual(controller.state(for: "r", fingerprint: fingerprint).phase, .loading)
        await wait { model.serviceCount == 1 }
        model.yield(ServiceExplanationDraft(identity: "Sync Studio 앱의"))
        await wait("partial text appears while streaming") { controller.state(for: "r", fingerprint: fingerprint).explanation?.text == "Sync Studio 앱의." }
        XCTAssertEqual(controller.state(for: "r", fingerprint: fingerprint).phase, .loading)
        model.yield(draft)
        model.finish()
        await wait { controller.state(for: "r", fingerprint: fingerprint).phase == .ready }
        let state = controller.state(for: "r", fingerprint: fingerprint)
        XCTAssertEqual(state.explanation?.sentences.count, 4)
        XCTAssertFalse(state.outdated)
        XCTAssertNotNil(state.generatedAt)
        XCTAssertFalse(controller.isRunning("r"))
    }

    func testRequestCarriesFactsAndNeverTheHomeFolder() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        var risky = facts()
        risky.evidence = "경로 \(NSHomeDirectory())/Library/x API_KEY=hunter2"
        controller.explain(rowID: "r", facts: risky, definitionPath: nil)
        await wait { model.serviceCount == 1 }
        let prompt = model.serviceRequests[0].prompt
        XCTAssertFalse(prompt.contains(NSHomeDirectory()))
        XCTAssertFalse(prompt.contains("hunter2"))
        XCTAssertTrue(prompt.contains("dev.example.sync"))
        controller.cancel(rowID: "r")
    }

    func testDoubleClickWhileRunningStartsOnlyOneRequest() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount >= 1 }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.serviceCount, 1)
        controller.cancel(rowID: "r")
    }

    // MARK: Cancel and selection

    func testCancelStopsGenerationAndLeavesNoErrorOrResult() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft)
        controller.cancel(rowID: "r")
        XCTAssertFalse(controller.isRunning("r"))
        await wait("the stream is torn down so generation stops") { model.terminations == 1 }
        model.finish()
        try? await Task.sleep(for: .milliseconds(50))
        let state = controller.state(for: "r", fingerprint: facts().stateFingerprint)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertNil(state.explanation, "a cancelled answer is not kept")
    }

    func testChoosingAnotherServiceCancelsTheRunningRequestAndHidesItsText() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "a", facts: facts("dev.example.a"), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft)
        controller.selectionChanged(to: "b")
        XCTAssertFalse(controller.isRunning("a"))
        XCTAssertEqual(controller.state(for: "b", fingerprint: "x"), ExplainController.ServiceState(), "the other service starts clean")
        await wait { model.terminations == 1 }
        controller.explain(rowID: "b", facts: facts("dev.example.b"), definitionPath: nil)
        await wait { model.serviceCount == 2 }
        controller.explain(rowID: "a", facts: facts("dev.example.a"), definitionPath: nil)
        await wait { model.serviceCount == 3 }
        XCTAssertFalse(controller.isRunning("b"), "starting a second service cancels the first: one request at a time")
        XCTAssertTrue(controller.isRunning("a"))
        controller.cancel(rowID: "a")
    }

    func testReturningToAServiceShowsItsFinishedResultMarkedOutdatedOnlyWhenTheStateChanged() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let before = facts(state: .failed)
        controller.explain(rowID: "r", facts: before, definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft); model.finish()
        await wait { controller.state(for: "r", fingerprint: before.stateFingerprint).phase == .ready }
        controller.selectionChanged(to: "other")
        controller.selectionChanged(to: "r")
        XCTAssertFalse(controller.state(for: "r", fingerprint: before.stateFingerprint).outdated)
        var running = before
        running.state = .running
        running.hasPID = true
        XCTAssertTrue(controller.state(for: "r", fingerprint: running.stateFingerprint).outdated)
        var busier = before
        busier.cpuPercent = 80
        XCTAssertFalse(controller.state(for: "r", fingerprint: busier.stateFingerprint).outdated, "load alone does not outdate an explanation")
    }

    func testAFailedRetryKeepsTheEarlierAnswerAndOnlyCallsItOutdatedWhenTheStateMoved() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let before = facts(state: .failed)
        controller.explain(rowID: "r", facts: before, definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft); model.finish()
        await wait { !controller.isRunning("r") }
        controller.explain(rowID: "r", facts: before, definitionPath: nil)
        await wait { model.serviceCount == 2 }
        model.finish(at: 1, throwing: ExplainFailure.rateLimited)
        await wait { !controller.isRunning("r") }
        let same = controller.state(for: "r", fingerprint: before.stateFingerprint)
        XCTAssertEqual(same.phase, .failed(ExplainFailure.rateLimited.message))
        XCTAssertNotNil(same.explanation)
        XCTAssertFalse(same.outdated, "the retry failed, but nothing about the service changed")
        var moved = before
        moved.state = .running
        XCTAssertTrue(controller.state(for: "r", fingerprint: moved.stateFingerprint).outdated)
    }

    func testCacheIsBoundedAndOnlyInMemory() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model, capacity: 2)
        for (index, id) in ["a", "b", "c"].enumerated() {
            controller.explain(rowID: id, facts: facts("dev.example.\(id)"), definitionPath: nil)
            await wait { model.serviceCount == index + 1 }
            model.yield(draft, at: index); model.finish(at: index)
            await wait { !controller.isRunning(id) }
        }
        XCTAssertNil(controller.state(for: "a", fingerprint: "x").explanation, "the oldest result was dropped")
        XCTAssertNotNil(controller.state(for: "c", fingerprint: "x").explanation)
        let defaults = UserDefaults.standard.dictionaryRepresentation().keys
        XCTAssertFalse(defaults.contains { $0.localizedCaseInsensitiveContains("explain") }, "nothing is saved to UserDefaults")
    }

    // MARK: Errors

    func testEachFailureShowsOneShortSentenceAndTheBoardKeepsWorking() async {
        let cases: [(ExplainFailure, String)] = [(.contextTooLong, ExplainFailure.contextTooLong.message), (.refused, ExplainFailure.refused.message),
                                                 (.unsupportedLanguage, ExplainFailure.unsupportedLanguage.message), (.rateLimited, ExplainFailure.rateLimited.message),
                                                 (.decoding, ExplainFailure.decoding.message), (.other, ExplainFailure.other.message)]
        for (failure, message) in cases {
            let model = ScriptedExplainModel()
            let controller = makeController(model)
            controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
            await wait { model.serviceCount == 1 }
            model.finish(throwing: failure)
            await wait { !controller.isRunning("r") }
            XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .failed(message), "\(failure)")
            // Retrying works after a failure.
            controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
            XCTAssertTrue(controller.isRunning("r"))
            XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .loading)
            controller.cancel(rowID: "r")
        }
    }

    func testAnUnknownErrorNeverShowsItsOwnText() async {
        struct Leaky: LocalizedError { var errorDescription: String? { "prompt was: dev.example.secret TOKEN=hunter2" } }
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.finish(throwing: Leaky())
        await wait { !controller.isRunning("r") }
        XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .failed(ExplainFailure.other.message))
    }

    func testAnEmptyAnswerIsAFailureNotABlankResult() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.finish()
        await wait { !controller.isRunning("r") }
        XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .failed(ExplainFailure.other.message))
    }

    func testAHangingModelIsStoppedAfterTheTimeout() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model, timeout: .milliseconds(150))
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        await wait("timeout stops the request") { !controller.isRunning("r") }
        XCTAssertEqual(controller.state(for: "r", fingerprint: "x").phase, .failed(ExplainFailure.timedOut.message))
        XCTAssertEqual(model.terminations, 1)
    }

    func testAnAssertionFromTheModelNeverReachesTheState() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(ServiceExplanationDraft(identity: "동기화 도우미입니다", stateMeaning: "지금은 정상입니다.", caution: "삭제해도 됩니다.", confidence: .high))
        model.finish()
        await wait { !controller.isRunning("r") }
        let explanation = controller.state(for: "r", fingerprint: "x").explanation
        XCTAssertEqual(explanation?.rewritten, true)
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(explanation?.text ?? ""))
        XCTAssertTrue(explanation?.text.contains(ExplainOutputGuard.healthReplacement) == true)
    }

    // MARK: Attention summary

    func attentionSelection(_ count: Int = 3) -> AttentionSelection {
        AttentionSelector.select((0..<count).map {
            AttentionCandidate(id: "local|gui/501/dev.example.\($0)", label: "dev.example.\($0)", displayName: "Service \($0)", state: .failed, termination: .exitCode(1), sourceKind: .launched)
        })
    }

    func testAttentionSummaryStreamsKeepsOnlyListedServicesAndIsSingleFlight() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let selection = attentionSelection()
        controller.summarize(selection)
        controller.summarize(selection)
        XCTAssertTrue(controller.isSummarizing)
        await wait { model.attentionCount >= 1 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(model.attentionCount, 1)
        XCTAssertTrue(model.attentionRequests[0].prompt.contains("dev.example.2"))
        model.yield(AttentionSummaryDraft(overview: "서비스 3개가 실패했습니다.", priorities: [AttentionPriorityDraft(code: "S2", reason: "종료 코드 1입니다"),
                                                                                 AttentionPriorityDraft(code: "S99", reason: "목록에 없음")]))
        model.finishAttention()
        await wait { !controller.isSummarizing }
        let state = controller.attentionState(fingerprint: selection.fingerprint)
        XCTAssertEqual(state.phase, .ready)
        XCTAssertEqual(state.summary?.priorities.map(\.label), ["dev.example.1"])
        XCTAssertFalse(state.outdated)
        XCTAssertTrue(controller.attentionState(fingerprint: attentionSelection(4).fingerprint).outdated, "a changed list marks the summary outdated")
    }

    func testAttentionSummaryCancelAndEmptySelectionAndUnavailable() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        controller.summarize(AttentionSelector.select([]))
        XCTAssertFalse(controller.isSummarizing, "nothing to summarize → no request")
        controller.summarize(attentionSelection())
        await wait { model.attentionCount == 1 }
        controller.cancelSummary()
        XCTAssertFalse(controller.isSummarizing)
        await wait { model.terminations == 1 }
        XCTAssertEqual(controller.attentionState(fingerprint: "x").phase, .idle)
        model.state = .appleIntelligenceOff
        controller.summarize(attentionSelection())
        XCTAssertEqual(controller.attentionState(fingerprint: "x").phase, .failed("Apple Intelligence가 꺼져 있습니다 — 시스템 설정에서 켜세요"))
        XCTAssertEqual(model.attentionCount, 1)
    }

    // MARK: Codex review

    /// A stand-in for the local inspection, so a signature or definition change can be played without touching a file.
    final class LocalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var details: ExplainLocalDetails
        private var calls = 0
        init(_ details: ExplainLocalDetails) { self.details = details }
        func set(_ value: ExplainLocalDetails) { lock.withLock { details = value } }
        func read() -> ExplainLocalDetails { lock.withLock { calls += 1; return details } }
        var callCount: Int { lock.withLock { calls } }
    }
    let thirdParty = ExplainLocalDetails(definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .always), signature: .thirdParty)

    func testOnlyOneRequestRunsAtATimeAcrossExplanationAndSummary() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        func running() -> Int { [controller.isRunning("a"), controller.isRunning("b"), controller.isSummarizing].filter { $0 }.count }
        controller.explain(rowID: "a", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        controller.summarize(attentionSelection())
        XCTAssertEqual(running(), 1)
        XCTAssertTrue(controller.isSummarizing)
        XCTAssertFalse(controller.isRunning("a"), "a new summary replaces the running explanation")
        await wait { model.attentionCount == 1 && model.terminations == 1 }
        controller.explain(rowID: "b", facts: facts("dev.example.other"), definitionPath: nil)
        XCTAssertEqual(running(), 1)
        XCTAssertTrue(controller.isRunning("b"))
        XCTAssertFalse(controller.isSummarizing, "and a new explanation replaces the running summary")
        await wait { model.serviceCount == 2 && model.terminations == 2 }
        controller.summarize(attentionSelection())
        controller.summarize(attentionSelection())
        await wait { model.attentionCount == 2 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.attentionCount, 2, "one summary before, one now: pressing it again while it runs asks nothing more")
        controller.cancelSummary()
        XCTAssertEqual(running(), 0)
    }

    func testAnAnswerInAnotherLanguageIsNeverShown() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let fingerprint = facts().stateFingerprint
        controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(ServiceExplanationDraft(identity: "동기화 도우미로 보입니다"))
        await wait("Korean text streams in") { controller.state(for: "r", fingerprint: fingerprint).explanation != nil }
        model.yield(ServiceExplanationDraft(identity: "This service is a sync helper that looks healthy.", caution: "It is safe to delete."))
        await wait("the fragment is withdrawn as soon as it is not Korean") { controller.state(for: "r", fingerprint: fingerprint).explanation == nil }
        model.finish()
        await wait { controller.state(for: "r", fingerprint: fingerprint).phase == .failed(ExplainFailure.notKorean.message) }
        XCTAssertNil(controller.state(for: "r", fingerprint: fingerprint).explanation)
        XCTAssertTrue(ExplainFailure.notKorean.message.contains("한국어로 받지 못했습니다"))
    }

    func testASummaryInAnotherLanguageIsNeverShown() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let selection = attentionSelection()
        controller.summarize(selection)
        await wait { model.attentionCount == 1 }
        model.yield(AttentionSummaryDraft(overview: "Everything is fine.", priorities: [AttentionPriorityDraft(code: "S1", reason: "It failed.")]))
        model.finishAttention()
        await wait { controller.attentionState(fingerprint: selection.fingerprint).phase == .failed(ExplainFailure.notKorean.message) }
        XCTAssertNil(controller.attentionState(fingerprint: selection.fingerprint).summary)
    }

    func testATooShortFinalAnswerIsNeverShown() async {
        for short in ["OK", "Yes", "N/A"] {
            let model = ScriptedExplainModel()
            let controller = makeController(model)
            let fingerprint = facts().stateFingerprint
            controller.explain(rowID: "r", facts: facts(), definitionPath: nil)
            await wait { model.serviceCount == 1 }
            model.yield(ServiceExplanationDraft(identity: short))
            model.finish()
            await wait("'\(short)' is refused at the end of the stream") { controller.state(for: "r", fingerprint: fingerprint).phase == .failed(ExplainFailure.notKorean.message) }
            XCTAssertNil(controller.state(for: "r", fingerprint: fingerprint).explanation)
        }
    }

    func testATooShortFinalSummaryIsNeverShown() async {
        for short in ["OK", "Yes", "N/A"] {
            let model = ScriptedExplainModel()
            let controller = makeController(model)
            let selection = attentionSelection()
            controller.summarize(selection)
            await wait { model.attentionCount == 1 }
            model.yield(AttentionSummaryDraft(overview: short))
            model.finishAttention()
            await wait("'\(short)' is refused at the end of the stream") { controller.attentionState(fingerprint: selection.fingerprint).phase == .failed(ExplainFailure.notKorean.message) }
            XCTAssertNil(controller.attentionState(fingerprint: selection.fingerprint).summary)
        }
    }

    func testAnExplanationIsOutdatedWhenItsEvidenceChanges() async {
        let model = ScriptedExplainModel()
        let controller = makeController(model)
        let base = facts()
        controller.explain(rowID: "r", facts: base, definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft); model.finish()
        await wait { !controller.isRunning("r") }
        func state(_ facts: ExplainFacts) -> ExplainController.ServiceState { controller.state(for: "r", fingerprint: controller.fingerprint(rowID: "r", facts: facts)) }
        XCTAssertFalse(state(base).outdated)
        var reclassified = base
        reclassified.evidence = "실행 파일이 다른 앱 번들 안에 있습니다."
        XCTAssertTrue(state(reclassified).outdated, "the source evidence is part of what the explanation said")
        var busy = base
        busy.cpuPercent = 80
        XCTAssertFalse(state(busy).outdated)
    }

    func testAnExplanationIsOutdatedWhenTheSignatureOrDefinitionChanges() async {
        let model = ScriptedExplainModel()
        let local = LocalBox(thirdParty)
        let controller = ExplainController(model: model, observesSystem: false, timeout: .seconds(30), cacheCapacity: 8, inspectLocal: { _ in local.read() })
        let base = facts()
        controller.explain(rowID: "r", facts: base, definitionPath: "/synthetic/dev.example.sync.plist")
        await wait { model.serviceCount == 1 }
        XCTAssertTrue(model.serviceRequests[0].prompt.contains("서드파티 개발자 서명"))
        model.yield(draft); model.finish()
        await wait { !controller.isRunning("r") }
        func state() -> ExplainController.ServiceState { controller.state(for: "r", fingerprint: controller.fingerprint(rowID: "r", facts: base)) }
        XCTAssertEqual(state().phase, .ready)
        XCTAssertFalse(state().outdated)

        local.set(ExplainLocalDetails(definition: ExplainDefinitionSummary(runAtLoad: true, keepAlive: .always), signature: .invalid))
        controller.revalidate(rowID: "r", definitionPath: "/synthetic/dev.example.sync.plist")
        await wait("a signature that stopped validating is noticed") { state().outdated }
        local.set(ExplainLocalDetails(definition: ExplainDefinitionSummary(runAtLoad: false), signature: .thirdParty))
        controller.revalidate(rowID: "r", definitionPath: "/synthetic/dev.example.sync.plist")
        await wait("so is a changed definition") { state().outdated && controller.fingerprint(rowID: "r", facts: base).contains("RunAtLoad: 아니오") }
        local.set(thirdParty)
        controller.revalidate(rowID: "r", definitionPath: "/synthetic/dev.example.sync.plist")
        await wait("and it clears when the details are as they were") { !state().outdated }
    }

    func testRevalidationReadsNothingForRemoteOrUnexplainedServices() async {
        let model = ScriptedExplainModel()
        let local = LocalBox(thirdParty)
        let controller = ExplainController(model: model, observesSystem: false, timeout: .seconds(30), cacheCapacity: 8, inspectLocal: { _ in local.read() })
        controller.revalidate(rowID: "never-explained", definitionPath: "/synthetic/x.plist")
        controller.explain(rowID: "remote", facts: facts(), definitionPath: nil)
        await wait { model.serviceCount == 1 }
        model.yield(draft); model.finish()
        await wait { !controller.isRunning("remote") }
        controller.revalidate(rowID: "remote", definitionPath: nil)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(local.callCount, 0, "a remote service has no definition or executable to read, and an unexplained one has nothing to check")
    }

    // MARK: Rows

    func testRowFactsComeFromTheRowAndRemoteRowsHaveNoDefinitionPath() {
        var service = Service(label: "dev.example.api", domain: "gui/501", path: "/tmp/does-not-matter.plist", runtime: RuntimeEntry(pid: nil, exit: -9))
        service.tcpListeners = []
        let local = ServerRef(descriptorID: UUID(), name: "Mac", isLocal: true, serverID: nil, host: nil)
        let remote = ServerRef(descriptorID: UUID(), name: "Studio", isLocal: false, serverID: ServerID(UUID()), host: "studio.example.invalid")
        let localRow = BoardRow(id: "local|gui/501/dev.example.api", server: local, service: service, metrics: nil, observedAt: nil, current: true)
        let remoteRow = BoardRow(id: "remote|gui/501/dev.example.api", server: remote, service: service, metrics: nil, observedAt: Date(), current: false)
        XCTAssertEqual(localRow.explainDefinitionPath, "/tmp/does-not-matter.plist")
        XCTAssertNil(remoteRow.explainDefinitionPath, "a remote row has no definition to read")
        XCTAssertFalse(localRow.explainFacts.isRemote)
        XCTAssertTrue(remoteRow.explainFacts.isRemote)
        XCTAssertFalse(remoteRow.explainFacts.current)
        XCTAssertEqual(localRow.explainFacts.termination, .signal(9))
        let candidate = remoteRow.attentionCandidate
        XCTAssertEqual(candidate.state, .failed)
        XCTAssertFalse(candidate.current)
        XCTAssertFalse(remoteRow.explainFacts.stateFingerprint.contains("studio.example.invalid"), "server host names stay out of the facts")
        let prompt = ExplainPromptBuilder.serviceRequest(remoteRow.explainFacts).prompt
        XCTAssertFalse(prompt.contains("Studio"))
        XCTAssertFalse(prompt.contains("studio.example.invalid"))
        XCTAssertTrue(prompt.contains("지난 관측"))
    }

    func testDemoRowsAllBecomePromptsWithoutAnyModel() throws {
        let suite = "lb-explain-ui-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BoardModel(preferences: defaults, demo: true)
        model.tick()
        XCTAssertFalse(model.rows.isEmpty)
        for row in model.rows {
            let request = ExplainPromptBuilder.serviceRequest(row.explainFacts)
            XCTAssertTrue(request.prompt.contains(row.service.label))
            XCTAssertLessThanOrEqual(request.prompt.count, ExplainPromptBuilder.maxServicePromptCharacters)
        }
        let selection = AttentionSelector.select(model.rows.map(\.attentionCandidate))
        XCTAssertFalse(selection.isEmpty, "the demo has failed and unclassified services to summarize")
    }
}
